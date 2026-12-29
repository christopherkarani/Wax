//! Memories that several people share.
//!
//! A team has a store of its own on every device, inside the folder of the user's store, and that is shared like
//! any other: through a folder or a Wax server, encrypted with a code that only the team has. So nothing gets into
//! it but what somebody put there, and forgetting something there reaches every member as it reaches the devices
//! of one user.
//!
//! What must stay true:
//! - Nothing that others in a team say is ever a rule of the user, only a suggestion.
//! - What is forgotten in the user's own store is forgotten as well where the user had shared it, also if it was
//!   forgotten on another device, or when the team's store could not be used.
//! - The user's copy of a suggestion that became a rule goes when the team forgets it, unless the user changed it.
//! - Nobody in a team can have the user change something in the user's own store. Everybody in it may give a memory
//!   any id, and learns that of whatever the user shared. So a memory of a team goes by [another id](Shared::masked)
//!   outside of its store, which only this device knows, and what the user decides about it is kept under a third
//!   one, which nobody can choose.
//! - Whoever was kept out of a team still has its id and an old code. So nothing but the user's word takes a team to
//!   another place.
//! - Whatever is wrong with the store of a team, the user's own memories can be used.
//!
//! `teams/1.json` says which team it is and `teams/1` is its store. The number is never used again.

use crate::{
    Entry, Error, Forgotten, Id, New, Result, Rule, Saved, Shelves, Wax, Who,
    brief::{self, shown},
    engine::Shared,
    everywhere::{EACH, is_same_project},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::{
    collections::HashMap,
    fs,
    hash::{BuildHasher, RandomState},
    io,
    path::{Path, PathBuf},
    sync::{Arc, MutexGuard, Weak},
    time::{Duration, Instant, SystemTime},
};
use wax_store::{Alone, Code, LONGEST_SUGGESTION};

/// The longest name of a team or of somebody in it, in characters.
const LONGEST_NAME: usize = 40;
/// Joining takes no longer than this. What is left of it after that is taken away.
const JOINING: Duration = Duration::from_secs(3600);
/// How long a server may take to hear that a team goes on somewhere else. Somebody waits for that.
const GOODBYE: Duration = Duration::from_secs(20);
/// How an invitation begins, so that people can tell what it is.
const INVITATION: &str = "wax-team-";
/// How the key of something begins that the user shared with a team, and of a rule that came from one. Then follows
/// the id of what it was made from, in the second case after the id of the team. Only Wax itself makes such keys.
const COPY: &str = "shared:";
pub(crate) const ACCEPTED: &str = "team:";

/// Which team a store is of, and who the user is there.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Membership {
    pub number: u64,
    /// The same for everybody in it.
    pub id: String,
    pub name: String,
    pub me: String,
    /// What makes the ids that are used outside of the store out of those in it. Random, and only known here.
    pub mask: Id,
}

impl Membership {
    fn team(self) -> Team {
        Team { number: self.number, name: self.name, me: self.me }
    }
    /// Whether something was saved by the user, according to what it says about that.
    pub fn is_me(&self, by: Option<&str>) -> bool {
        by == Some(&*shown(&self.me, LONGEST_NAME))
    }
    /// The key of the rule that was made from something in the team, given the id that it has there.
    pub fn accepted(&self, id: Id) -> String {
        format!("{ACCEPTED}{}:{id}", self.id)
    }
    /// Under which id the user's word about something in the team is kept.
    fn decided(&self, id: Id) -> Id {
        id.mixed_with(&self.id)
    }
}

/// A team that the user is in.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Team {
    /// Which one it is on this device. The memories of the first are numbered from 1,000,000,001 on.
    pub number: u64,
    /// Somebody in the team chose it, so do not take it for the user's words.
    pub name: String,
    /// What the others see beside what the user saves in it.
    pub me: String,
}

/// How the members of a team reach each other.
#[derive(Clone, Debug)]
pub enum Through {
    /// A folder that some service brings to all of them, such as a shared one in iCloud Drive or Dropbox.
    Folder(PathBuf),
    /// The address of a Wax server, with its key in front if it wants one: `https://key@wax.example.com`.
    Server(String),
}

/// What `teams/1.json` says. An empty file is one that somebody is about to write.
#[derive(Serialize, Deserialize)]
struct About {
    id: String,
    name: String,
    me: String,
    mask: String,
    #[serde(default)]
    left: bool,
    /// What this device was called in the lists of the team that the user has left.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    was: Vec<String>,
}
impl About {
    fn new(id: String, team: &str, me: &str) -> Result<Self> {
        let team = name(team)?;
        if !team.chars().any(char::is_alphabetic) {
            // It could be taken for the number of a team.
            return Err(Error::Invalid("the name of a team needs a letter"));
        }
        if id.parse::<Id>().is_err() {
            return Err(NOT_WHOLE);
        }
        Ok(Self { id, name: team, me: name(me)?, mask: random().to_string(), left: false, was: Vec::new() })
    }
    fn left(t: Membership, was: Vec<String>) -> Self {
        Self { id: t.id, name: t.name, me: t.me, mask: t.mask.to_string(), left: true, was }
    }
    fn read(number: u64, file: &[u8]) -> Option<(Membership, bool)> {
        let a: Self = serde_json::from_slice(file).ok()?;
        let mask = a.mask.parse().ok()?;
        Some((Membership { number, id: a.id, name: a.name, me: a.me, mask }, a.left))
    }
}

