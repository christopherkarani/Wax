//! The stores that a question looks in: the user's own and those of the teams. It gets one answer, as if all of
//! it were in one store.

use crate::{
    Ask,
    engine::Shared,
    teams::{accepted, copied},
};
use std::{ops::Range, sync::Arc, time::Instant};
use wax_core::index::{Asked, Filter, Limits, Part, Results, in_company};
use wax_store::{Entry, Result, Shelves, Store, View, Who};

/// Each team has a number, and so many numbers for its memories.
pub(crate) const EACH: u64 = 1_000_000_000;

/// One of the stores at one moment. While somebody has it, the store stays open.
struct One {
    shared: Arc<Shared>,
    store: Arc<Store>,
    view: Arc<View>,
    /// Where to look in it.
    shelves: Option<Vec<u64>>,
    /// Which of all parts are of this store.
    parts: Range<usize>,
}

pub(crate) struct Everywhere(Vec<One>);

/// A shelf, and which of the stores it is in.
pub(crate) type At = (usize, u32);

/// The space, the thread and who, as in [`Store::threads`], after the team.
pub(crate) struct On {
    pub team: Option<String>,
    pub space: String,
    pub thread: String,
    pub who: Who,
}

impl Shared {
    /// All stores in which to look for something, the own one first.
    fn all(self: &Arc<Self>, ask: &Ask) -> Vec<Arc<Self>> {
        let teams = if ask.only_own { Vec::new() } else { self.teams() };
        [self.clone()].into_iter().chain(teams.iter().map(|t| t.shared.clone())).collect()
    }

    /// Makes sure that what was only just saved can be found, like [`catch_up`](Self::catch_up), in every store.
    pub fn catch_up_everywhere(self: &Arc<Self>, longest: usize, ask: &Ask) -> Result<bool> {
        let end = Instant::now() + ask.patience;
        let mut complete = true;
        for one in self.all(ask) {
            complete &= one.catch_up(longest, end.saturating_duration_since(Instant::now()))?;
        }
        Ok(complete)
    }

    pub fn everywhere(self: &Arc<Self>, ask: &Ask) -> Result<Everywhere> {
        let mut every = Everywhere(Vec::new());
        for shared in self.all(ask) {
            let store = shared.store()?;
            let look = match every.0.first() {
                Some(own) => in_team(&ask.shelves, &own.store, &store)?,
                None if shared.team.is_some() => in_team(&ask.shelves, &store, &store)?,
                None => Some(ask.shelves.clone()),
            };
            let shelves = look.map(|l| store.shelves(&l)).transpose()?.unwrap_or(Some(Vec::new()));
            let view = store.view()?;
            let before = every.0.last().map_or(0, |o| o.parts.end);
            let parts = before..before + view.parts().len();
            every.0.push(One { shared, store, view, shelves, parts });
        }
        Ok(every)
    }
}

/// The name of a project without the folder that it is in, which tells it from others on one computer only.
fn bare(space: &str) -> String {
    space.rsplit('/').next().unwrap_or(space).to_lowercase()
}

/// Whether two people mean the same project, as far as its name says.
pub(crate) fn is_same_project(a: &str, b: &str) -> bool {
    bare(a) == bare(b)
}

/// Where to look in the store of a team if the question looks in these `shelves` of the user's own. `None` if there
/// is nothing to look for.
pub(crate) fn in_team(shelves: &Shelves, own: &Store, team: &Store) -> Result<Option<Shelves>> {
    let mut look = shelves.clone();
    // Whoever saved something there is somebody else here, even if it was the user on another device.
    look.who.retain(|w| *w != Who::User);
    look.who.iter_mut().filter(|w| **w == Who::Member).for_each(|w| *w = Who::User);
    if look.who.is_empty() && !shelves.who.is_empty() {
        return Ok(None);
    }
    if !shelves.spaces.is_empty() {
        let is_asked = |s: &String| shelves.spaces.iter().any(|a| is_same_project(a, s));
        look.spaces = team.all_spaces()?;
        if shelves.spaces.iter().any(String::is_empty) {
            // What is not about any project that the user has may bear on all of them, and otherwise nobody would
            // notice that it is there.
            let known = own.all_spaces()?;
            look.spaces.retain(|s| is_asked(s) || !known.iter().any(|k| is_same_project(k, s)));
        } else {
            look.spaces.retain(is_asked);
        }
        if look.spaces.is_empty() {
            return Ok(None);
        }
    }
    Ok(Some(look))
}

