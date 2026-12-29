//! Where the server keeps files: one SQLite database, in which every change is made in full or not at all.

use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior::Immediate, params};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap},
    fs::File,
    io::{self, Read, Seek},
    path::Path,
    sync::{Mutex, MutexGuard},
    time::{Duration, Instant},
};

/// How large the parts of a file are. This much of it is in memory while it is on its way.
pub const PART: usize = 64 << 10;
/// How many of the first bytes of a file tell it from all others with its name.
const MARK: usize = 32;
/// Devices make few files of many, so nobody who means well has more than this, or than one for so many bytes that a
/// store may take.
const MOST_FILES: u64 = 2_000;
const EACH_FILE: u64 = 256 << 10;
/// For how long nothing new may come to a place where everything was deleted. Longer than any request takes, because
/// one from before may still be on its way.
const ENDED: Duration = Duration::from_secs(900);
/// Of those that are remembered.
const MOST_ENDED: usize = 10_000;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS place (
  place   TEXT PRIMARY KEY,
  token   BLOB NOT NULL,            -- only a hash of it
  bytes   INTEGER NOT NULL,         -- how much its files take together
  used    INTEGER NOT NULL          -- on which day somebody last asked for it, in days since 1970
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS file (
  row   INTEGER PRIMARY KEY AUTOINCREMENT,
  place TEXT NOT NULL REFERENCES place ON DELETE CASCADE,
  name  TEXT NOT NULL,
  mark  TEXT NOT NULL,
  size  INTEGER NOT NULL,
  UNIQUE (place, name)
);
-- A file in parts, so that one that goes to somebody slowly does not have to be in memory.
CREATE TABLE IF NOT EXISTS part (
  file  INTEGER NOT NULL REFERENCES file ON DELETE CASCADE,
  n     INTEGER NOT NULL,
  what  BLOB NOT NULL,
  PRIMARY KEY (file, n)
) WITHOUT ROWID;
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
    /// Everything was deleted there a moment ago.
    Ended,
    Broken(String),
}
impl From<rusqlite::Error> for No {
    fn from(e: rusqlite::Error) -> Self {
        Self::Broken(e.to_string())
    }
}
impl From<io::Error> for No {
    fn from(e: io::Error) -> Self {
        Self::Broken(e.to_string())
    }
}
type Answer<T> = Result<T, No>;

/// The files of a place, and their marks.
pub type Listing = BTreeMap<String, String>;

/// What tells one listing from every other.
pub fn tag(files: &Listing) -> String {
    let mut all = Sha256::new();
    files.iter().for_each(|(name, mark)| all.update(format!("{name} {mark}\n")));
    hex(&all.finalize()[..16])
}

/// How large a file may be that comes now, and one that takes the place of others, which are deleted after it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Room {
    pub any: u64,
    pub replacing: u64,
}

/// A file that somebody wants to put here.
#[derive(Clone)]
pub struct New {
    pub name: String,
    /// The mark of the one that it takes the place of, if there is to be one.
    pub was: Option<String>,
    pub size: u64,
    /// Whether others are deleted after it.
    pub replaces: bool,
}

pub struct Shelf {
    db: Mutex<Connection>,
    /// For those who only read. They do not wait while a large file is put here.
    reader: Mutex<Connection>,
    /// How many bytes one store, and all of them together, may have here.
    most_each: u64,
    most: u64,
    ended: Mutex<HashMap<String, Instant>>,
}

impl Shelf {
    pub fn open(file: &Path, most_each: u64, most: u64) -> rusqlite::Result<Self> {
        let open = || {
            let db = Connection::open(file)?;
            db.busy_timeout(Duration::from_secs(10))?;
            Ok::<_, rusqlite::Error>(db)
        };
        let db = open()?;
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.pragma_update(None, "synchronous", "FULL")?;
        db.pragma_update(None, "foreign_keys", true)?;
        // What is deleted is not to be found in the file any more.
        db.pragma_update(None, "secure_delete", true)?;
        db.execute_batch(SCHEMA)?;
        let reader = open()?;
        reader.pragma_update(None, "query_only", true)?;
        Ok(Self { db: Mutex::new(db), reader: Mutex::new(reader), most_each, most, ended: Mutex::default() })
    }

    fn change<T>(&self, f: impl FnOnce(&Transaction) -> Answer<T>) -> Answer<T> {
        let mut db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        let t = db.transaction_with_behavior(Immediate)?;
        let done = f(&t)?;
        t.commit()?;
        Ok(done)
    }
    fn read<T>(&self, f: impl FnOnce(&Transaction) -> Answer<T>) -> Answer<T> {
        let mut db = self.reader.lock().unwrap_or_else(|e| e.into_inner());
        f(&db.transaction()?)
    }