/// No two are the same.
fn random() -> Id {
    Id(*Code::new().bytes())
}

/// What somebody needs to join a team.
#[derive(Serialize, Deserialize)]
struct Invitation {
    id: String,
    name: String,
    code: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    server: Option<String>,
}
impl Invitation {
    fn read(text: &str) -> Result<Self> {
        let bare: String = text.chars().filter(|c| !c.is_whitespace()).collect();
        let json = bare.strip_prefix(INVITATION).and_then(|b| URL_SAFE_NO_PAD.decode(b).ok());
        json.and_then(|j| serde_json::from_slice(&j).ok()).ok_or(NOT_WHOLE)
    }
}
impl std::fmt::Display for Invitation {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        let json = serde_json::to_vec(self).map_err(|_| std::fmt::Error)?;
        write!(f, "{INVITATION}{}", URL_SAFE_NO_PAD.encode(json))
    }
}

/// The memory of its author that something in a team was made from.
pub(crate) fn copied(e: &Entry) -> Option<Id> {
    id_in(e.key.as_deref()?, COPY)
}
fn id_in(key: &str, begins: &str) -> Option<Id> {
    key.strip_prefix(begins)?.split(':').next()?.parse().ok()
}
/// Whether only Wax itself may give something this key. Otherwise an agent could have its words taken for a rule.
pub(crate) fn is_ours(key: &str) -> bool {
    key.starts_with(COPY) || key.starts_with(ACCEPTED)
}

fn name(given: &str) -> Result<String> {
    let name = given.split_whitespace().collect::<Vec<_>>().join(" ");
    match name.chars().count() {
        0 => Err(Error::Invalid("a team and everybody in it needs a name")),
        // The way that everybody will see it.
        1..=LONGEST_NAME if !name.chars().any(crate::unseen) => match shown(&name, LONGEST_NAME) {
            name if name.is_empty() => Err(Error::Invalid("nobody can see this name")),
            name => Ok(name),
        },
        1..=LONGEST_NAME => Err(Error::Invalid("there are characters in this name that nobody can see")),
        _ => Err(Error::Invalid("a name can have at most 40 characters")),
    }
}

impl Shared {
    /// The first number of what is in this store, less one.
    pub fn first(&self) -> u64 {
        self.team.as_ref().map_or(0, |t| t.number * EACH)
    }

    /// The id that something in this store has outside of it, if this is given the one that it has here, and the other
    /// way round. When it was made and what kind of id it is stay as they are.
    pub fn masked(&self, id: Id) -> Id {
        let Some(team) = &self.team else { return id };
        let mut masked = id;
        for (i, (b, m)) in masked.0.iter_mut().zip(team.mask.0).enumerate() {
            *b ^= match i {
                0..6 => 0,
                6 => m & 0x0F,
                8 => m & 0x3F,
                _ => m,
            };
        }
        masked
    }

    /// An entry the way it is given out: if it is a team's, it says so.
    pub fn dressed(&self, e: Entry) -> Entry {
        let Some(team) = &self.team else { return e };
        // Who saved it, and the notes that they made.
        let notes = e.meta.as_deref().and_then(|m| serde_json::from_str::<Map<String, Value>>(m).ok());
        let mut notes = notes.unwrap_or_default();
        // Everybody in the team can write anything there.
        let by = notes.get("by").and_then(Value::as_str).map(|by| shown(by, LONGEST_NAME));
        let meta = notes.remove("meta").map(|m| m.to_string());
        Entry {
            seq: e.seq + self.first(),
            id: self.masked(e.id),
            replaces: e.replaces.map(|id| self.masked(id)),
            who: if e.who == Who::User { Who::Member } else { e.who },
            team: Some(team.name.clone()),
            by: by.filter(|by| !by.is_empty()),
            meta,
            ..e
        }
    }
    pub fn all_dressed(&self, all: Vec<Entry>) -> Vec<Entry> {
        all.into_iter().map(|e| self.dressed(e)).collect()
    }
    /// The place in this store of an entry with this number, if it can be there.
    pub fn seq(&self, number: u64) -> Option<u64> {
        number.checked_sub(self.first()).filter(|&n| n < EACH)
    }
    /// The notes for something that is saved here.
    pub fn notes(&self, meta: Option<&str>) -> Result<Option<String>> {
        let Some(team) = &self.team else { return Ok(meta.map(str::to_owned)) };
        let meta: Option<Value> = meta
            .map(serde_json::from_str)
            .transpose()
            .map_err(|_| Error::Invalid("the notes on a memory have to be JSON"))?;
        let mut notes = serde_json::json!({ "by": team.me });
        if let Some(meta) = meta {
            notes["meta"] = meta;
        }
        Ok(Some(notes.to_string()))
    }

    fn teams_folder(&self) -> PathBuf {
        self.folder.join("teams")
    }

