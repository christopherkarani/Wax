//! Where the server keeps files: one SQLite database, in which every change is made in full or not at all.

use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior::Immediate, params};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, path::Path, sync::Mutex, time::Duration};

/// How many of the first bytes of a file tell it from all others with its name.
const MARK: usize = 32;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS place (
  place   TEXT PRIMARY KEY,
  token   BLOB NOT NULL,            -- only a hash of it
  version INTEGER NOT NULL,         -- goes up with every change
  bytes   INTEGER NOT NULL,         -- how much its files take together
  used    INTEGER NOT NULL          -- on which day somebody last asked for it, in days since 1970
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS file (
  row   INTEGER PRIMARY KEY,
  place TEXT NOT NULL REFERENCES place ON DELETE CASCADE,
  name  TEXT NOT NULL,
  mark  TEXT NOT NULL,
  what  BLOB NOT NULL,
  UNIQUE (place, name)
);
";

/// Why something was not done.
#[derive(Debug, PartialEq)]
pub enum No {
    /// Nobody has put anything there.
    Unknown,
    /// Somebody else's files are there.
    Forbidden,
    /// There is no such file any more.
    Gone,
    /// It is not the file that whoever asks believes to be there.
    Other,
    /// There may not be more.
    Full,
    Broken(rusqlite::Error),
}
impl From<rusqlite::Error> for No {
    fn from(e: rusqlite::Error) -> Self {
        Self::Broken(e)
    }
}
type Answer<T> = Result<T, No>;

pub struct Listing {
    pub version: i64,
    pub files: BTreeMap<String, String>,
}

pub struct Shelf {
    db: Mutex<Connection>,
    /// How many bytes one store, and all of them together, may have here.
    most_each: u64,
    most: u64,
}

impl Shelf {
    pub fn open(file: &Path, most_each: u64, most: u64) -> rusqlite::Result<Self> {
        let db = Connection::open(file)?;
        db.busy_timeout(Duration::from_secs(10))?;
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.pragma_update(None, "synchronous", "FULL")?;
        db.pragma_update(None, "foreign_keys", true)?;
        // What is deleted is not to be found in the file any more.
        db.pragma_update(None, "secure_delete", true)?;
        db.execute_batch(SCHEMA)?;
        Ok(Self { db: Mutex::new(db), most_each, most })
    }

    fn change<T>(&self, f: impl FnOnce(&Transaction) -> Answer<T>) -> Answer<T> {
        let mut db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        let t = db.transaction_with_behavior(Immediate)?;
        let done = f(&t)?;
        t.commit()?;
        Ok(done)
    }

    /// The version that a place has. Only for whoever has the right token.
    fn enter(t: &Transaction, place: &str, token: &str) -> Answer<i64> {
        let mut q = t.prepare_cached("SELECT token, version, used FROM place WHERE place = ?")?;
        let row = |r: &rusqlite::Row| Ok((r.get::<_, Vec<u8>>(0)?, r.get(1)?, r.get::<_, i64>(2)?));
        let (hash, version, used) = q.query_row([place], row).optional()?.ok_or(No::Unknown)?;
        if hash != hashed(token) {
            return Err(No::Forbidden);
        }
        if used != today() {
            t.prepare_cached("UPDATE place SET used = ? WHERE place = ?")?
                .execute(params![today(), place])?;
        }
        Ok(version)
    }

    fn changed(t: &Transaction, place: &str, more: i64) -> Answer<()> {
        t.prepare_cached("UPDATE place SET version = version + 1, bytes = bytes + ? WHERE place = ?")?
            .execute(params![more, place])?;
        Ok(())
    }

    /// Whether somebody with this token already has a place here. No if there is nothing yet.
    pub fn is_theirs(&self, place: &str, token: &str) -> Answer<bool> {
        match self.change(|t| Self::enter(t, place, token)) {
            Err(No::Unknown) => Ok(false),
            version => version.map(|_| true),
        }
    }

    /// `None` if nothing has changed since `version`.
    pub fn list(&self, place: &str, token: &str, version: Option<i64>) -> Answer<Option<Listing>> {
        self.change(|t| {
            let now = Self::enter(t, place, token)?;
            if version == Some(now) {
                return Ok(None);
            }
            let mut q = t.prepare_cached("SELECT name, mark FROM file WHERE place = ?")?;
            let files = q.query_map([place], |r| Ok((r.get(0)?, r.get(1)?)))?;
            Ok(Some(Listing { version: now, files: files.collect::<rusqlite::Result<_>>()? }))
        })
    }

    pub fn get(&self, place: &str, token: &str, name: &str) -> Answer<Vec<u8>> {
        self.change(|t| {
            Self::enter(t, place, token)?;
            let mut q = t.prepare_cached("SELECT what FROM file WHERE place = ? AND name = ?")?;
            q.query_row([place, name], |r| r.get(0)).optional()?.ok_or(No::Gone)
        })
    }

    /// Keeps a file, in the place of the one with the mark `was`, if there is to be one. The first one makes a
    /// place for whoever has this token.
    pub fn put(&self, place: &str, token: &str, name: &str, was: Option<&str>, what: &[u8]) -> Answer<()> {
        self.change(|t| {
            if let Err(No::Unknown) = Self::enter(t, place, token) {
                let mut q = t.prepare_cached("INSERT INTO place VALUES (?, ?, 0, 0, ?)")?;
                q.execute(params![place, hashed(token), today()])?;
            }
            Self::enter(t, place, token)?;
            let (mark, there) = (mark(what), Self::there(t, place, name)?);
            if there.as_ref().is_some_and(|(m, _)| *m == mark) {
                // The answer did not arrive the last time.
                return Ok(());
            }
            if there.as_ref().map(|(m, _)| m.as_str()) != was {
                return Err(No::Other);
            }
            let more = what.len() as i64 - there.map_or(0, |(_, size)| size);
            let mut q =
                t.prepare_cached("SELECT sum(bytes), sum(bytes) FILTER (WHERE place = ?) FROM place")?;
            let (all, each): (i64, i64) = q.query_row([place], |r| Ok((r.get(0)?, r.get(1)?)))?;
            if more > 0 && (each + more > self.most_each as i64 || all + more > self.most as i64) {
                return Err(No::Full);
            }
            t.prepare_cached("INSERT OR REPLACE INTO file (place, name, mark, what) VALUES (?, ?, ?, ?)")?
                .execute(params![place, name, mark, what])?;
            Self::changed(t, place, more)
        })
    }

    pub fn delete(&self, place: &str, token: &str, name: &str, was: Option<&str>) -> Answer<()> {
        self.change(|t| {
            Self::enter(t, place, token)?;
            let (there, size) = Self::there(t, place, name)?.ok_or(No::Gone)?;
            if was.is_some_and(|w| w != there) {
                return Err(No::Other);
            }
            t.prepare_cached("DELETE FROM file WHERE place = ? AND name = ?")?.execute([place, name])?;
            Self::changed(t, place, -size)
        })?;
        self.wipe()
    }

    /// Deletes all that is at a place.
    pub fn clear(&self, place: &str, token: &str) -> Answer<()> {
        self.change(|t| {
            Self::enter(t, place, token)?;
            t.prepare_cached("DELETE FROM place WHERE place = ?")?.execute([place])?;
            Ok(())
        })?;
        self.wipe()
    }

    /// The mark and the size of a file.
    fn there(t: &Transaction, place: &str, name: &str) -> Answer<Option<(String, i64)>> {
        let mut q = t.prepare_cached("SELECT mark, length(what) FROM file WHERE place = ? AND name = ?")?;
        Ok(q.query_row([place, name], |r| Ok((r.get(0)?, r.get(1)?))).optional()?)
    }

    /// So that what was deleted is not in the file beside the database either.
    fn wipe(&self) -> Answer<()> {
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        Ok(db.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?)
    }
}

fn hashed(token: &str) -> Vec<u8> {
    Sha256::digest(token).to_vec()
}

pub fn mark(file: &[u8]) -> String {
    file[..MARK.min(file.len())].iter().map(|b| format!("{b:02x}")).collect()
}

fn today() -> i64 {
    let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH);
    since.map_or(0, |d| (d.as_secs() / 86_400) as i64)
}
