//! The stores that a question looks in: the user's own and those of the teams. It gets one answer, as if all of
//! it were in one store. If something is wrong with that of a team, the answer does without it and says that it is not
//! complete.

use crate::{
    Ask,
    engine::{ALONE, Shared},
    teams::{ACCEPTED, copied},
    when::{Days, named, written},
};
use std::{
    collections::HashSet,
    ops::Range,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Instant, SystemTime, UNIX_EPOCH},
};
use wax_core::index::{Asked, Filter, Found, Limits, Part, Results, in_company};
use wax_store::{Entry, Result, Shelves, Store, View, Who};

/// Each team has a number, and so many numbers for its memories.
pub(crate) const EACH: u64 = 1_000_000_000;
/// How many of the memories that were found are looked at together.
const AT_ONCE: usize = 32;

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

pub(crate) struct Everywhere {
    all: Vec<One>,
    /// Whether nothing went wrong with any of them so far.
    whole: AtomicBool,
}

/// A shelf, and which of the stores it is in.
pub(crate) type At = (usize, u32);

/// The space, the thread and who, as in [`Store::threads`], after the team.
pub(crate) struct On {
    pub team: Option<String>,
    pub space: String,
    pub thread: String,
    pub who: Who,
}

/// A time that a question names. If it does not say of which year, there is one for each, the latest first.
pub(crate) struct Time(Vec<Span>);
#[derive(Clone, Copy, Debug)]
struct Span {
    start: i64,
    end: i64,
    /// People tell of what they did some time after.
    late: i64,
    /// How much of `THEN` it counts.
    share: f32,
}
/// A time that a question names counts like one more of its words, and so much as one that few texts have. On LoCoMo and
/// LongMemEval 4 to 6 found the most: on LoCoMo, 94% of what questions with a date ask for in 2,000 tokens, instead of
/// 79%.
const THEN: f32 = 5.0;
/// So much of that just after that time, and less and less until it is too late.
const AFTER: f32 = 0.8;
/// And so much of it if the question only says "recently", for that may have been longer ago than one would think. Where
/// LoCoMo asks for what was not that recent, a half already hid it.
const VAGUE: f32 = 0.25;
/// How many days after is too late: as many as the time has, but at least and at most so many.
const LATE: (i64, i64) = (7, 31);
/// If a day has no year, how many years to go back until something was said then.
const YEARS: i64 = 10;
impl Span {
    /// How much it counts that something was said then.
    fn worth(&self, at: i64) -> f32 {
        if at < self.start || at >= self.late {
            0.0
        } else if at < self.end {
            THEN * self.share
        } else {
            THEN * self.share * AFTER * (self.late - at) as f32 / (self.late - self.end) as f32
        }
    }
}

