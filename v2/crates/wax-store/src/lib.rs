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

#[cfg(target_family = "wasm")]
mod local_time;
mod log;
mod merge;
mod mirror;
mod notes;
mod ranges;
mod segments;
mod sync;
#[cfg(test)]
mod sync_tests;
#[cfg(test)]
mod tests;
mod view;

pub use log::{
    Entry, Forgotten, Id, LONGEST, LONGEST_SUGGESTION, Moment, New, Page, Rule, Saved, Shelves, Stats, Who,
};
pub use mirror::{Errand, Errands, Left, Listing, Server, mark};
pub use notes::{Cut, Stretch};
pub use segments::{Alone, Read, Ready, Todo};
pub use sync::{Device, Sharing, Synced};
pub use view::View;
pub use wax_seal::Code;

use rusqlite::{
    Connection,
    ErrorCode::{DatabaseBusy, NotADatabase},
    Transaction,
    TransactionBehavior::Immediate,
};
use std::{
    collections::BTreeSet,
    fmt,
    fs::File,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, TryLockError},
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
    /// The program has paused the store, usually because it is about to sleep itself.
    Paused,
    /// No such memory, or it has already been replaced or forgotten.
    NotFound(Id),
    /// The model file cannot be used, and why.
    Model(String),
    /// The folder that a store is shared through cannot be used, and why.
    Folder(PathBuf, &'static str),
    /// The server that a store is shared through, and why it cannot be used.
    Server(String, String),
    /// So many things that the user saved, corrected or forgot have not reached the others who share this yet.
    Unsent(u64),
    /// This invitation is to the team with this name, which the user is in already, but in another place.
    Moves(String),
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
            Self::Paused => write!(f, "the store is paused"),
            Self::NotFound(id) => {
                write!(f, "there is no memory {id}, or it was already replaced or forgotten")
            }
            Self::Model(why) => write!(f, "{why}"),
            Self::Folder(folder, why) => write!(f, "the folder {} cannot be used: {why}", folder.display()),
            Self::Server(address, why) => write!(f, "the server {address} cannot be used: {why}"),
            Self::Unsent(1) => write!(f, "one change of yours has not reached the others yet"),
            Self::Unsent(n) => write!(f, "{n} changes of yours have not reached the others yet"),
            Self::Moves(team) => write!(
                f,
                "this invitation takes the team {team}, which you are in already, to another place. Somebody who was \
                 kept out of it can make one like that too, and would get all that is in it, so ask the others first"
            ),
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
    /// How long to wait for another process that is writing.
    patience: Duration,
    /// Tells the file that is open from another one in the same place.
    this: String,
    writer: Mutex<Connection>,
    reader: Mutex<view::Reader>,
    keeper: Mutex<segments::Keeper>,
    /// Locked by the one program that reads new texts in the background.
    reading: segments::Lock,
    /// What there was when this last synced: how far the log went, the files in the folder, and when.
    synced: Mutex<Option<(u64, BTreeSet<Id>, i64)>>,
    tally: Arc<Mutex<[usize; 4]>>,
}

/// Where a store is that was open before.
pub struct Place {
    folder: PathBuf,
    codes: Codes,
    patience: Duration,
    this: String,
    tally: Arc<Mutex<[usize; 4]>>,
}

impl Place {
    /// Opens the store again. Fails if it is gone, or if there is another one in its place.
    pub fn open(&self) -> Result<Store> {
        log::same_file(&self.folder, &self.this)?;
        let mut store = Store::open_for(&self.folder, self.codes, self.patience)?;
        store.tally = self.tally.clone();
        if store.this == self.this { Ok(store) } else { Err(Error::Changed) }
    }
}

impl Store {
    /// Opens the store in `folder`, or makes one if there is none. The folder must be a store, be
    /// empty or not exist.
    pub fn open(folder: &Path, codes: Codes) -> Result<Self> {
        Self::open_for(folder, codes, PATIENCE)
    }