    /// The teams that the user is in, on this device, in the order of their numbers. Those that another program has
    /// joined or left are noticed here.
    pub fn teams(&self) -> Vec<Arc<Wax>> {
        if self.team.is_some() {
            return Vec::new();
        }
        let mut known = self.teams.lock().unwrap_or_else(|e| e.into_inner());
        // Not before, as somebody may just have added one.
        let (there, damaged) = look(&self.teams_folder());
        known.retain(|t| t.shared.team.as_ref().is_some_and(|t| there.contains(t)));
        let mut trouble = damaged.map(|file| {
            format!(
                "the memories of a team cannot be used: {} is damaged, which says which team it is",
                file.display()
            )
        });
        for t in there {
            if self.is_paused() || known.iter().any(|k| k.shared.team.as_ref() == Some(&t)) {
                continue;
            }
            match self.open_team(t) {
                Ok(team) => known.push(team),
                // The user's own memories can be used in any case.
                Err(e) => trouble = Some(format!("the memories of a team cannot be used: {e}")),
            }
        }
        self.note_trouble(trouble);
        known.sort_by_key(|t| t.shared.first());
        known.clone()
    }

    /// The same for one of them, which [`teams`](Self::teams) could not open or did not know yet.
    fn open_known(&self, t: Membership) -> Result<Arc<Wax>> {
        let mut known = self.teams.lock().unwrap_or_else(|e| e.into_inner());
        if self.is_paused() {
            // Whoever pauses it waits for this lock after saying so.
            return Err(Error::Paused);
        }
        if let Some(team) = known.iter().find(|k| k.shared.team.as_ref() == Some(&t)) {
            return Ok(team.clone());
        }
        let team = self.open_team(t)?;
        known.push(team.clone());
        known.sort_by_key(|t| t.shared.first());
        Ok(team)
    }

    /// The user's own store, also if this is that of a team.
    pub fn own(&self) -> Option<Arc<Self>> {
        self.above.upgrade()
    }

    fn open_team(&self, t: Membership) -> Result<Arc<Wax>> {
        let folder = self.teams_folder().join(t.number.to_string());
        Ok(Arc::new(Wax::for_team(&folder, self, t)?))
    }

    fn memberships(&self) -> Vec<Membership> {
        if self.team.is_some() { Vec::new() } else { memberships(&self.teams_folder()) }
    }

    /// Those that are known without looking for others, and those that the user is just joining.
    pub fn known_teams(&self) -> Vec<Arc<Wax>> {
        let mut all = self.teams.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let entering = self.entering.lock().unwrap_or_else(|e| e.into_inner());
        all.extend(entering.iter().filter_map(Weak::upgrade));
        all
    }

    /// Opens the store of a team that the user is about to be in. Whoever pauses the store waits for this one too.
    fn open_to_enter(&self, t: Membership) -> Result<Arc<Wax>> {
        let mut entering = self.entering.lock().unwrap_or_else(|e| e.into_inner());
        entering.retain(|t| t.strong_count() > 0);
        if self.is_paused() {
            return Err(Error::Paused);
        }
        let wax = self.open_team(t)?;
        entering.push(Arc::downgrade(&wax));
        Ok(wax)
    }

    /// Asks the store of every team something. If one of them cannot be used, that does not keep the others from it, and
    /// this returns false.
    pub fn each_team(&self, mut ask: impl FnMut(&Arc<Wax>, &Membership) -> Result<()>) -> Result<bool> {
        let mut whole = true;
        for t in self.teams() {
            let Some(team) = &t.shared.team else { continue };
            whole &= t.shared.worked(ask(&t, team))?.is_some();
        }
        Ok(whole && !self.lacks_a_team())
    }
    /// Notes what is wrong with the store of a team, if something is. That is nobody else's trouble, but a pause is.
    pub fn worked<T>(&self, done: Result<T>) -> Result<Option<T>> {
        let why = match &done {
            Err(Error::Paused) => return Err(Error::Paused),
            Err(e) => Some(format!("the memories of a team cannot be used: {e}")),
            Ok(_) => None,
        };
        self.note_trouble(why);
        Ok(done.ok())
    }