impl Everywhere {
    /// All that can be searched. The words of a question weigh the same in every store.
    pub fn parts(&self) -> Vec<Part<'_>> {
        self.0.iter().flat_map(|o| o.view.parts()).collect()
    }
    pub fn passages(&self) -> usize {
        self.0.iter().map(|o| o.view.passages()).sum()
    }

    /// What fits a question, from all of `parts`. The number of each entry says in which store it is.
    pub fn search(&self, parts: &[Part], asked: &Asked, ask: &Ask, limits: Limits) -> Result<Results> {
        let mut all = Results { found: Vec::new(), more: false };
        for one in &self.0 {
            let filter = Filter { shelves: one.shelves.as_deref(), since: ask.since, until: ask.until };
            // What is next to something else is in the same store.
            let own = &parts[one.parts.clone()];
            let found = in_company(own, asked, &filter, limits, |shelf| one.store.talk(shelf))?;
            all.more |= found.more;
            let first = one.shared.first();
            all.found.extend(found.found.into_iter().map(|mut f| {
                f.part += one.parts.start as u32;
                f.entry += first;
                f
            }));
        }
        if self.0.len() > 1 {
            all.found.sort_by(|a, b| b.score.total_cmp(&a.score));
        }
        Ok(all)
    }

    /// Which store a part is of.
    pub fn store_of(&self, part: u32) -> usize {
        self.0.iter().take_while(|o| o.parts.end <= part as usize).count()
    }

    /// The store with an entry, and the first number of its entries.
    fn with(&self, number: u64) -> Option<(&One, u64)> {
        let one = match &self.0[..] {
            [one] => one,
            all => all.iter().find(|o| o.shared.first() / EACH == number / EACH)?,
        };
        Some((one, one.shared.first()))
    }

    /// The entries with these numbers, in the order asked for. Leaves out any that are not there or were forgotten.
    pub fn entries(&self, numbers: &[u64]) -> Result<Vec<Entry>> {
        let mut all = Vec::with_capacity(numbers.len());
        for some in numbers.chunk_by(|a, b| a / EACH == b / EACH) {
            let Some((one, first)) = self.with(some[0]) else { continue };
            let seqs: Vec<u64> = some.iter().map(|n| n - first).collect();
            all.extend(one.store.entries(&seqs)?.into_iter().map(|e| one.shared.dressed(e)));
        }
        Ok(all)
    }

    /// Hands over the texts of the entries with these numbers, one after another. `None` for one that was forgotten.
    pub fn each_text(&self, numbers: &[u64], mut f: impl FnMut(Option<&str>)) -> Result<()> {
        for some in numbers.chunk_by(|a, b| a / EACH == b / EACH) {
            match self.with(some[0]) {
                Some((one, first)) => {
                    one.store.each_text(some.iter().map(|n| n - first).collect(), &mut f)?
                }
                None => some.iter().for_each(|_| f(None)),
            }
        }
        Ok(())
    }

    /// What is on these shelves, which have to be in order.
    pub fn on(&self, shelves: &[At]) -> Result<Vec<On>> {
        let mut all = Vec::with_capacity(shelves.len());
        for some in shelves.chunk_by(|a, b| a.0 == b.0) {
            let one = &self.0[some[0].0];
            let team = one.shared.team.as_ref().map(|t| t.name.clone());
            let on = one.store.threads(some.iter().map(|s| s.1))?.into_iter();
            all.extend(on.map(|(space, thread, who)| On { team: team.clone(), space, thread, who }));
        }
        Ok(all)
    }

    /// Whether an entry of a team says the same as something in the user's own store that can be found there too,
    /// because one was made from the other.
    pub fn is_copy(&self, e: &Entry) -> Result<bool> {
        let own = self.0.first().filter(|o| o.shared.team.is_none() && e.team.is_some());
        let Some(own) = own else { return Ok(false) };
        let mut made = own.store.with_key(&accepted(e.id))?;
        made.extend(copied(e).map(|of| own.store.entry(of)).transpose()?.flatten());
        Ok(made.iter().any(|o| o.current && o.text == e.text))
    }
}
