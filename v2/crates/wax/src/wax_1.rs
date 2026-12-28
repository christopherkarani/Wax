//! Bringing in what Wax 1 remembered.

use crate::{Entry, Error, Id, New, Result, Wax, Who, secrets::without_secrets};
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};
use wax_store::{LONGEST, LONGEST_SUGGESTION};
use wax_v1::{Found, From1, Memory, Why};

/// How much is saved at once.
const BATCH: usize = 512;

/// What was brought in from stores of Wax 1.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Moved {
    /// How many of the stores could be read.
    pub stores: usize,
    /// Those that could not, and why.
    pub failed: Vec<(PathBuf, String)>,
    /// What the others remembered.
    pub memories: usize,
    /// How many of them were not in the store yet.
    pub new: usize,
    /// How many were brought in earlier and are now forgotten here too, because they were forgotten
    /// or corrected there since.
    pub withdrawn: usize,
    /// How many were left out because they were deleted or forgotten there,
    pub forgotten: usize,
    /// or corrected since, or not true any more, or only meant to be kept until some day,
    pub over: usize,
    /// or because they are damaged or not a text,
    pub unreadable: usize,
    /// or longer than a memory can be,
    pub too_long: usize,
    /// or nothing but a password or something private, which was saved by itself.
    pub private: usize,
}

/// The store where Wax 1 keeps what it remembers, if there is one, unless it was told otherwise.
///
/// What an agent saved during a session is in a store of its own at first, and what is worth keeping
/// is copied to this one when the session ends. The rest is not shown any more, so it is not brought
/// in from there either.
pub fn wax_1_stores() -> Vec<PathBuf> {
    let main = std::env::home_dir().map(|h| h.join(".wax/memory.wax"));
    main.filter(|m| m.is_file()).into_iter().collect()
}

impl Wax {
    /// Saves what stores of Wax 1 remember, such as [`wax_1_stores`], and leaves out what was
    /// forgotten or replaced there. Their projects become spaces and their sessions threads. If
    /// several people share a store, each gets spaces of their own, as in `user:alice` and
    /// `user:alice/garden`.
    ///
    /// Those stores are not changed, and they can be in use. Doing it again adds only what is new,
    /// and forgets what was brought in earlier but was forgotten or replaced there since. What was
    /// forgotten here does not come back.
    pub fn import_wax_1(&self, stores: &[PathBuf]) -> Result<Moved> {
        let mut done = Moved::default();
        let mut gone = HashSet::new();
        for store in stores {
            match self.import_one(store, &mut done, &mut gone) {
                Ok(()) => done.stores += 1,
                Err(Stopped::Old(why)) => done.failed.push((store.clone(), why.to_string())),
                Err(Stopped::New(e)) => return Err(e),
            }
        }
        Ok(done)
    }

    fn import_one(
        &self,
        store: &Path,
        done: &mut Moved,
        gone: &mut HashSet<String>,
    ) -> std::result::Result<(), Stopped> {
        let now = UNIX_EPOCH.elapsed().map_or(0, |t| t.as_millis() as i64);
        let mut mover = Mover {
            wax: self,
            now,
            done,
            gone,
            gone_here: Vec::new(),
            new: Vec::new(),
            old: Vec::new(),
            spaces: HashMap::new(),
        };
        let all = wax_v1::read(store, now, |found| match found {
            Found::Memory(m) => mover.bring(m),
            Found::Gone(key, why) => mover.withdraw(key, why),
        });
        // Whatever could be read is worth keeping.
        mover.save()?;
        let more = mover.gone_here;
        gone.extend(more);
        all
    }
}