    /// Forgets what has to go because something else did: rules that came from a team which has forgotten them, and what
    /// the user shared with a team and has forgotten since. Mostly that is done at once, but not if it was forgotten on
    /// another device, or if a store could not be used then. It is not complete if one cannot be used now.
    pub fn follow(&self) -> Result<Forgotten> {
        let mut done = Forgotten { ids: Vec::new(), complete: true, notes: 0 };
        let whole = self.each_team(|t, team| {
            let (own, store) = (self.store()?, t.shared.store()?);
            let now = (own.last()?, store.last()?);
            // Only if something happened since.
            if self.followed().get(&team.number) == Some(&now) {
                return Ok(());
            }
            let mut gone = Vec::new();
            let begins = format!("{ACCEPTED}{}:", team.id);
            for (rule, key) in own.keys(&begins)? {
                let of = id_in(&key, &begins);
                if let Some(of) = of
                    && store.is_forgotten(of)?
                    && own.entry(rule)?.is_some_and(|r| r.current)
                {
                    gone.push(rule);
                }
            }
            if !gone.is_empty() {
                let one = own.forget(&gone)?;
                done.complete &= one.complete;
                done.notes += one.notes;
                done.ids.extend(one.ids);
                self.wake();
            }
            let mut gone = Vec::new();
            for (copy, key) in store.keys(COPY)? {
                if let Some(of) = id_in(&key, COPY)
                    && own.is_forgotten(of)?
                    && store.history(copy)?.iter().any(|v| v.text.is_some())
                {
                    gone.push(copy);
                }
            }
            if !gone.is_empty() {
                let one = store.forget(&gone)?;
                done.complete &= one.complete;
                done.notes += one.notes;
                done.ids.extend(one.ids.into_iter().map(|id| t.shared.masked(id)));
                t.shared.wake();
            }
            self.followed().insert(team.number, now);
            Ok(())
        })?;
        done.complete &= whole;
        Ok(done)
    }
    fn followed(&self) -> MutexGuard<'_, HashMap<u64, (u64, u64)>> {
        self.followed.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// The teams that the user of the store in a folder is in, without opening it.
pub fn teams_in(folder: &Path) -> Vec<Team> {
    memberships(&folder.join("teams")).into_iter().map(Membership::team).collect()
}

/// The store of a team is not to be used without the user's own one, or what others say in it would seem to be the
/// user's words.
pub(crate) fn is_own(folder: &Path) -> Result<()> {
    let folder = std::path::absolute(folder)?;
    let is_of_team = (|| {
        let teams = folder.parent().filter(|p| p.file_name().is_some_and(|n| n == "teams"))?;
        let number = folder.file_name()?.to_str()?.parse().ok()?;
        about(teams, number).exists().then_some(())
    })();
    match is_of_team {
        Some(()) => Err(Error::Invalid(
            "this is the store of a team; open the store that has it in its folder, and look for the team there",
        )),
        None => Ok(()),
    }
}

/// What the files in `teams` say, as far as they can be read.
fn memberships(folder: &Path) -> Vec<Membership> {
    look(folder).0
}
/// The same, and one of the files that cannot be read.
fn look(folder: &Path) -> (Vec<Membership>, Option<PathBuf>) {
    let (mut all, mut damaged) = (Vec::new(), None);
    // There is none if the user is in no team.
    let Ok(files) = fs::read_dir(folder) else { return (all, None) };
    let numbers =
        files.filter_map(|f| f.ok()?.file_name().to_str()?.strip_suffix(".json")?.parse::<u64>().ok());
    for number in numbers {
        let file = about(folder, number);
        let what = match fs::read(&file) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            // Somebody is joining now.
            Ok(what) if what.is_empty() => continue,
            what => what.ok(),
        };
        match what.and_then(|w| About::read(number, &w)) {
            Some((t, false)) => all.push(t),
            Some((_, true)) => {}
            None => damaged = Some(file),
        }
    }
    all.sort_by_key(|t| t.number);
    (all, damaged)
}

/// Which devices of a team this one was, each time that the user has left it.
fn left_as(folder: &Path, id: &str) -> Vec<Id> {
    let files = fs::read_dir(folder).into_iter().flatten().flatten();
    let about = files.filter_map(|f| serde_json::from_slice::<About>(&fs::read(f.path()).ok()?).ok());
    about.filter(|a| a.left && a.id == id).flat_map(|a| a.was).filter_map(|w| w.parse().ok()).collect()
}

fn about(folder: &Path, number: u64) -> PathBuf {
    folder.join(format!("{number}.json"))
}

/// Says in the file of a team what is true from now on.
fn write(folder: &Path, number: u64, a: &About) -> Result<()> {
    // Another name each time, because another program may be doing the same.
    let any = RandomState::new().hash_one(number);
    let new = folder.join(format!(".{number}-{any:x}"));
    let done = private(&new, true).and_then(|mut f| {
        io::Write::write_all(&mut f, &serde_json::to_vec(a)?)?;
        f.sync_all()?;
        drop(f);
        fs::rename(&new, about(folder, number))
    });
    if done.is_err() {
        let _ = fs::remove_file(&new);
    }
    Ok(done?)
}

/// Opens a file that only this user can read, and which must not be there yet unless it may be written `over`.
fn private(file: &Path, over: bool) -> io::Result<fs::File> {
    let mut make = fs::File::options();
    make.write(true);
    if over {
        make.create(true).truncate(true)
    } else {
        make.create_new(true)
    };
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut make, 0o600);
    make.open(file)
}

/// Takes the stores of teams away that the user has left, or never quite joined. Another program may still have one of
/// them open, which on Windows keeps it there for now.
pub(crate) fn clear(folder: &Path) {
    let folder = folder.join("teams");
    let Ok(files) = fs::read_dir(&folder) else { return };
    for f in files.flatten() {
        let Some(number) = f.file_name().to_str().and_then(|n| n.parse::<u64>().ok()) else { continue };
        let file = about(&folder, number);
        // If nobody knows what it says, the user may still be in the team.
        let Ok(what) = fs::read(&file) else { continue };
        let is_left = About::read(number, &what).is_some_and(|(_, left)| left);
        let old = |m: fs::Metadata| {
            m.modified().is_ok_and(|t| SystemTime::now().duration_since(t).is_ok_and(|d| d > JOINING))
        };
        if is_left || (what.is_empty() && fs::metadata(&file).is_ok_and(old)) {
            let _ = fs::remove_dir_all(f.path());
        }
    }
}

impl Wax {
    /// The teams that the user is in, also one whose store cannot be used. Then [`team`](Self::team) says why.
    pub fn teams(&self) -> Result<Vec<Team>> {
        self.shared.store()?;
        Ok(self.shared.memberships().into_iter().map(Membership::team).collect())
    }

    /// The store of one team, for what is only about that: what is in it, who shares it, and saving something there.
    /// It gives out memories the way that this store does.
    pub fn team(&self, number: u64) -> Result<Arc<Wax>> {
        self.shared.store()?;
        let is_it = |t: &Arc<Wax>| t.shared.team.as_ref().is_some_and(|t| t.number == number);
        if let Some(team) = self.shared.teams().into_iter().find(is_it) {
            return Ok(team);
        }
        match self.shared.memberships().into_iter().find(|t| t.number == number) {
            // This says why it is not among them.
            Some(t) => self.shared.open_known(t),
            None => Err(Error::Invalid("there is no team with this number")),
        }
    }

