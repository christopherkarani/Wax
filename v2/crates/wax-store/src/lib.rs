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

pub use log::{Entry, Forgotten, Id, New, Page, Stats, Who};
pub use segments::{Ready, Todo};
pub use view::View;

use rusqlite::{Connection, ErrorCode::NotADatabase};
use std::{
    fmt,
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard},
    time::Duration,
};

#[derive(Debug)]
pub enum Error {
    Sqlite(rusqlite::Error),
    Io(std::io::Error),
    /// There is something at the path that is not a Wax store.
    NotAStore(PathBuf),
    /// A later version of Wax made the store.
    Newer,
    /// Since this store was opened, another version of Wax has made its index again.
    Changed,
    /// No such memory, or it has already been replaced or forgotten.
    NotFound(Id),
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
            Self::Changed => write!(f, "another version of Wax is using this store; open it again"),
            Self::NotFound(id) => {
                write!(f, "there is no memory {id}, or it was already replaced or forgotten")
            }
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
    writer: Mutex<Connection>,
    reader: Mutex<view::Reader>,
    /// For upkeep of the index, which takes longer. One thread does it at a time.
    keeper: Mutex<Connection>,
}

impl Store {
    /// Opens the store in `folder`, or makes one if there is none.
    pub fn open(folder: &Path, codes: Codes) -> Result<Self> {
        if folder.exists() && !folder.is_dir() {
            return Err(Error::NotAStore(folder.into()));
        }
        std::fs::create_dir_all(folder.join("index"))?;
        let file = folder.join("log.db");
        let prepared = connect(&file).and_then(|mut c| log::prepare(&mut c, folder).map(|()| c));
        let writer = prepared.map_err(|e| match e {
            Error::Sqlite(e) if e.sqlite_error_code() == Some(NotADatabase) => {
                Error::NotAStore(folder.into())
            }
            e => e,
        })?;
        let reader = view::Reader::new(connect(&file)?);
        let store = Self {
            folder: folder.into(),
            codes,
            writer: Mutex::new(writer),
            reader: Mutex::new(reader),
            keeper: Mutex::new(connect(&file)?),
        };
        store.adopt()?;
        store.sweep()?;
        Ok(store)
    }

    pub fn folder(&self) -> &Path {
        &self.folder
    }

    /// A thread that panicked while holding a connection has already rolled back what it was doing.
    fn writer(&self) -> MutexGuard<'_, Connection> {
        self.writer.lock().unwrap_or_else(|e| e.into_inner())
    }
    fn keeper(&self) -> MutexGuard<'_, Connection> {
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
    // A save is on disk before it is confirmed.
    c.pragma_update(None, "synchronous", "FULL")?;
    c.pragma_update(None, "checkpoint_fullfsync", true)?;
    // Text that is forgotten is overwritten, not just marked as free.
    c.pragma_update(None, "secure_delete", true)?;
    c.pragma_update(None, "foreign_keys", true)?;
    c.set_prepared_statement_cache_capacity(64);
    Ok(c)
}