struct Mover<'a> {
    wax: &'a Wax,
    now: i64,
    done: &'a mut Moved,
    /// What the stores before this one do not remember any more. This may be an older copy.
    gone: &'a HashSet<String>,
    gone_here: Vec<String>,
    /// To be saved, and then to be forgotten.
    new: Vec<New>,
    old: Vec<Id>,
    /// The spaces for the folders that came up.
    spaces: HashMap<String, String>,
}
impl Mover<'_> {
    fn bring(&mut self, mut m: Memory) -> std::result::Result<(), Stopped> {
        if self.gone.contains(&m.key) {
            return Ok(());
        }
        // What was saved by itself may have a password in it. The first versions did not look.
        if m.notes.contains_key("wax.capture") {
            m.text = without_secrets(m.text);
            if m.text.trim().is_empty() {
                self.done.private += 1;
                return Ok(());
            }
        }
        if m.text.len() > LONGEST {
            self.done.too_long += 1;
            return Ok(());
        }
        self.done.memories += 1;
        let begins = format!("wax-1:{}", m.key);
        let key = m.cut.as_ref().map_or_else(|| begins.clone(), |c| format!("{begins}:{c}"));
        let before = self.wax.shared.store()?.with_key(&begins)?;
        let is_this = |e: &&Entry| e.key.as_ref() == Some(&key);
        let is_cut = m.cut.is_some();
        if !before.iter().any(|e| is_this(&e)) {
            // If it is there without its text, it is forgotten here. If it is there and nothing is
            // cut out of this one, then this is from an older copy of the store.
            if !before.is_empty() && !(is_cut && before.iter().any(|e| e.text.is_some())) {
                return Ok(());
            }
            let new = self.converted(m, key.clone())?;
            self.new.push(new);
        } else if is_wish(&m) {
            // It may be from before there were suggestions. Saving it again only adds that.
            let new = self.converted(m, key.clone())?;
            self.new.push(new);
        }
        if is_cut {
            // It was brought in when it still had the words that are cut out now.
            let with_them = before.iter().filter(|e| !is_this(e) && e.text.is_some());
            self.old.extend(with_them.map(|e| e.id));
        }
        if self.new.len() >= BATCH { self.save() } else { Ok(()) }
    }

    fn withdraw(&mut self, key: Option<String>, why: Why) -> std::result::Result<(), Stopped> {
        *match why {
            Why::Forgotten => &mut self.done.forgotten,
            Why::Over => &mut self.done.over,
            Why::Unreadable => &mut self.done.unreadable,
        } += 1;
        let Some(key) = key.filter(|_| why != Why::Unreadable) else { return Ok(()) };
        for e in self.wax.shared.store()?.with_key(&format!("wax-1:{key}"))? {
            // If it was corrected here, what it says now may still be right.
            if e.text.is_some() && (e.current || why == Why::Forgotten) {
                self.old.push(e.id);
                self.done.withdrawn += 1;
            }
        }
        self.gone_here.push(key);
        if self.old.len() >= BATCH { self.save() } else { Ok(()) }
    }

    fn save(&mut self) -> std::result::Result<(), Stopped> {
        // In this order, so that nothing is lost if this is the last thing that happens.
        if !self.new.is_empty() {
            self.done.new += self.wax.remember_all(&self.new)?.new;
            self.new.clear();
        }
        if !self.old.is_empty() {
            self.wax.forget(&self.old)?;
            self.old.clear();
        }
        Ok(())
    }

    fn converted(&mut self, m: Memory, key: String) -> std::result::Result<New, Stopped> {
        let rule = is_wish(&m);
        // It is a name, or the folder of the project.
        let is_folder = |p: &String| {
            p.starts_with(['/', '\\']) || p.get(1..3).is_some_and(|c| [":\\", ":/"].contains(&c))
        };
        let folder = m.project.clone().filter(is_folder);
        let project = match (&folder, m.project) {
            (Some(folder), _) => Some(self.space(folder)?),
            (None, project) => project,
        };
        Ok(New {
            text: m.text,
            who: match m.from {
                From1::User => Who::User,
                From1::Agent => Who::Agent,
                From1::File => Who::Document,
            },
            space: space(m.user, project),
            thread: m.session.unwrap_or_default(),
            at: Some(m.at.clamp(0, self.now)),
            key: Some(key),
            meta: match folder {
                // Whatever is saved there from now on belongs with it.
                Some(folder) => Some(serde_json::json!({ "wax_1": m.notes, "folder": folder }).to_string()),
                None if m.notes.is_empty() => None,
                None => Some(serde_json::json!({ "wax_1": m.notes }).to_string()),
            },
            until: m.until,
            rule,
        })
    }

    /// The space for a folder, which may be gone, or on another computer. Then nothing tells whether
    /// it is the same as another one with its name, so this has the name of its parent too.
    fn space(&mut self, folder: &str) -> std::result::Result<String, Stopped> {
        if let Some(space) = self.spaces.get(folder) {
            return Ok(space.clone());
        }
        // It looks at what is saved.
        self.save()?;
        let mut space = self.wax.space_of(folder)?;
        if self.spaces.values().any(|s| *s == space) && !Path::new(folder).exists() {
            let mut parts = folder.rsplit(['/', '\\']).filter(|p| !p.is_empty());
            if let (Some(name), Some(parent)) = (parts.next(), parts.next()) {
                space = format!("{parent}/{name}");
            }
        }
        self.spaces.insert(folder.into(), space.clone());
        Ok(space)
    }
}