    /// The teams that have something for a project of the user's.
    pub fn teams_with(&self, space: &str) -> Result<Vec<Team>> {
        let mut all = Vec::new();
        self.shared.each_team(|t, team| {
            if t.spaces()?.iter().any(|(s, _)| is_same_project(s, space)) {
                all.push(team.clone().team());
            }
            Ok(())
        })?;
        Ok(all)
    }

    /// The store of the team that a memory is in, if it is in one.
    pub fn team_of(&self, e: &Entry) -> Result<Option<Arc<Wax>>> {
        match e.seq / EACH {
            0 => Ok(None),
            number => self.team(number).map(Some),
        }
    }

    /// Begins a team. The others can join with its [invitation](Self::invitation), and see what this user is called
    /// there, `me`, beside whatever the user saves in it.
    #[cfg(not(target_family = "wasm"))]
    pub fn begin_team(&self, name: &str, me: &str, through: &Through) -> Result<Team> {
        crate::net::now(self.new_team(name, me, through))
    }
    pub(crate) async fn new_team(&self, team: &str, me: &str, through: &Through) -> Result<Team> {
        let a = About::new(random().to_string(), team, me)?;
        self.enter(a, async |wax: &Wax, me: &str| match through {
            Through::Folder(folder) => wax.share(folder, me).map(|_| ()),
            Through::Server(address) => wax.begin_on(address, me).await.map(|_| ()),
        })
        .await
    }

    /// Joins the team that an invitation is to. If its members reach each other through a folder, this has to be given
    /// here, because it may be in another place on every computer.
    ///
    /// After a [`renew`](Self::renew), all who stay join again. Then this fails with [`Error::Moves`] unless it is to
    /// be done `anyway`, because somebody who was kept out can make an invitation as well that has the team go on in a
    /// place of their own.
    #[cfg(not(target_family = "wasm"))]
    pub fn join_team(&self, invitation: &str, me: &str, folder: Option<&Path>, anyway: bool) -> Result<Team> {
        crate::net::now(self.enter_team(invitation, me, folder, anyway))
    }
    pub(crate) async fn enter_team(
        &self,
        invitation: &str,
        me: &str,
        folder: Option<&Path>,
        anyway: bool,
    ) -> Result<Team> {
        let i = Invitation::read(invitation)?;
        let a = About::new(i.id, &i.name, me)?;
        let through = match (i.server, folder) {
            (Some(address), None) => Through::Server(address),
            (None, Some(folder)) => Through::Folder(folder.into()),
            (Some(_), Some(_)) => {
                return Err(Error::Invalid("this team shares through a server, so it needs no folder"));
            }
            (None, None) => {
                return Err(Error::Invalid(
                    "this team shares through a folder; say where it is on this computer",
                ));
            }
        };
        let join = async |wax: &Wax, me: &str| match &through {
            Through::Folder(folder) => wax.join(folder, &i.code, me).map(|_| ()),
            Through::Server(address) => wax.enter_on(address, &i.code, me).await.map(|_| ()),
        };
        let Some(known) = self.shared.memberships().into_iter().find(|t| t.id == a.id) else {
            return self.enter(a, join).await;
        };
        let team = self.team(known.number)?;
        let code = team.sharing()?.map(|s| s.code.to_string());
        if code.is_some() && code == Code::parse(&i.code).map(|c| c.to_string()) {
            return Err(ALREADY);
        }
        if known.name != a.name {
            return Err(Error::Invalid(
                "this invitation gives another name to a team that you are in already, so it is not from Wax",
            ));
        }
        if !anyway {
            return Err(Error::Moves(brief::quoted(&known.name)));
        }
        // It has another code now, which somebody who is not in it any more does not have.
        join(&team, &known.me).await?;
        team.go_on().await;
        Ok(known.team())
    }

    fn as_team(&self) -> Result<Team> {
        Ok(self.shared.team.clone().ok_or(NOT_A_TEAM)?.team())
    }

    /// The server that this was shared through before, if it was one, has to hear that this is over.
    async fn go_on(&self) {
        let _ = self.shared.tell_servers(Some(Instant::now() + GOODBYE)).await;
        self.shared.share_now();
    }

