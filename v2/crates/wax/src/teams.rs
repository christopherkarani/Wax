//! Memories that several people share.
//!
//! A team has a store of its own on every device, inside the folder of the user's store, and that is shared like
//! any other: through a folder or a Wax server, encrypted with a code that only the team has. So nothing gets into
//! it but what somebody put there, and forgetting something there reaches every member as it reaches the devices
//! of one user.
//!
//! What must stay true:
//! - Nothing that others in a team say is ever a rule of the user, only a suggestion.
//! - What is forgotten in the user's own store is forgotten as well where the user had shared it.
//! - The user's copy of a suggestion that became a rule goes when the team forgets it, unless the user changed it.
//!
//! `teams/1.json` says which team it is and `teams/1` is its store. The number is never used again.

use crate::{
    Entry, Error, Forgotten, Id, New, Result, Rule, Saved, Shelves, Wax, Who,
    engine::Shared,
    everywhere::{EACH, is_same_project},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::{
    fs,
    hash::{BuildHasher, RandomState},
    io,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime},
};
use wax_store::{Code, LONGEST_SUGGESTION};

/// The longest name of a team or of somebody in it, in characters.
const LONGEST_NAME: usize = 40;
/// Joining takes no longer than this. What is left of it after that is taken away.
const JOINING: Duration = Duration::from_secs(3600);
/// How an invitation begins, so that people can tell what it is.
const INVITATION: &str = "wax-team-";
/// How the key of something begins that the user shared with a team, and of a rule that came from one. Then follows
/// the id of what it was made from.
const COPY: &str = "shared:";
const ACCEPTED: &str = "team:";

/// Which team a store is of, and who the user is there.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Membership {
    pub number: u64,
    /// The same for everybody in it.
    pub id: String,
    pub name: String,
    pub me: String,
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
    #[serde(default)]
    left: bool,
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
        json.and_then(|j| serde_json::from_slice(&j).ok())
            .ok_or(Error::Invalid("this is not a whole invitation to a team; it begins with wax-team-"))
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
    e.key.as_deref()?.strip_prefix(COPY)?.split(':').next()?.parse().ok()
}
/// The key of the rule that was made from something in a team.
pub(crate) fn accepted(id: Id) -> String {
    format!("{ACCEPTED}{id}")
}

fn name(given: &str) -> Result<String> {
    let name = given.split_whitespace().collect::<Vec<_>>().join(" ");
    match name.chars().count() {
        0 => Err(Error::Invalid("a team and everybody in it needs a name")),
        1..=LONGEST_NAME if !name.chars().any(crate::unseen) => Ok(name),
        1..=LONGEST_NAME => Err(Error::Invalid("there are characters in this name that nobody can see")),
        _ => Err(Error::Invalid("a name can have at most 40 characters")),
    }
}

impl Shared {
    /// The first number of what is in this store, less one.
    pub fn first(&self) -> u64 {
        self.team.as_ref().map_or(0, |t| t.number * EACH)
    }