/// People and projects may have the same names, so those of people begin with something that no
/// project gets here.
fn space(user: Option<String>, project: Option<String>) -> String {
    let project = project.map(|p| if p.starts_with("user:") { p.replacen(':', "%3A", 1) } else { p });
    let Some(user) = user else { return project.unwrap_or_default() };
    let user = user.replace('%', "%25").replace('/', "%2F");
    project.map_or_else(|| format!("user:{user}"), |p| format!("user:{user}/{p}"))
}

/// Why it ended early: one of the two stores.
enum Stopped {
    Old(wax_v1::Error),
    New(Error),
}
impl From<Error> for Stopped {
    fn from(e: Error) -> Self {
        Self::New(e)
    }
}
impl From<wax_v1::Error> for Stopped {
    fn from(e: wax_v1::Error) -> Self {
        Self::Old(e)
    }
}

/// Whether an agent noted there how the user wants things done, which is then suggested as a rule.
fn is_wish(m: &Memory) -> bool {
    let kind = m.notes.get("wax.memory_type").map(String::as_str);
    m.from == From1::Agent
        && matches!(kind, Some("user_preference" | "constraint"))
        && m.text.len() <= LONGEST_SUGGESTION
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_agents_noted_about_the_user_is_a_suggestion() {
        let dir = tempfile::tempdir().unwrap();
        let wax = Wax::open(dir.path(), crate::Reader::bundled()).unwrap();
        let (mut done, gone) = (Moved::default(), HashSet::new());
        let mut mover = Mover {
            wax: &wax,
            now: 1,
            done: &mut done,
            gone: &gone,
            gone_here: Vec::new(),
            new: Vec::new(),
            old: Vec::new(),
            spaces: HashMap::new(),
        };
        let memories = |notes: bool| {
            ["user_preference", "decision", "constraint"].into_iter().enumerate().map(move |(i, kind)| {
                Memory {
                    key: kind.into(),
                    cut: None,
                    text: format!("Always do {kind}."),
                    from: From1::Agent,
                    at: i as i64,
                    until: None,
                    user: None,
                    project: Some("boat".into()),
                    session: None,
                    notes: notes
                        .then(|| ("wax.memory_type".to_owned(), kind.to_owned()))
                        .into_iter()
                        .collect(),
                }
            })
        };
        // The first time as an earlier version did, which left it at that.
        for memory in memories(false).chain(memories(true)) {
            assert!(mover.bring(memory).is_ok());
            assert!(mover.save().is_ok());
        }
        assert_eq!((done.memories, done.new), (6, 3));
        let look = crate::Shelves::default();
        assert!(wax.rules(&look).unwrap().is_empty());
        let all: Vec<_> = wax.suggestions(&look).unwrap().into_iter().map(|e| e.text.unwrap()).collect();
        assert_eq!(all, ["Always do constraint.", "Always do user_preference."]);
    }

    #[test]
    fn spaces() {
        let space = |user: Option<&str>, project: Option<&str>| {
            super::space(user.map(str::to_owned), project.map(str::to_owned))
        };
        assert_eq!(space(None, None), "");
        assert_eq!(space(None, Some("boat")), "boat");
        assert_eq!(space(Some("boat"), None), "user:boat");
        assert_eq!(space(Some("a"), Some("b/c")), "user:a/b/c");
        assert_eq!(space(Some("a/b"), Some("c")), "user:a%2Fb/c");
        assert_eq!(space(None, Some("user:a")), "user%3Aa");
    }
}