    /// Makes a store for a team and shares it. If that fails, nothing of it stays.
    async fn enter(&self, a: About, share: impl AsyncFnOnce(&Wax, &str) -> Result<()>) -> Result<Team> {
        if self.shared.team.is_some() {
            return Err(Error::Invalid("a team cannot have teams of its own"));
        }
        self.shared.store()?;
        let folder = self.shared.teams_folder();
        fs::create_dir_all(&folder)?;
        let taken = fs::read_dir(&folder)?.filter_map(|f| {
            let name = f.ok()?.file_name();
            let name = name.to_str()?;
            name.strip_suffix(".json").unwrap_or(name).parse::<u64>().ok()
        });
        let mut number = taken.max().unwrap_or(0) + 1;
        while let Err(e) = private(&about(&folder, number), false) {
            if e.kind() != io::ErrorKind::AlreadyExists {
                return Err(e.into());
            }
            number += 1;
        }
        let done = async {
            let bytes = serde_json::to_vec(&a).map_err(io::Error::from)?;
            let (t, _) = About::read(number, &bytes).ok_or(NOT_A_TEAM)?;
            let wax = self.shared.open_to_enter(t)?;
            share(&wax, &a.me).await?;
            // If the user has left this team before while nobody could be told, the others still have that device.
            for was in left_as(&folder, &a.id) {
                let _ = wax.remove_device(was);
            }
            let end = || -> Result<()> {
                // A pause waits for this.
                let _store = wax.shared.store()?;
                let _alone = Alone::wait(&folder.join("lock"))?;
                // Somebody may have been joining it twice at the same time.
                if memberships(&folder).iter().any(|t| t.id == a.id) {
                    return Err(ALREADY);
                }
                let mut known = self.shared.teams.lock().unwrap_or_else(|e| e.into_inner());
                write(&folder, number, &a)?;
                known.push(wax.clone());
                Ok(())
            };
            if let Err(e) = end() {
                let _ = wax.leave().await;
                return Err(e);
            }
            wax.as_team()
        };
        let done = done.await;
        if done.is_err() {
            let _ = fs::remove_dir_all(folder.join(number.to_string()));
            let _ = fs::remove_file(about(&folder, number));
        }
        done
    }

    /// Leaves a team. Its memories are erased on this device, also those that the user saved there; the others keep all
    /// of them. If something that the user did there has not reached them and cannot now, this fails with
    /// [`Error::Unsent`] and the user stays in the team, unless it is to be left `anyway`. False if the server has yet
    /// to hear of it.
    #[cfg(not(target_family = "wasm"))]
    pub fn leave_team(&self, number: u64, anyway: bool) -> Result<bool> {
        crate::net::now(self.quit_team(number, anyway))
    }
    pub(crate) async fn quit_team(&self, number: u64, anyway: bool) -> Result<bool> {
        let is_it = |t: &Membership| t.number == number;
        let known = self.shared.memberships().into_iter().find(is_it);
        let known = known.ok_or(Error::Invalid("there is no team with this number"))?;
        let was = self.team(number).and_then(|t| t.shared.store()?.own_devices()).unwrap_or_default();
        let told = match self.leave_the_others(number, anyway).await {
            Err(Error::Paused) => return Err(Error::Paused),
            // Such as a store that is damaged.
            Err(_) if anyway => false,
            told => told?,
        };
        let was = was.iter().map(Id::to_string).collect();
        write(&self.shared.teams_folder(), number, &About::left(known, was))?;
        // Nobody finds it any more. Once nobody uses it, its files can go.
        self.shared.teams();
        clear(&self.shared.folder);
        Ok(told)
    }
    async fn leave_the_others(&self, number: u64, anyway: bool) -> Result<bool> {
        // Also what the user has forgotten meanwhile.
        self.shared.follow()?;
        let team = self.team(number)?;
        if team.sharing()?.is_none() {
            let left = team.shared.store()?.unsent()?;
            return if left > 0 && !anyway { Err(Error::Unsent(left)) } else { Ok(true) };
        }
        if team.shared.store()?.unsent()? > 0 {
            let sent = team.sync_all(Duration::from_secs(20), true).await;
            if let Err(Error::Paused) = sent {
                return Err(Error::Paused);
            }
            let left = team.shared.store()?.unsent()?;
            if left > 0 && !anyway {
                return Err(Error::Unsent(left));
            }
        }
        team.leave().await
    }

    /// What somebody needs to join this team. Whoever has it can read all that is in it.
    pub fn invitation(&self) -> Result<String> {
        let t = self.shared.team.clone().ok_or(NOT_A_TEAM)?;
        let s = self.sharing()?.ok_or(Error::Invalid("this team is not shared"))?;
        Ok(Invitation { id: t.id, name: t.name, code: s.code.to_string(), server: s.server }.to_string())
    }

    /// Has the team go on with another code and in another place, so that somebody who is not to be in it any more gets
    /// nothing new. That person keeps what is there now. All others need the new [invitation](Self::invitation). If this
    /// fails, everything is as before. They should take it from this user only, since whoever is kept out could send them
    /// another one.
    #[cfg(not(target_family = "wasm"))]
    pub fn renew(&self, through: &Through) -> Result<()> {
        crate::net::now(self.begin_again(through))
    }
    pub(crate) async fn begin_again(&self, through: &Through) -> Result<()> {
        let me = &self.shared.team.as_ref().ok_or(NOT_A_TEAM)?.me;
        match through {
            Through::Folder(folder) => self.share(folder, me).map(|_| ())?,
            Through::Server(address) => self.begin_on(address, me).await.map(|_| ())?,
        }
        self.go_on().await;
        Ok(())
    }

