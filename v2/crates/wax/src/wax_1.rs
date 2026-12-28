//! Bringing in what Wax 1 remembered.

use crate::{Error, New, Result, Wax, Who, secrets::without_secrets};
use std::{
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};
use wax_store::LONGEST;
use wax_v1::{From1, Memory};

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
    /// How many were left out because they were deleted or forgotten there,
    pub forgotten: usize,
    /// or corrected since, or not true any more, or only meant to be kept until some day,
    pub over: usize,
    /// or because they are damaged or not a text,
    pub unreadable: usize,
    /// or longer than a memory can be.
    pub too_long: usize,
}

/// The stores where Wax 1 keeps what it remembers, unless it was told otherwise: the one for good,
/// and one for each session of an agent.
pub fn wax_1_stores() -> Vec<PathBuf> {
    let Some(home) = std::env::home_dir() else { return Vec::new() };
    let sessions = std::fs::read_dir(home.join(".local/share/waxmcp/sessions"));
    let mut sessions: Vec<PathBuf> = sessions.into_iter().flatten().flatten().map(|f| f.path()).collect();
    sessions.retain(|s| s.extension().is_some_and(|e| e == "wax") && s.is_file());
    sessions.sort();
    let main = home.join(".wax/memory.wax");
    main.is_file().then_some(main).into_iter().chain(sessions).collect()
}

impl Wax {
    /// Saves what stores of Wax 1 remember, such as [`wax_1_stores`], and leaves out what was
    /// forgotten or replaced there. Their projects become spaces and their sessions threads. If
    /// several people share a store, each gets spaces of their own, as in `alice` and
    /// `alice/garden`.
    ///
    /// Those stores are not changed, and they can be in use. Doing it again adds only what is new,
    /// and a memory that is in several stores is saved once.
    pub fn import_wax_1(&self, stores: &[PathBuf]) -> Result<Moved> {
        let mut done = Moved::default();
        for store in stores {
            match self.import_one(store, &mut done) {
                Ok(()) => done.stores += 1,
                Err(Stopped::Old(why)) => done.failed.push((store.clone(), why.to_string())),
                Err(Stopped::New(e)) => return Err(e),
            }
        }
        Ok(done)
    }

    fn import_one(&self, store: &Path, done: &mut Moved) -> std::result::Result<(), Stopped> {
        let mut batch = Vec::new();
        let now = UNIX_EPOCH.elapsed().map_or(0, |t| t.as_millis() as i64);
        let left = wax_v1::read(store, now, |memory| {
            let new = new(memory, now);
            if new.text.len() > LONGEST {
                done.too_long += 1;
                return Ok(());
            }
            done.memories += 1;
            batch.push(new);
            if batch.len() == 512 {
                done.new += self.remember_all(&batch)?.new;
                batch.clear();
            }
            Ok::<_, Stopped>(())
        });
        // Whatever could be read is worth keeping.
        done.new += self.remember_all(&batch)?.new;
        let left = left?;
        done.forgotten += left.forgotten;
        done.over += left.over;
        done.unreadable += left.unreadable;
        Ok(())
    }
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

fn new(m: Memory, now: i64) -> New {
    let key = Some(format!("wax-1:{}", m.key()));
    // What was saved by itself may have a password in it. The first versions did not look.
    let itself = m.notes.contains_key("wax.capture");
    New {
        text: if itself { without_secrets(m.text) } else { m.text },
        who: match m.from {
            From1::User => Who::User,
            From1::Agent => Who::Agent,
            From1::File => Who::Document,
        },
        space: match (m.user, m.project) {
            (Some(user), Some(project)) => format!("{user}/{project}"),
            (user, project) => user.or(project).unwrap_or_default(),
        },
        thread: m.session.unwrap_or_default(),
        at: Some(m.at.clamp(0, now)),
        key,
        meta: (!m.notes.is_empty()).then(|| serde_json::json!({ "wax_1": m.notes }).to_string()),
    }
}