    /// Only whoever has the right token gets to a place. Returns on which day somebody last did.
    fn enter(t: &Transaction, place: &str, token: &str) -> Answer<i64> {
        let mut q = t.prepare_cached("SELECT token, used FROM place WHERE place = ?")?;
        let row = |r: &rusqlite::Row| Ok((r.get::<_, Vec<u8>>(0)?, r.get::<_, i64>(1)?));
        let (hash, used) = q.query_row([place], row).optional()?.ok_or(No::Unknown)?;
        if hash == hashed(token) { Ok(used) } else { Err(No::Forbidden) }
    }

    fn listing(t: &Transaction, place: &str) -> Answer<Listing> {
        let mut q = t.prepare_cached("SELECT name, mark FROM file WHERE place = ?")?;
        Ok(q.query_map([place], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<rusqlite::Result<_>>()?)
    }

    fn room(&self, t: &Transaction, place: &str) -> Answer<Room> {
        let mut q = t.prepare_cached(
            "SELECT ifnull(sum(bytes), 0), ifnull(sum(bytes) FILTER (WHERE place = ?), 0) FROM place",
        )?;
        let (all, each): (i64, i64) = q.query_row([place], |r| Ok((r.get(0)?, r.get(1)?)))?;
        // A little more for what takes the place of others, or nothing could ever be forgotten on a full server.
        let left = |most: u64, taken: i64| {
            let taken = taken as u64;
            (most.saturating_sub(taken), most.saturating_add(most / 8).saturating_sub(taken))
        };
        let (each, all) = (left(self.most_each, each), left(self.most, all));
        Ok(Room { any: each.0.min(all.0), replacing: each.1.min(all.1) })
    }

    /// What is at a place, if anything, and how much more may come.
    pub fn list(&self, place: &str, token: &str) -> Answer<(Option<Listing>, Room)> {
        let (files, used, room) = self.read(|t| {
            let (files, used) = match Self::enter(t, place, token) {
                Err(No::Unknown) => (None, today()),
                known => (known.as_ref().ok().map(|_| Self::listing(t, place)).transpose()?, known?),
            };
            Ok((files, used, self.room(t, place)?))
        })?;
        if used != today() {
            self.change(|t| {
                t.execute("UPDATE place SET used = ? WHERE place = ?", params![today(), place])?;
                Ok(())
            })?;
        }
        Ok((files, room))
    }

    /// Which file has this name now, and how large it is. Its [parts](Self::part) can be had until it is replaced.
    pub fn find(&self, place: &str, token: &str, name: &str) -> Answer<(i64, u64)> {
        self.read(|t| {
            Self::enter(t, place, token)?;
            let mut q = t.prepare_cached("SELECT row, size FROM file WHERE place = ? AND name = ?")?;
            let found = |r: &rusqlite::Row| Ok((r.get(0)?, r.get::<_, i64>(1)? as u64));
            q.query_row([place, name], found).optional()?.ok_or(No::Gone)
        })
    }
    /// All parts but the last one of a file are [`PART`] bytes long.
    pub fn part(&self, file: i64, n: u64) -> Answer<Vec<u8>> {
        self.read(|t| {
            let mut q = t.prepare_cached("SELECT what FROM part WHERE file = ? AND n = ?")?;
            q.query_row([file, n as i64], |r| r.get(0)).optional()?.ok_or(No::Gone)
        })
    }

    /// Whether there is room for a file. Returns whether somebody with this token already has a place here.
    pub fn may_put(&self, place: &str, token: &str, new: &New) -> Answer<bool> {
        self.change(|t| self.may(t, place, token, new))
    }
    fn may(&self, t: &Transaction, place: &str, token: &str, new: &New) -> Answer<bool> {
        let is_theirs = match Self::enter(t, place, token) {
            Err(No::Unknown) => false,
            known => known.map(|_| true)?,
        };
        if !is_theirs && self.ended().get(place).is_some_and(|at| at.elapsed() < ENDED) {
            return Err(No::Ended);
        }
        let there = Self::there(t, place, &new.name)?.map(|(_, size)| size as u64);
        let mut q = t.prepare_cached("SELECT count(*) FROM file WHERE place = ?")?;
        let count: i64 = q.query_row([place], |r| r.get(0))?;
        let room = self.room(t, place)?;
        let most = MOST_FILES.max(self.most_each / EACH_FILE);
        // As with the room, some more for those that take the place of others.
        let (room, most) = if new.replaces { (room.replacing, most + most / 8) } else { (room.any, most) };
        if new.size.saturating_sub(there.unwrap_or(0)) > room || there.is_none() && count as u64 >= most {
            return Err(No::Full);
        }
        Ok(is_theirs)
    }

    /// Keeps a file. The first one makes a place for whoever has this token.
    pub fn put(&self, place: &str, token: &str, new: &New, from: &mut File) -> Answer<()> {
        let mut begin = [0; MARK];
        from.read_exact(&mut begin)?;
        from.rewind()?;
        let mark = hex(&begin);
        self.change(|t| {
            let there = Self::there(t, place, &new.name)?;
            let is_theirs = self.may(t, place, token, new)?;
            if there.as_ref().is_some_and(|(m, _)| *m == mark) {
                // The answer did not arrive the last time.
                return Ok(());
            }
            if there.as_ref().map(|(m, _)| m) != new.was.as_ref() {
                return Err(No::Other);
            }
            if !is_theirs {
                let mut q = t.prepare_cached("INSERT INTO place VALUES (?, ?, 0, ?)")?;
                q.execute(params![place, hashed(token), today()])?;
            }
            // With a number that no other one ever had, or somebody could get parts of both.
            t.prepare_cached("DELETE FROM file WHERE place = ? AND name = ?")?.execute([place, &new.name])?;
            t.prepare_cached("INSERT INTO file (place, name, mark, size) VALUES (?, ?, ?, ?)")?
                .execute(params![place, new.name, mark, new.size as i64])?;
            let file = t.last_insert_rowid();
            let mut q = t.prepare_cached("INSERT INTO part VALUES (?, ?, ?)")?;
            for n in 0..new.size.div_ceil(PART as u64) {
                let mut what = vec![0; PART.min((new.size - n * PART as u64) as usize)];
                from.read_exact(&mut what)?;
                q.execute(params![file, n as i64, what])?;
            }
            Self::grow(t, place, new.size as i64 - there.map_or(0, |(_, size)| size))
        })
    }

    fn grow(t: &Transaction, place: &str, more: i64) -> Answer<()> {
        t.prepare_cached("UPDATE place SET bytes = bytes + ? WHERE place = ?")?
            .execute(params![more, place])?;
        Ok(())
    }

    pub fn delete(&self, place: &str, token: &str, name: &str, was: Option<&str>) -> Answer<()> {
        self.change(|t| {
            Self::enter(t, place, token)?;
            let (there, size) = Self::there(t, place, name)?.ok_or(No::Gone)?;
            if was.is_some_and(|w| w != there) {
                return Err(No::Other);
            }
            t.prepare_cached("DELETE FROM file WHERE place = ? AND name = ?")?.execute([place, name])?;
            Self::grow(t, place, -size)
        })?;
        self.wipe()
    }

    /// Deletes all that is at a place, if that is still what has the tag `was`. Nothing comes back there for a while,
    /// even if there was nothing and this is somebody who `may_begin`: something may be on its way.
    pub fn clear(&self, place: &str, token: &str, was: Option<&str>, may_begin: bool) -> Answer<()> {
        self.change(|t| {
            match Self::enter(t, place, token) {
                Err(No::Unknown) if may_begin => {}
                known => {
                    known?;
                    if was.is_some() && was != Some(&tag(&Self::listing(t, place)?)) {
                        return Err(No::Other);
                    }
                    t.prepare_cached("DELETE FROM place WHERE place = ?")?.execute([place])?;
                }
            }
            let mut ended = self.ended();
            if ended.len() >= MOST_ENDED {
                ended.retain(|_, at| at.elapsed() < ENDED);
            }
            if ended.len() < MOST_ENDED {
                ended.insert(place.into(), Instant::now());
            }
            Ok(())
        })?;
        self.wipe()
    }
    fn ended(&self) -> MutexGuard<'_, HashMap<String, Instant>> {
        self.ended.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The mark and the size of a file.
    fn there(t: &Transaction, place: &str, name: &str) -> Answer<Option<(String, i64)>> {
        let mut q = t.prepare_cached("SELECT mark, size FROM file WHERE place = ? AND name = ?")?;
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

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn today() -> i64 {
    let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH);
    since.map_or(0, |d| (d.as_secs() / 86_400) as i64)
}