    /// Gives a team a copy of some of the user's own memories. What the team has of them already is brought up to date.
    /// Everybody in it sees them from then on, with the name of the project that they belong to, or that of `space`.
    pub fn share_with(&self, number: u64, ids: &[Id], space: Option<&str>) -> Result<Saved> {
        let (team, own) = (self.team(number)?, self.shared.store()?);
        let theirs = team.shared.store()?;
        let mut all = Vec::new();
        for &id in ids {
            let e = own.entry(id)?.filter(|e| e.current).ok_or(Error::NotFound(id))?;
            all.push((e, own.history(id)?));
        }
        let mut saved = Saved::default();
        for (e, history) in all {
            let text = e.text.as_deref().ok_or(Error::NotFound(e.id))?;
            // There, nothing that a note was made from sees to it that it goes. This copy does.
            let who = if e.who == Who::Note { Who::Agent } else { e.who };
            let mut copies = Vec::new();
            for v in &history {
                copies.extend(theirs.with_key(&format!("{COPY}{}", v.id))?);
            }
            let mut there = None;
            for c in &copies {
                there = there.or(theirs.history(c.id)?.into_iter().rfind(|v| v.current));
            }
            saved.ids.push(match there {
                Some(old) if old.text.as_deref() == Some(text) => team.shared.masked(old.id),
                Some(old) => {
                    saved.new += 1;
                    team.correct(team.shared.masked(old.id), text, who)?
                }
                None => {
                    saved.new += 1;
                    // It may have been there before and be forgotten, but now the user wants it there.
                    let key = match copies.len() {
                        0 => format!("{COPY}{}", e.id),
                        n => format!("{COPY}{}:{n}", e.id),
                    };
                    let space = space.unwrap_or(if e.space == crate::NOWHERE { "" } else { &e.space });
                    let new = New {
                        text: text.into(),
                        who,
                        space: space.into(),
                        at: Some(e.at),
                        key: Some(key),
                        until: e.until,
                        ..New::default()
                    };
                    team.save(&[new])?.ids[0]
                }
            });
        }
        Ok(saved)
    }

    /// The teams that have a copy of one of the user's own memories, and that copy. Not those that cannot be used now.
    pub fn shared_with(&self, id: Id) -> Result<Vec<Entry>> {
        Ok(self.copies_of(id)?.0)
    }
    /// The same, and whether that is all.
    fn copies_of(&self, id: Id) -> Result<(Vec<Entry>, bool)> {
        let (mut all, versions) = (Vec::new(), self.shared.store()?.history(id)?);
        let whole = self.shared.each_team(|t, _| {
            let store = t.shared.store()?;
            for v in &versions {
                for (copy, _) in store.keys(&format!("{COPY}{}", v.id))? {
                    let now = store.history(copy)?.into_iter().rfind(|v| v.current);
                    all.extend(now.map(|e| t.shared.dressed(e)));
                }
            }
            Ok(())
        })?;
        Ok((all, whole))
    }

    /// Whether somebody else in a team has changed what the user shared with it. Forgetting the user's own memory erases
    /// that too, and also what was shared of the notes that were made from it. This fails if a team cannot be asked now.
    pub fn is_changed_by_others(&self, id: Id) -> Result<bool> {
        for note in self.shared.store()?.notes_from(id)? {
            if self.is_changed_by_others(note)? {
                return Ok(true);
            }
        }
        let (copies, whole) = self.copies_of(id)?;
        for copy in copies {
            let team = self.team_of(&copy)?;
            let team = team.as_ref().and_then(|t| t.shared.team.as_ref());
            if !team.is_some_and(|t| t.is_me(copy.by.as_deref())) {
                return Ok(true);
            }
        }
        if whole { Ok(false) } else { Err(NOT_KNOWN) }
    }

    /// The store that has a memory, this one or that of a team, and the id that it has there.
    pub(crate) fn home_of(&self, id: Id) -> Result<Option<(Arc<Shared>, Id)>> {
        let here = self.shared.masked(id);
        if self.shared.store()?.entry(here)?.is_some() {
            return Ok(Some((self.shared.clone(), here)));
        }
        let mut lost = Ok(None);
        for t in self.shared.teams() {
            let there = t.shared.masked(id);
            match t.shared.store().and_then(|s| s.entry(there)) {
                Ok(Some(_)) => return Ok(Some((t.shared.clone(), there))),
                Ok(None) => {}
                // It may be in there, unless another one has it.
                Err(e) => lost = Err(e),
            }
        }
        lost
    }

    /// Forgets memories in this store, and where the user shared them, and those that are in a team for all of it.
    pub(crate) fn forget_everywhere(&self, ids: &[Id]) -> Result<Forgotten> {
        let mut homes: Vec<(Arc<Shared>, Vec<Id>)> = Vec::new();
        let mut add = |home: &Arc<Shared>, id: Id| match homes.iter_mut().find(|h| Arc::ptr_eq(&h.0, home)) {
            Some(h) => h.1.push(id),
            None => homes.push((home.clone(), vec![id])),
        };
        // All or nothing, as far as that goes with several stores.
        for &id in ids {
            let (home, there) = self.home_of(id)?.ok_or(Error::NotFound(id))?;
            add(&home, there);
        }
        // The own store first. Whatever goes wrong after that, the copies in teams follow later.
        homes.sort_by_key(|h| h.0.first());
        // This may be the store of a team, of which the user has accepted something.
        let own = self.shared.own().unwrap_or_else(|| self.shared.clone());
        let copies = copies_of_all(&own, &homes)?;
        let (mut gone, mut complete, mut notes) = (Vec::new(), true, 0);
        for (home, ids) in homes {
            let one = home.store()?.forget(&ids)?;
            gone.extend(one.ids.into_iter().map(|id| home.masked(id)));
            complete &= one.complete;
            notes += one.notes;
            home.wake();
        }
        // What was accepted from one team may have been shared with another.
        loop {
            let copies = own.follow()?;
            complete &= copies.complete;
            notes += copies.notes;
            if copies.ids.is_empty() {
                break;
            }
        }
        for (home, id) in copies {
            if !gone.contains(&home.masked(id)) && home.store()?.is_forgotten(id)? {
                gone.push(home.masked(id));
            }
        }
        Ok(Forgotten { ids: gone, complete, notes })
    }

