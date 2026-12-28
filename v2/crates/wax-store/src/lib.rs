//! Where Wax keeps things.
//!
//! A store is a folder. `log.db` is the log: everything that was saved, in order, in SQLite. It is
//! the only thing that matters, and the only thing to back up. `index` holds [segments], which make
//! the log quick to search. They are made from the log, so a lost or damaged one is made again.
//!
//! The log is only added to, with one exception: forgetting something erases its text for good and
//! keeps the bare fact that something was there.
//!
//! [segments]: wax_core::segment

mod log;
mod segments;
#[cfg(test)]
mod tests;
mod view;

pub use log::{Entry, Forgotten, Id, LONGEST, Moment, New, Page, Saved, Shelves, Stats, Who};
pub use segments::{Read, Ready, Todo};
pub use view::View;

use rusqlite::{Connection, ErrorCode::NotADatabase};
use std::{
    fmt,
    fs::File,
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard, TryLockError},
    time::{Duration, Instant},
};

#[derive(Debug)]
pub enum Error {
    Sqlite(rusqlite::Error),
    Io(std::io::Error),
    /// There is something at the path that is not a Wax store.
    NotAStore(PathBuf),
    /// A later version of Wax made the store.
    Newer,
    /// The store is not the one that was opened any more: it was deleted or replaced, or another
    /// version of Wax has made its index again.
    Changed,
    /// No such memory, or it has already been replaced or forgotten.
    NotFound(Id),
    /// The model file cannot be used, and why.
    Model(String),
    /// What was asked for makes no sense, and why.
    Invalid(&'static str),
}
impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Sqlite(e) => write!(f, "the store could not be read or written: {e}"),
            Self::Io(e) => write!(f, "the store could not be read or written: {e}"),
            Self::NotAStore(p) => write!(f, "{} is not a Wax store", p.display()),
            Self::Newer => write!(f, "a newer version of Wax made this store; update Wax to open it"),
            Self::Changed => write!(f, "this store was replaced since it was opened; open it again"),
            Self::NotFound(id) => {
                write!(f, "there is no memory {id}, or it was already replaced or forgotten")
            }
            Self::Model(why) => write!(f, "{why}"),
            Self::Invalid(why) => write!(f, "{why}"),
        }
    }
}
impl std::error::Error for Error {}
impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        Self::Sqlite(e)
    }
}
impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}
pub type Result<T> = std::result::Result<T, Error>;

/// How the codes are made. Codes made another way are of no use and are made again.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Codes {
    /// Goes up whenever codes are made differently, so that an older Wax leaves newer codes alone.
    pub version: u32,
    pub model: u64,
    /// The number of word pieces the model knows.
    pub vocabulary: usize,
}

/// An open store. Any number of threads and processes may use one store at the same time.
pub struct Store {
    folder: PathBuf,
    codes: Codes,
    /// Tells the file that is open from another one in the same place.
    this: String,
    /// Which origin the entries saved here have.
    origin: i64,
    writer: Mutex<Connection>,
    reader: Mutex<view::Reader>,
    keeper: Mutex<segments::Keeper>,
    /// Locked by the one program that reads new texts in the background.
    reading: File,
}

impl Store {
    /// Opens the store in `folder`, or makes one if there is none. The folder must be a store, be
    /// empty or not exist.
    pub fn open(folder: &Path, codes: Codes) -> Result<Self> {
        let not_a_store = || Error::NotAStore(folder.into());
        let file = folder.join("log.db");
        if !file.exists() {
            if folder.exists() && !folder.is_dir() {
                return Err(not_a_store());
            }
            std::fs::create_dir_all(folder)?;
            for f in std::fs::read_dir(folder)? {
                let name = f?.file_name();
                // Another process may have begun to make the store just now.
                if !name.as_encoded_bytes().starts_with(b".") && !file.exists() {
                    return Err(not_a_store());
                }
            }
        }
        let prepared = connect(&file).and_then(|mut c| {
            let (origin, this) = log::prepare(&mut c, folder)?;
            Ok((c, origin, this))
        });
        let (writer, origin, this) = prepared.map_err(|e| match e {
            Error::Sqlite(e) if e.sqlite_error_code() == Some(NotADatabase) => not_a_store(),
            e => e,
        })?;
        std::fs::create_dir_all(folder.join("index"))?;
        let store = Self {
            folder: folder.into(),
            codes,
            this,
            origin,
            writer: Mutex::new(writer),
            reader: Mutex::new(view::Reader::new(connect(&file)?)),
            keeper: Mutex::new(segments::Keeper::new(connect(&file)?, folder)?),
            reading: segments::lock(&folder.join("lock-reading"))?,
        };
        store.adopt()?;
        Ok(store)
    }

    pub fn folder(&self) -> &Path {
        &self.folder
    }

    /// A thread that panicked while holding a connection has already rolled back what it was doing.
    fn writer(&self) -> MutexGuard<'_, Connection> {
        self.writer.lock().unwrap_or_else(|e| e.into_inner())
    }
    /// The same, but gives up at some time.
    fn writer_until(&self, end: Instant) -> Option<MutexGuard<'_, Connection>> {
        loop {
            match self.writer.try_lock() {
                Ok(c) => return Some(c),
                Err(TryLockError::Poisoned(e)) => return Some(e.into_inner()),
                Err(TryLockError::WouldBlock) if Instant::now() >= end => return None,
                Err(TryLockError::WouldBlock) => std::thread::sleep(Duration::from_millis(1)),
            }
        }
    }
    fn keeper(&self) -> MutexGuard<'_, segments::Keeper> {
        self.keeper.lock().unwrap_or_else(|e| e.into_inner())
    }
    fn reader(&self) -> MutexGuard<'_, view::Reader> {
        self.reader.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// How long to wait for another process that is writing.
const PATIENCE: Duration = Duration::from_secs(10);

fn connect(file: &Path) -> Result<Connection> {
    let c = Connection::open(file)?;
    // Another process may be writing. Writes are short, so waiting is nearly always enough.
    c.busy_timeout(PATIENCE)?;
    // A save is on disk before it is confirmed. On Apple's systems that takes one more setting,
    // because there an ordinary sync leaves it in the drive's own memory.
    c.pragma_update(None, "synchronous", "FULL")?;
    c.pragma_update(None, "fullfsync", true)?;
    // Text that is forgotten is overwritten, not just marked as free.
    c.pragma_update(None, "secure_delete", true)?;
    c.pragma_update(None, "foreign_keys", true)?;
    c.set_prepared_statement_cache_capacity(64);
    Ok(c)
}