impl Shared {
    /// The times that a question names, on a clock so many minutes ahead of UTC, or on this computer's.
    pub fn times(&self, ask: &Ask, ahead: Option<i32>) -> Result<Vec<Time>> {
        const DAY: i64 = 86_400_000;
        let now = ask.now.unwrap_or_else(|| {
            SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64)
        });
        let store = self.store()?;
        let Some(today) = store.calendar(&[now], ahead)?[0] else { return Ok(Vec::new()) };
        let Some(today) = crate::when::day(today.year as i64, today.month, today.day) else {
            return Ok(Vec::new());
        };
        let start = |day: i64| match ahead {
            Some(ahead) => day * DAY - ahead as i64 * 60_000,
            // Where clocks were changed that far that there was no such day.
            None => store.day(&written(day)).map_or(day * DAY, |d| d.start),
        };
        let span = |d: Days| Span {
            start: start(d.first),
            end: start(d.end),
            late: start(d.end + (d.end - d.first).clamp(LATE.0, LATE.1)),
            share: if d.vague { VAGUE } else { 1.0 },
        };
        let years = |d: Days| {
            let more = if d.any_year { YEARS } else { 0 };
            Time((0..=more).filter_map(|n| d.years_before(n)).map(span).collect())
        };
        Ok(named(&ask.question, today).into_iter().map(years).collect())
    }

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
            let done = one.catch_up(longest, end.saturating_duration_since(Instant::now()));
            complete &= if Arc::ptr_eq(&one, self) { done? } else { one.worked(done)?.unwrap_or(false) };
        }
        Ok(complete)
    }

    pub fn everywhere(self: &Arc<Self>, ask: &Ask) -> Result<Everywhere> {
        let mut every = Everywhere { all: Vec::new(), whole: AtomicBool::new(true) };
        for shared in self.all(ask) {
            let one = One::new(shared.clone(), every.all.first(), every.all.last(), ask);
            let one = if every.all.is_empty() { Some(one?) } else { shared.worked(one)? };
            match one {
                Some(one) => every.all.push(one),
                None => every.whole = AtomicBool::new(false),
            }
        }
        if !ask.only_own && self.lacks_a_team() {
            every.whole = AtomicBool::new(false);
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

impl One {
    /// `own` is the user's own store, unless this is that one, and `before` the one that comes before this.
    fn new(shared: Arc<Shared>, own: Option<&One>, before: Option<&One>, ask: &Ask) -> Result<Self> {
        let store = shared.store()?;
        let look = match own {
            Some(own) => in_team(&ask.shelves, &own.store, &store)?,
            None if shared.team.is_some() => in_team(&ask.shelves, &store, &store)?,
            None => Some(ask.shelves.clone()),
        };
        let shelves = look.map(|l| store.shelves(&l)).transpose()?.unwrap_or(Some(Vec::new()));
        let view = store.view()?;
        let before = before.map_or(0, |o| o.parts.end);
        let parts = before..before + view.parts().len();
        Ok(Self { shared, store, view, shelves, parts })
    }
}

impl Everywhere {
    /// Whether no store had to be left out so far, because something is wrong with it.
    pub fn is_whole(&self) -> bool {
        self.whole.load(Ordering::Relaxed)
    }
    /// What came of asking one of them. Whatever is wrong with that of a team, the user's own can be used.
    fn worked<T: Default>(&self, one: &One, done: Result<T>) -> Result<T> {
        if done.is_ok() || self.all.first().is_some_and(|own| Arc::ptr_eq(&own.shared, &one.shared)) {
            return done;
        }
        self.whole.store(false, Ordering::Relaxed);
        Ok(one.shared.worked(done)?.unwrap_or_default())
    }

    /// All that can be searched. The words of a question weigh the same in every store.
    pub fn parts(&self) -> Vec<Part<'_>> {
        self.all.iter().flat_map(|o| o.view.parts()).collect()
    }
    pub fn passages(&self) -> usize {
        self.all.iter().map(|o| o.view.passages()).sum()
    }

    /// What fits a question in all of its wordings, the user's own first, from all of `parts`. The number of each entry says in which store it is. What was said
    /// at one of the `times` comes before what fits as well.
    pub fn search(
        &self,
        parts: &[Part],
        asked: &[Asked],
        ask: &Ask,
        times: &[Time],
        limits: Limits,
    ) -> Result<Results> {
        let look = |one: &One, since, until, threads| {
            // What is next to something else is in the same store.
            let filter = Filter { shelves: one.shelves.as_deref(), since, until };
            let own = &parts[one.parts.clone()];
            in_company(own, asked, &filter, Limits { threads, ..limits }, |shelf| one.store.talk(shelf))
        };
        let search = |one: &One, threads: usize| look(one, ask.since, ask.until, threads);
        let mut all = Results { found: Vec::new(), more: false };
        let Some((first, teams)) = self.all.split_first() else { return Ok(all) };
        // Those of teams at the same time. Each is likely to be small, but takes a while all the same.
        let at_once = teams.iter().take(if ALONE { 0 } else { limits.threads.saturating_sub(1) });
        let mut done: Vec<Result<Results>> = std::thread::scope(|s| {
            let threads = limits.threads.div_ceil(self.all.len());
            let others: Vec<_> = at_once.map(|one| s.spawn(move || search(one, threads))).collect();
            let mut done = vec![search(first, limits.threads)];
            done.extend(others.into_iter().map(|o| o.join().expect("a search does not panic")));
            done
        });
        done.extend(self.all[done.len()..].iter().map(|one| search(one, limits.threads)));
        let mut most = 0;
        let mut add = |one: &One, found: Result<Results>| -> Result<bool> {
            let Some(found) = self.worked(one, found.map(Some))? else { return Ok(false) };
            let any = !found.found.is_empty();
            most = most.max(found.found.len());
            all.more |= found.more;
            let first = one.shared.first();
            all.found.extend(found.found.into_iter().map(|mut f| {
                f.part += one.parts.start as u32;
                f.entry += first;
                f
            }));
            Ok(any)
        };
        for (one, found) in self.all.iter().zip(done) {
            add(one, found)?;
        }
        // What was said at each time, which may fit too little by its words alone.
        let mut spans = Vec::new();
        for time in times {
            for span in &time.0 {
                let since = ask.since.map_or(span.start, |t| t.max(span.start));
                let until = ask.until.map_or(span.late, |t| t.min(span.late));
                let mut any = false;
                for one in &self.all {
                    let found = look(one, Some(since), Some(until), limits.threads);
                    any |= add(one, found.map(|f| Results { more: false, ..f }))?;
                }
                if any {
                    spans.push(span);
                    break;
                }
            }
        }
        if !spans.is_empty() {
            let mut there = HashSet::new();
            all.found.retain(|f| there.insert((f.part, f.passage)));
            for f in &mut all.found {
                let at = parts[f.part as usize].segment.times()[f.passage as usize];
                f.timely = spans.iter().map(|s| s.worth(at)).fold(0.0, f32::max) / asked[0].weight();
            }
        }
        if self.all.len() > 1 || !spans.is_empty() {
            all.found.sort_by(|a, b| b.rank().total_cmp(&a.rank()));
        }
        if self.all.len() > 1 {
            // No more than one store would give. The rest only takes time.
            let most = most.max(limits.by_words + limits.by_meaning);
            all.more |= all.found.len() > most;
            all.found.truncate(most);
        }
        Ok(all)
    }

    /// Which store a part is of.
    pub fn store_of(&self, part: u32) -> usize {
        self.all.iter().take_while(|o| o.parts.end <= part as usize).count()
    }

    /// The store with an entry, and the first number of its entries.
    fn with(&self, number: u64) -> Option<(&One, u64)> {
        let one = match &self.all[..] {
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
            let some = self.worked(one, one.store.entries(&seqs))?;
            all.extend(some.into_iter().map(|e| one.shared.dressed(e)));
        }
        Ok(all)
    }

    /// Hands over the texts of the entries with these numbers, one after another. `None` for one that was forgotten.
    pub fn each_text(&self, numbers: &[u64], mut f: impl FnMut(Option<&str>)) -> Result<()> {
        for some in numbers.chunk_by(|a, b| a / EACH == b / EACH) {
            match self.with(some[0]) {
                Some((one, first)) => {
                    let mut told = 0;
                    let count = |text: Option<&str>| {
                        told += 1;
                        f(text)
                    };
                    let seqs = some.iter().map(|n| n - first).collect();
                    self.worked(one, one.store.each_text(seqs, count))?;
                    // Unless something went wrong, that was all of them.
                    (told..some.len()).for_each(|_| f(None));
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
            let one = &self.all[some[0].0];
            let team = one.shared.team.as_ref().map(|t| t.name.clone());
            let mut on = self.worked(one, one.store.threads(some.iter().map(|s| s.1)))?;
            on.resize(some.len(), (String::new(), String::new(), Who::Document));
            let on = on.into_iter();
            all.extend(on.map(|(space, thread, who)| On { team: team.clone(), space, thread, who }));
        }
        Ok(all)
    }

    /// Leaves out what is in a team and says the same as something that the same question finds in the user's own store,
    /// because one was made from the other. Looks at no more than it takes to have `enough`, and leaves the rest out.
    pub fn without_copies(&self, found: Vec<Found>, enough: usize, ask: &Ask) -> Result<Vec<Found>> {
        if self.all.len() < 2 {
            return Ok(found);
        }
        let accepted: HashSet<String> = {
            // Without what tells several from the same memory apart.
            let bare = |key: String| key.split(':').take(3).collect::<Vec<_>>().join(":");
            self.all[0].store.keys(ACCEPTED)?.into_iter().map(|k| bare(k.1)).collect()
        };
        let mut kept: Vec<Found> = Vec::with_capacity(found.len().min(enough));
        for some in found.chunks(AT_ONCE) {
            let of_teams: Vec<u64> = some.iter().map(|f| f.entry).filter(|n| n / EACH > 0).collect();
            let mut copies = HashSet::new();
            for e in self.entries(&of_teams)? {
                if self.is_copy(&e, &accepted, ask)? {
                    copies.insert(e.seq);
                }
            }
            kept.extend(some.iter().filter(|f| !copies.contains(&f.entry)));
            if kept.len() >= enough {
                break;
            }
        }
        Ok(kept)
    }

    /// `accepted` are the keys of the rules that the user has from any team.
    fn is_copy(&self, e: &Entry, accepted: &HashSet<String>, ask: &Ask) -> Result<bool> {
        let own = self.all.first().filter(|o| o.shared.team.is_none());
        let (Some(own), Some((one, _))) = (own, self.with(e.seq)) else { return Ok(false) };
        let Some(team) = &one.shared.team else { return Ok(false) };
        let id = one.shared.masked(e.id);
        // An earlier version may be the one that was copied, and either may have been brought up to date since.
        let versions = match e.replaces {
            Some(_) => self.worked(one, one.store.history(id))?,
            None => vec![Entry { id, ..e.clone() }],
        };
        let mut made = Vec::new();
        for v in &versions {
            let key = team.accepted(v.id);
            if accepted.contains(&key) {
                made.extend(own.store.with_key(&key)?);
            }
            if let Some(of) = copied(v) {
                made.extend(own.store.history(of)?);
            }
        }
        // Not if the question does not look where that one is.
        let is_found = |o: &Entry| {
            o.current
                && ask.shelves.have(o)
                && ask.since.is_none_or(|t| o.at >= t)
                && ask.until.is_none_or(|t| o.at < t)
        };
        Ok(made.iter().any(|o| is_found(o) && o.text == e.text))
    }
}