    /// An entry the way it is given out: if it is a team's, it says so.
    pub fn dressed(&self, e: Entry) -> Entry {
        let Some(team) = &self.team else { return e };
        // Who saved it, and the notes that they made.
        let notes = e.meta.as_deref().and_then(|m| serde_json::from_str::<Map<String, Value>>(m).ok());
        let mut notes = notes.unwrap_or_default();
        let by = notes.get("by").and_then(Value::as_str).map(str::to_owned);
        let meta = notes.remove("meta").map(|m| m.to_string());
        Entry {
            seq: e.seq + self.first(),
            who: if e.who == Who::User { Who::Member } else { e.who },
            team: Some(team.name.clone()),
            by,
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
        let there = memberships(&self.teams_folder());
        let mut known = self.teams.lock().unwrap_or_else(|e| e.into_inner());
        known.retain(|t| t.shared.team.as_ref().is_some_and(|t| there.contains(t)));
        let mut trouble = None;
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

    fn open_team(&self, t: Membership) -> Result<Arc<Wax>> {
        let folder = self.teams_folder().join(t.number.to_string());
        Ok(Arc::new(Wax::for_team(&folder, self, t)?))
    }

    /// Those that are known without looking for others.
    pub fn known_teams(&self) -> Vec<Arc<Wax>> {
        self.teams.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Forgets rules that came from a team which has forgotten them. Returns whether there were any.
    pub fn follow_teams(&self) -> Result<bool> {
        let teams = self.teams();
        if teams.is_empty() {
            return Ok(false);
        }
        let store = self.store()?;
        let mut gone = Vec::new();
        for rule in store.with_key(ACCEPTED)? {
            let of =
                rule.key.as_deref().and_then(|k| k.strip_prefix(ACCEPTED)?.split(':').next()?.parse().ok());
            let (Some(of), true) = (of, rule.current) else { continue };
            for t in &teams {
                gone.extend(t.shared.store()?.entry(of)?.filter(|e| e.text.is_none()).map(|_| rule.id));
            }
        }
        Ok(!gone.is_empty() && !store.forget(&gone)?.ids.is_empty())
    }
}

/// The teams that the user of the store in a folder is in, without opening it.
pub fn teams_in(folder: &Path) -> Vec<Team> {
    let all = memberships(&folder.join("teams")).into_iter();
    all.map(|t| Team { number: t.number, name: t.name, me: t.me }).collect()
}

/// What the files in `teams` say.
fn memberships(folder: &Path) -> Vec<Membership> {
    // There is none if the user is in no team.
    let Ok(files) = fs::read_dir(folder) else { return Vec::new() };
    let numbers =
        files.filter_map(|f| f.ok()?.file_name().to_str()?.strip_suffix(".json")?.parse::<u64>().ok());
    let about = |number| {
        let a: About = serde_json::from_slice(&fs::read(about(folder, number)).ok()?).ok()?;
        (!a.left).then_some(Membership { number, id: a.id, name: a.name, me: a.me })
    };
    let mut all: Vec<Membership> = numbers.filter_map(about).collect();
    all.sort_by_key(|t| t.number);
    all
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
        let what = fs::read(&file).unwrap_or_default();
        let is_left = serde_json::from_slice::<About>(&what).is_ok_and(|a| a.left);
        let old = |m: fs::Metadata| {
            m.modified().is_ok_and(|t| SystemTime::now().duration_since(t).is_ok_and(|d| d > JOINING))
        };
        if is_left || (what.is_empty() && fs::metadata(&file).is_ok_and(old)) {
            let _ = fs::remove_dir_all(f.path());
        }
    }
}

impl Wax {
    /// The teams that the user is in.
    pub fn teams(&self) -> Result<Vec<Team>> {
        self.shared.store()?;
        let team = |t: &Arc<Wax>| {
            let t = t.shared.team.clone()?;
            Some(Team { number: t.number, name: t.name, me: t.me })
        };
        Ok(self.shared.teams().iter().filter_map(team).collect())
    }

    /// The store of one team, for what is only about that: what is in it, who shares it, and saving something there.
    /// It gives out memories the way that this store does.
    pub fn team(&self, number: u64) -> Result<Arc<Wax>> {
        self.shared.store()?;
        let is_it = |t: &Arc<Wax>| t.shared.team.as_ref().is_some_and(|t| t.number == number);
        self.shared.teams().into_iter().find(is_it).ok_or(Error::Invalid("there is no team with this number"))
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
        // No two are the same.
        let id = Id(*Code::new().bytes()).to_string();
        let a = About { id, name: name(team)?, me: name(me)?, left: false };
        self.enter(a, async |wax: &Wax, me: &str| match through {
            Through::Folder(folder) => wax.share(folder, me).map(|_| ()),
            Through::Server(address) => wax.begin_on(address, me).await.map(|_| ()),
        })
        .await
    }

    /// Joins the team that an invitation is to. If its members reach each other through a folder, this has to be given
    /// here, because it may be in another place on every computer.
    #[cfg(not(target_family = "wasm"))]
    pub fn join_team(&self, invitation: &str, me: &str, folder: Option<&Path>) -> Result<Team> {
        crate::net::now(self.enter_team(invitation, me, folder))
    }
    pub(crate) async fn enter_team(&self, invitation: &str, me: &str, folder: Option<&Path>) -> Result<Team> {
        let i = Invitation::read(invitation)?;
        let a = About { id: i.id, name: name(&i.name)?, me: name(me)?, left: false };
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
        let known =
            self.shared.teams().into_iter().find(|t| t.shared.team.as_ref().is_some_and(|t| t.id == a.id));
        let Some(known) = known else { return self.enter(a, join).await };
        let code = known.sharing()?.map(|s| s.code.to_string());
        if code.as_deref() == Code::parse(&i.code).map(|c| c.to_string()).as_deref() {
            return Err(Error::Invalid("you are in this team already"));
        }
        // It has another code now, which somebody who is not in it any more does not have.
        if code.is_some() {
            known.leave().await?;
        }
        join(&known, &known.shared.team.as_ref().map_or(me.into(), |t| t.me.clone())).await?;
        known.as_team()
    }

    fn as_team(&self) -> Result<Team> {
        let t = self.shared.team.clone().ok_or(NOT_A_TEAM)?;
        Ok(Team { number: t.number, name: t.name, me: t.me })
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
        let t = Membership { number, id: a.id.clone(), name: a.name.clone(), me: a.me.clone() };
        let done = async {
            let wax = self.shared.open_team(t)?;
            share(&wax, &a.me).await?;
            wax.as_team()
        };
        let done = done.await.and_then(|team| write(&folder, number, &a).map(|()| team));
        if done.is_err() {
            let _ = fs::remove_dir_all(folder.join(number.to_string()));
            let _ = fs::remove_file(about(&folder, number));
        } else {
            self.shared.teams();
        }
        done
    }

    /// Leaves a team. Its memories are erased on this device, also those that the user saved there; the others get what
    /// is new, if that is possible now, and keep all of them. False if the server has yet to hear of it.
    #[cfg(not(target_family = "wasm"))]
    pub fn leave_team(&self, number: u64) -> Result<bool> {
        crate::net::now(self.quit_team(number))
    }
    pub(crate) async fn quit_team(&self, number: u64) -> Result<bool> {
        let team = self.team(number)?;
        let told = if team.sharing()?.is_some() {
            // What was saved last should still reach the others.
            let _ = team.sync_all(Duration::from_secs(20), true).await;
            team.leave().await?
        } else {
            true
        };
        let t = team.shared.team.clone().ok_or(NOT_A_TEAM)?;
        write(&self.shared.teams_folder(), number, &About { id: t.id, name: t.name, me: t.me, left: true })?;
        // Nobody finds it any more. Once nobody uses it, its files can go.
        self.shared.teams();
        drop(team);
        clear(&self.shared.folder);
        Ok(told)
    }

    /// What somebody needs to join this team. Whoever has it can read all that is in it.
    pub fn invitation(&self) -> Result<String> {
        let t = self.shared.team.clone().ok_or(NOT_A_TEAM)?;
        let s = self.sharing()?.ok_or(Error::Invalid("this team is not shared"))?;
        Ok(Invitation { id: t.id, name: t.name, code: s.code.to_string(), server: s.server }.to_string())
    }

    /// Has the team go on with another code and in another place, so that somebody who is not to be in it any more gets
    /// nothing new. That person keeps what is there now. All others need the new [invitation](Self::invitation).
    #[cfg(not(target_family = "wasm"))]
    pub fn renew(&self, through: &Through) -> Result<()> {
        crate::net::now(self.begin_again(through))
    }
    pub(crate) async fn begin_again(&self, through: &Through) -> Result<()> {
        let me = self.shared.team.as_ref().ok_or(NOT_A_TEAM)?.me.clone();
        if self.sharing()?.is_some() {
            self.leave().await?;
        }
        match through {
            Through::Folder(folder) => self.share(folder, &me).map(|_| ()),
            Through::Server(address) => self.begin_on(address, &me).await.map(|_| ()),
        }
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
            let mut copies = Vec::new();
            for v in &history {
                copies.extend(theirs.with_key(&format!("{COPY}{}", v.id))?);
            }
            let mut there = None;
            for c in &copies {
                there = there.or(theirs.history(c.id)?.into_iter().rfind(|v| v.current));
            }
            saved.ids.push(match there {
                Some(old) if old.text.as_deref() == Some(text) => old.id,
                Some(old) => {
                    saved.new += 1;
                    team.correct(old.id, text, e.who)?
                }
                None => {
                    saved.new += 1;
                    // It may have been there before and be forgotten, but now the user wants it there.
                    let key = match copies.len() {
                        0 => format!("{COPY}{}", e.id),
                        n => format!("{COPY}{}:{n}", e.id),
                    };
                    let space = space.unwrap_or(if e.space == crate::NOWHERE { "" } else { &e.space });
                    team.remember(New {
                        text: text.into(),
                        who: e.who,
                        space: space.into(),
                        at: Some(e.at),
                        key: Some(key),
                        until: e.until,
                        ..New::default()
                    })?
                }
            });
        }
        Ok(saved)
    }

    /// The teams that have a copy of one of the user's own memories, and that copy.
    pub fn shared_with(&self, id: Id) -> Result<Vec<Entry>> {
        let mut all = Vec::new();
        for v in self.shared.store()?.history(id)? {
            for t in self.shared.teams() {
                let store = t.shared.store()?;
                for c in store.with_key(&format!("{COPY}{}", v.id))? {
                    let now = store.history(c.id)?.into_iter().rfind(|v| v.current);
                    all.extend(now.map(|e| t.shared.dressed(e)));
                }
            }
        }
        Ok(all)
    }

    /// The store that has a memory: this one, or that of a team.
    pub(crate) fn home_of(&self, id: Id) -> Result<Option<Arc<Shared>>> {
        for one in
            [self.shared.clone()].into_iter().chain(self.shared.teams().iter().map(|t| t.shared.clone()))
        {
            if one.store()?.entry(id)?.is_some() {
                return Ok(Some(one));
            }
        }
        Ok(None)
    }

    /// Forgets memories in this store, and where the user shared them, and those that are in a team for all of it.
    pub(crate) fn forget_everywhere(&self, ids: &[Id]) -> Result<Forgotten> {
        let mut homes: Vec<(Arc<Shared>, Vec<Id>)> = Vec::new();
        let mut add = |home: Arc<Shared>, id: Id| match homes.iter_mut().find(|h| Arc::ptr_eq(&h.0, &home)) {
            Some(h) => h.1.push(id),
            None => homes.push((home, vec![id])),
        };
        // All or nothing, as far as that goes with several stores.
        for &id in ids {
            let home = self.home_of(id)?.ok_or(Error::NotFound(id))?;
            if Arc::ptr_eq(&home, &self.shared) && self.shared.team.is_none() {
                for t in self.shared.teams() {
                    for v in home.store()?.history(id)? {
                        let copies = t.shared.store()?.with_key(&format!("{COPY}{}", v.id))?;
                        copies.iter().for_each(|c| add(t.shared.clone(), c.id));
                    }
                }
            }
            add(home, id);
        }
        // The own store first. If another one cannot be written, forgetting it again still finds the copies.
        homes.sort_by_key(|h| h.0.first());
        let mut done = Forgotten { ids: Vec::new(), complete: true };
        for (home, ids) in homes {
            let one = home.store()?.forget(&ids)?;
            done.ids.extend(one.ids);
            done.complete &= one.complete;
            home.wake();
        }
        self.shared.follow_teams()?;
        Ok(done)
    }

    /// What others in the teams said that sounds like a rule, or what they want to be one, unless the user has decided
    /// about it. The newest first.
    pub(crate) fn suggested_by_teams(&self, look: &Shelves) -> Result<Vec<Entry>> {
        let mut all = Vec::new();
        for t in self.shared.teams() {
            let (Some(team), store) = (&t.shared.team, t.shared.store()?) else { continue };
            for Rule { entry, .. } in store.rules(&Shelves::default(), i64::MIN..i64::MAX, usize::MAX)? {
                let e = t.shared.dressed(entry);
                let is_short = e.text.as_ref().is_some_and(|t| t.len() <= LONGEST_SUGGESTION);
                let fits = look.spaces.is_empty()
                    || look.spaces.iter().any(|s| *s == e.space || is_same_project(s, &e.space));
                let own = self.shared.store()?;
                if is_short
                    && fits
                    // The user's own words are a rule already, where they said them.
                    && e.by.as_ref() != Some(&team.me)
                    && own.with_key(&accepted(e.id))?.is_empty()
                    && !own.is_turned_down(e.id)?
                {
                    all.push(e);
                }
            }
        }
        all.sort_by_key(|e| std::cmp::Reverse(e.at));
        Ok(all)
    }

    /// The user says of something in a team whether it is a rule for them. If it is, they get a copy of it.
    pub(crate) fn set_team_rule(&self, home: &Shared, id: Id, rule: bool) -> Result<Id> {
        let e = home.store()?.entry(id)?.filter(|e| e.current).ok_or(Error::NotFound(id))?;
        let (own, key) = (self.shared.store()?, accepted(id));
        let before = own.with_key(&key)?;
        if let Some(old) = before.iter().find(|b| b.current) {
            return own.set_rule(old.id, rule);
        }
        if !rule {
            own.turn_down(id)?;
            return Ok(id);
        }
        // The same project may have another name here.
        let known = own.all_spaces()?;
        let space = known.into_iter().find(|k| !e.space.is_empty() && is_same_project(k, &e.space));
        let new = New {
            text: e.text.ok_or(Error::NotFound(id))?,
            space: space.unwrap_or(e.space),
            key: Some(if before.is_empty() { key } else { format!("{key}:{}", before.len()) }),
            rule: true,
            ..New::default()
        };
        self.remember(new)
    }
}

const NOT_A_TEAM: Error = Error::Invalid("this is not the store of a team");