    /// The same, for someone who would rather go without than wait long: whatever is done with the
    /// store fails if another program is writing all through `patience`.
    pub fn open_for(folder: &Path, codes: Codes, patience: Duration) -> Result<Self> {
        // The program may go to another folder while the store is open.
        let folder = &std::path::absolute(folder)?;
        let not_a_store = || Error::NotAStore(folder.into());
        let file = folder.join("log.db");
        if !file.exists() {
            if folder.exists() && !folder.is_dir() {
                return Err(not_a_store());
            }
            private_folder(folder)?;
            for f in std::fs::read_dir(folder)? {
                let name = f?.file_name();
                // Another process may have begun to make the store just now.
                if !name.as_encoded_bytes().starts_with(b".") && !file.exists() {
                    return Err(not_a_store());
                }
            }
            // SQLite gives the files that it puts beside it the same rights.
            match private_file(&file, false) {
                Err(e) if e.kind() != std::io::ErrorKind::AlreadyExists => return Err(e.into()),
                _ => {}
            }
        }
        let prepared = connect(&file, patience).and_then(|mut c| {
            let this = log::prepare(&mut c, folder, patience)?;
            Ok((c, this))
        });
        let (writer, this) = prepared.map_err(|e| match e {
            Error::Sqlite(e) if e.sqlite_error_code() == Some(NotADatabase) => not_a_store(),
            e => e,
        })?;
        private_folder(&folder.join("index"))?;
        let store = Self {
            folder: folder.into(),
            codes,
            patience,
            this,
            writer: Mutex::new(writer),
            reader: Mutex::new(view::Reader::new(connect(&file, patience)?)),
            keeper: Mutex::new(segments::Keeper::new(connect(&file, patience)?, folder)?),
            reading: segments::Lock::open(&folder.join("lock-reading"))?,
            synced: Mutex::new(None),
            tally: Arc::default(),
        };
        store.adopt()?;
        Ok(store)
    }

    pub fn folder(&self) -> &Path {
        &self.folder
    }

    /// What it takes to open this store again after it was dropped.
    pub fn place(&self) -> Place {
        let (folder, this, tally) = (self.folder.clone(), self.this.clone(), self.tally.clone());
        Place { folder, codes: self.codes, patience: self.patience, this, tally }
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

/// Begins a change of the store, once nobody else is changing it.
///
/// SQLite can wait by itself, but looks less and less often, so that whoever has waited for long
/// comes last again and again while others keep writing.
fn begin(c: &Connection, patience: Duration) -> Result<Transaction<'_>> {
    let start = Instant::now();
    c.busy_timeout(Duration::ZERO)?;
    let begun = loop {
        match Transaction::new_unchecked(c, Immediate) {
            Err(e) if e.sqlite_error_code() == Some(DatabaseBusy) && start.elapsed() < patience => {
                // Not all of them at the same moments.
                let odd = start.elapsed().subsec_nanos() % 1000;
                std::thread::sleep(Duration::from_micros(500 + u64::from(odd)));
            }
            begun => break begun,
        }
    };
    c.busy_timeout(patience)?;
    let begun = begun?;
    // A later version of Wax may have changed the store since it was opened here.
    if log::is_newer(&begun)? { Err(Error::Newer) } else { Ok(begun) }
}

/// How long to wait for another process that is writing, unless told otherwise.
const PATIENCE: Duration = Duration::from_secs(10);

/// Makes a folder that only this user can look into, and any that it has to be in.
pub fn private_folder(folder: &Path) -> std::io::Result<()> {
    let mut make = std::fs::DirBuilder::new();
    make.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut make, 0o700);
    make.create(folder)
}

/// Makes a file that only this user can read, and which must not be there yet unless it may be written `over`.
pub fn private_file(file: &Path, over: bool) -> std::io::Result<File> {
    let mut make = File::options();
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

fn connect(file: &Path, patience: Duration) -> Result<Connection> {
    let c = Connection::open(file)?;
    // Another process may be writing. Writes are short, so waiting is nearly always enough.
    c.busy_timeout(patience)?;
    // A save is on disk before it is confirmed. On Apple's systems that takes one more setting,
    // because there an ordinary sync leaves it in the drive's own memory.
    c.pragma_update(None, "synchronous", "FULL")?;
    c.pragma_update(None, "fullfsync", true)?;
    // Text that is forgotten is overwritten, not just marked as free.
    c.pragma_update(None, "secure_delete", true)?;
    c.pragma_update(None, "foreign_keys", true)?;
    // Android has no folder for the files that SQLite sometimes needs for a moment.
    #[cfg(target_os = "android")]
    c.pragma_update(None, "temp_store", "MEMORY")?;
    // The other journal, which `log::prepare` asks for, needs memory that connections share, and in a
    // browser there is none. This one keeps readers out while something is written, but there is only
    // one thread anyway.
    #[cfg(target_family = "wasm")]
    c.pragma_update(None, "journal_mode", "TRUNCATE")?;
    c.set_prepared_statement_cache_capacity(64);
    Ok(c)
}