    /// What others in the teams said that sounds like a rule, or what they or an agent want to be one, unless the user
    /// has decided about it. The newest first.
    pub(crate) fn suggested_by_teams(&self, look: &Shelves) -> Result<Vec<Entry>> {
        let own = self.shared.store()?;
        let mut all = Vec::new();
        self.shared.each_team(|t, team| {
            let store = t.shared.store()?;
            let said = store.rules(&Shelves::default(), i64::MIN..i64::MAX, usize::MAX)?;
            let mut some: Vec<Entry> = said.into_iter().map(|r: Rule| r.entry).collect();
            // The user's own words are a rule already, where they said them.
            some.retain(|e| !team.is_me(t.shared.dressed(e.clone()).by.as_deref()));
            some.extend(store.suggestions(&Shelves::default(), usize::MAX)?);
            for e in some {
                let is_short = e.text.as_ref().is_some_and(|t| t.len() <= LONGEST_SUGGESTION);
                let fits = look.spaces.is_empty()
                    || look.spaces.iter().any(|s| *s == e.space || is_same_project(s, &e.space));
                if is_short
                    && fits
                    && own.keys(&team.accepted(e.id))?.is_empty()
                    && !own.is_turned_down(team.decided(e.id))?
                {
                    all.push(t.shared.dressed(e));
                }
            }
            Ok(())
        })?;
        all.sort_by_key(|e| std::cmp::Reverse(e.at));
        Ok(all)
    }

    /// The user says of something in a team, given the id that it has there, whether it is a rule for them. If it is,
    /// they get a copy of it.
    pub(crate) fn set_team_rule(&self, home: &Shared, id: Id, rule: bool) -> Result<Id> {
        let (outside, team) = (home.masked(id), home.team.as_ref().ok_or(NOT_A_TEAM)?);
        let e = home.store()?.entry(id)?.filter(|e| e.current).ok_or(Error::NotFound(outside))?;
        let (own, key) = (self.shared.store()?, team.accepted(id));
        let before = own.with_key(&key)?;
        if let Some(old) = before.iter().find(|b| b.current) {
            return own.set_rule(old.id, rule);
        }
        if !rule {
            own.turn_down(team.decided(id))?;
            return Ok(outside);
        }
        let new = New {
            text: e.text.ok_or(Error::NotFound(outside))?,
            space: self.space_for(&e.space)?,
            key: Some(if before.is_empty() { key } else { format!("{key}:{}", before.len()) }),
            rule: true,
            ..New::default()
        };
        Ok(self.save(&[new])?.ids[0])
    }

    /// The project of the user that is the one which a team calls so.
    fn space_for(&self, theirs: &str) -> Result<String> {
        let known = self.shared.store()?.all_spaces()?;
        if theirs.is_empty() || known.iter().any(|k| k == theirs) {
            return Ok(theirs.into());
        }
        let mut same = known.into_iter().filter(|k| is_same_project(k, theirs));
        match (same.next(), same.next()) {
            (Some(_), Some(_)) => Err(Error::Invalid(
                "you have several projects with this name, so save the rule yourself in the one that it is for",
            )),
            (one, _) => Ok(one.unwrap_or_else(|| theirs.into())),
        }
    }
}

/// What goes with memories that are about to be forgotten: their copies in teams, and rules that came from them. Another
/// thread or program may be the one that forgets them, so what [`follow`](Shared::follow) says is not enough to know.
fn copies_of_all(own: &Arc<Shared>, homes: &[(Arc<Shared>, Vec<Id>)]) -> Result<Vec<(Arc<Shared>, Id)>> {
    let mut all: Vec<(Arc<Shared>, Id)> = Vec::new();
    // Every version that is not forgotten yet.
    let add = |all: &mut Vec<(Arc<Shared>, Id)>, home: &Arc<Shared>, id: Id| -> Result<()> {
        for v in home.store()?.history(id)?.iter().filter(|v| v.text.is_some()) {
            if !all.iter().any(|(h, id)| Arc::ptr_eq(h, home) && *id == v.id) {
                all.push((home.clone(), v.id));
            }
        }
        Ok(())
    };
    for (home, ids) in homes {
        ids.iter().try_for_each(|id| add(&mut all, home, *id))?;
    }
    let mut next = 0;
    while let Some((home, id)) = all.get(next).cloned() {
        next += 1;
        let mut look = |there: &Arc<Shared>, key: &str| -> Result<()> {
            let copies = there.store()?.keys(key)?;
            copies.into_iter().try_for_each(|(copy, _)| add(&mut all, there, copy))
        };
        match &home.team {
            None => _ = own.each_team(|t, _| look(&t.shared, &format!("{COPY}{id}")))?,
            Some(team) => look(own, &team.accepted(id))?,
        }
    }
    Ok(all)
}

const NOT_WHOLE: Error = Error::Invalid("this is not a whole invitation to a team; it begins with wax-team-");
const NOT_KNOWN: Error = Error::Invalid(
    "the memories of a team cannot be used now, so nobody knows whether somebody in it has changed this",
);
const NOT_A_TEAM: Error = Error::Invalid("this is not the store of a team");
const ALREADY: Error = Error::Invalid("you are in this team already");
