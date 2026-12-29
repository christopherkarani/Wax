//! Keeping copies of a store the same through a folder that some service brings to every device, such as
//! iCloud Drive, Dropbox or Syncthing. Nobody has to run a server, and devices need not be on at the
//! same time.
//!
//! Everything in the folder is [sealed](wax_seal), but for `wax.json`, which says whose folder it is:
//!
//! - `log` holds parts of the logs. A file in it never changes. Its name is like the id of a memory, so
//!   that later files have greater names.
//! - `devices` has a file for each copy of the store, which only that copy writes: what the user calls
//!   it, and which lines it has merged and cleaned up after.
//!
//! Such a service may bring files in any order, bring back what was deleted, or leave a device behind
//! for weeks. So this holds for everything here, and is all it takes for nothing to be lost:
//!
//! - **A file is only deleted once all of its lines are in files with greater names.** Then the last file
//!   that a line is in stays, even if two devices tidy up at the same moment.
//! - Whoever finds the text of something forgotten in a file writes the file again without it.
//! - Every copy puts its own lines there again if they are gone. Those of others may still be on their way, but not
//!   if the folder is the same as one on a [server](crate::mirror). Then whoever has them does it.
//!
//! A service may also keep only the names of files here, and bring what is in them once somebody reads
//! them. That can take long, so it happens on the side, and nobody who holds a lock waits for it.

use crate::{
    Error, Id, Result, Store, begin, log,
    merge::{Line, end_doubt, merge},
    mirror::{self, Errands, Server},
    notes::NOTES,
    ranges::Ranges,
    segments::{Lock, sync_folder},
};
use rusqlite::{OptionalExtension, Row, Transaction, params};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs::{self, File},
    io::{ErrorKind, Write},
    ops::Bound,
    path::{Path, PathBuf},
    str::FromStr,
    sync::{Mutex, MutexGuard},
};
use wax_seal::{Broken, Code, Seal};

/// A new file is written for about this much text, in bytes.
const FULL: usize = if cfg!(test) { 1 << 16 } else { 1 << 20 };
/// Once a device has this many files that are smaller than one of these, they become one.
const MANY: usize = 8;
const SMALL: [u64; 3] = [FULL as u64 / 64, FULL as u64 / 8, FULL as u64 / 2];
/// No file that Wax writes is larger.
pub(crate) const LARGEST: u64 = 256 << 20;
/// Nor is `wax.json` larger than this.
const LARGEST_WHOSE: u64 = 1 << 16;
/// How long to wait for a file with earlier lines before going on without it, or for one that cannot be
/// read before taking it for damaged, in milliseconds.
const LATE: i64 = 86_400_000;
#[cfg(test)]
thread_local! {
    /// The day is over.
    pub(crate) static IS_LATE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}
/// How often to say that this device is still there, in milliseconds.
const STILL_HERE: i64 = 3_600_000;

pub(crate) const ABOUT: &str = "Wax keeps the memories on your devices the same through this folder. All of it is encrypted. \
Please leave the files as they are. See https://github.com/christopherkarani/wax";

/// Through what a store is kept the same as its other copies.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Sharing {
    /// If it is through a server, this one is inside the store and has the same files as the server.
    pub folder: PathBuf,
    /// The address of a Wax server, with its key if it has one. Show only [`address`](Self::address).
    pub server: Option<String>,
    /// What another device needs to join.
    pub code: Code,
    /// What the user calls this device.
    pub name: String,
}

impl Sharing {
    /// What another device needs beside the code, if this is through a server.
    pub fn address(&self) -> Option<String> {
        Some(Server::new(self.server.as_deref()?, &self.code).ok()?.address)
    }
}

/// A device that has a copy of the store.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Device {
    pub id: Id,
    pub name: String,
    /// It is this one.
    pub here: bool,
    /// When it last had news to tell, in milliseconds since 1970.
    pub at: i64,
    /// How many memories are here that it does not have yet.
    pub behind: u64,
    /// How often it was asked to forget something that it may still have.
    pub to_forget: u64,
    /// What it says of itself cannot be read now, as if the service took it off this disk or has yet to
    /// bring it. Then its name is made up, and it may still have all that it was asked to forget.
    pub unreadable: bool,
}

/// What came of making a store the same as its other copies.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Synced {
    /// Memories that came from other devices.
    pub new: usize,
    /// Memories that went into the folder.
    pub sent: usize,
    /// Memories that others had forgotten, and that are erased here now.
    pub erased: usize,
    /// How often others were told to forget something.
    pub told: usize,
    /// Files that have to wait for others, which should come soon.
    pub waiting: usize,
    /// Files that cannot be read. They may still be on their way.
    pub unreadable: usize,
    /// Files that nobody could read for a long time. They must be damaged, and the user can delete them.
    pub damaged: Vec<PathBuf>,
    /// Nothing that is forgotten here has its text in the folder any more. False as well if some files
    /// cannot be read, as nobody knows what they hold.
    pub clean: bool,
    pub devices: Vec<Device>,
}

/// What `wax.json` says.
#[derive(Serialize, Deserialize)]
pub(crate) struct Whose {
    pub wax: u32,
    pub about: String,
    pub id: String,
    pub proof: String,
}

/// What a file in `devices` says.
///
/// A store that was set back to a backup, or that is a clone, gets another name once it knows. The file under
/// the old name stays, because there may still be a device behind it, until the user takes it off the list.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct About {
    name: String,
    at: i64,
    /// Where its own lines come from. If it was set back to an earlier state, there are several.
    origins: Vec<Id>,
    held: BTreeMap<Id, Ranges>,
}

/// What a file in `log` holds.
#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
struct Part {
    /// Who wrote it.
    by: Option<Id>,
    lines: Vec<Line>,
}

/// What the files in `devices` say, and those that cannot be read.
struct Devices {
    known: BTreeMap<Id, About>,
    unreadable: Vec<Id>,
}

impl Part {
    fn ranges(&self) -> BTreeMap<Id, Ranges> {
        let mut all: BTreeMap<Id, Ranges> = BTreeMap::new();
        self.lines.iter().for_each(|l| all.entry(l.origin).or_default().add(l.n..=l.n));
        all
    }
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
pub(crate) fn plain(id: Id) -> String {
    hex(&id.0)
}

/// The shared folder.
struct Folder {
    at: PathBuf,
    seal: Seal,
}

/// What became of a file.
enum Got<T> {
    There(T),
    /// Another device has deleted it meanwhile.
    Gone,
    Unreadable,
}

impl Folder {
    fn error(at: &Path, why: &'static str) -> Error {
        Error::Folder(at.into(), why)
    }

    fn whose(at: &Path) -> Result<Option<Whose>> {
        let unreadable = || Self::error(at, "its file wax.json cannot be read; it may still be on its way");
        let path = at.join("wax.json");
        let text = fs::metadata(&path).and_then(|m| {
            if m.len() > LARGEST_WHOSE {
                return Ok(None);
            }
            if is_away(&m) {
                bring(vec![path.clone()]);
                return Ok(None);
            }
            fs::read(&path).map(Some)
        });
        match text {
            Err(e) if e.kind() == ErrorKind::NotFound && placeholder(&path).exists() => Err(unreadable()),
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.into()),
            Ok(text) => match text.and_then(|t| serde_json::from_slice::<Whose>(&t).ok()) {
                Some(w) if w.wax > 1 => Err(Error::Newer),
                Some(w) => Ok(Some(w)),
                None => Err(unreadable()),
            },
        }
    }

    fn open(at: &Path, id: Id, code: &Code) -> Result<Self> {
        let whose = Self::whose(at)?.ok_or_else(|| {
            Self::error(at, "it is not there, or not the one that Wax shares its memories through")
        })?;
        let seal = Seal::new(code, &id.0);
        if whose.id != plain(id) || whose.proof != hex(&seal.proof()) {
            return Err(Self::error(
                at,
                "another store is shared through it now; stop sharing, and join again",
            ));
        }
        Ok(Self { at: at.into(), seal })
    }

    /// Writes a file in one go, so that nobody reads half of it.
    fn write(&self, name: &str, what: &[u8]) -> Result<u64> {
        let sealed = self.seal.close(name, what);
        write(&self.at.join(name), &sealed)?;
        Ok(sealed.len() as u64)
    }

    fn read(&self, name: &str) -> Result<Got<Vec<u8>>> {
        let path = self.at.join(name);
        let there = fs::metadata(&path).and_then(|m| {
            let not_now = m.len() > LARGEST || is_away(&m);
            if not_now { Ok(None) } else { fs::read(&path).map(Some) }
        });
        let sealed = match there {
            Err(e) if e.kind() == ErrorKind::NotFound && !placeholder(&path).exists() => {
                return Ok(Got::Gone);
            }
            // The service may not get at it now, such as without a network.
            Err(_) | Ok(None) => return Ok(Got::Unreadable),
            Ok(Some(sealed)) => sealed,
        };
        match self.seal.open(name, &sealed) {
            Ok(what) => Ok(Got::There(what)),
            Err(Broken::Unknown | Broken::Damaged) => Ok(Got::Unreadable),
        }
    }

    /// The files in one of its folders.
    fn list(&self, within: &str) -> Result<BTreeSet<Id>> {
        list(&self.at.join(within))
    }

    fn part(&self, file: Id) -> Result<Got<Part>> {
        Ok(match self.read(&part_name(file))? {
            Got::There(what) => match serde_json::from_slice::<Part>(&what) {
                Ok(p) if p.lines.iter().all(Line::is_sound) => Got::There(p),
                _ => Got::Unreadable,
            },
            Got::Gone => Got::Gone,
            Got::Unreadable => Got::Unreadable,
        })
    }

    /// Returns whether it is gone. On Windows it cannot go while the service has it open.
    fn remove(&self, name: &str) -> bool {
        fs::remove_file(self.at.join(name)).map_or_else(|e| e.kind() == ErrorKind::NotFound, |()| true)
    }

    /// Removes what is left of files that a device did not get to write in full.
    fn sweep(&self) -> Result<()> {
        for within in ["log", "devices"] {
            for f in fs::read_dir(self.at.join(within))? {
                let f = f?;
                let name = f.file_name();
                let old = || {
                    f.metadata()
                        .and_then(|m| m.modified())
                        .is_ok_and(|t| t.elapsed().is_ok_and(|t| t.as_millis() > LATE as u128))
                };
                if name.as_encoded_bytes().starts_with(b".")
                    && name.as_encoded_bytes().ends_with(b".wax.part")
                    && old()
                {
                    let _ = fs::remove_file(f.path());
                }
            }
        }
        Ok(())
    }

    /// Has the service bring what is in its files, on the side.
    fn bring(&self, some: &[&str]) -> Result<()> {
        let mut away = Vec::new();
        for within in some {
            for f in fs::read_dir(self.at.join(within))? {
                let f = f?;
                if f.metadata().is_ok_and(|m| is_away(&m) && m.len() <= LARGEST) {
                    away.push(f.path());
                }
            }
        }
        bring(away);
        Ok(())
    }

    fn devices(&self) -> Result<Devices> {
        let mut all = Devices { known: BTreeMap::new(), unreadable: Vec::new() };
        for id in self.list("devices")? {
            let about = match self.read(&device_name(id))? {
                Got::There(what) => serde_json::from_slice(&what).ok(),
                Got::Gone => continue,
                Got::Unreadable => None,
            };
            match about {
                Some(about) => _ = all.known.insert(id, about),
                None => all.unreadable.push(id),
            }
        }
        // They tell what everybody has. Nothing else asks for them while there is nothing to share.
        if !all.unreadable.is_empty() {
            self.bring(&["devices"])?;
        }
        Ok(all)
    }
}

/// The files in a folder whose names are ids. Everything else is not ours, such as what a service makes
/// of a file that two devices have written at once.
fn list(folder: &Path) -> Result<BTreeSet<Id>> {
    let mut all = BTreeSet::new();
    for f in fs::read_dir(folder)? {
        let name = f?.file_name().to_string_lossy().into_owned();
        // Some versions of iCloud Drive leave such a name in place of a file that is not here yet.
        let name = name.strip_prefix('.').and_then(|n| n.strip_suffix(".icloud")).unwrap_or(&name);
        let id = name.strip_suffix(".wax").and_then(|n| Id::from_str(n).ok().filter(|i| plain(*i) == n));
        // There have to be greater names than any.
        all.extend(id.filter(Id::is_sound));
    }
    Ok(all)
}
fn placeholder(path: &Path) -> PathBuf {
    path.with_file_name(format!(".{}.icloud", path.file_name().unwrap_or_default().to_string_lossy()))
}

/// Whether the service has yet to bring what is in a file, and does so only once somebody reads it.
fn is_away(m: &fs::Metadata) -> bool {
    // SF_DATALESS
    #[cfg(all(target_os = "macos", not(test)))]
    return std::os::macos::fs::MetadataExt::st_flags(m) & 0x4000_0000 != 0;
    #[cfg(all(target_os = "ios", not(test)))]
    return std::os::ios::fs::MetadataExt::st_flags(m) & 0x4000_0000 != 0;
    // Something that a test can set.
    #[cfg(all(unix, test))]
    return std::os::unix::fs::MetadataExt::mode(m) & 0o1000 != 0;
    #[allow(unreachable_code)]
    {
        let _ = m;
        false
    }
}

/// Files that the service was asked to bring.
struct Coming {
    next: VecDeque<PathBuf>,
    /// Those that a thread waits for.
    now: BTreeSet<PathBuf>,
    /// How many have come, or cannot.
    done: u64,
}
static COMING: Mutex<Coming> = Mutex::new(Coming { next: VecDeque::new(), now: BTreeSet::new(), done: 0 });
/// So many at the same time, so that one that hangs does not keep the others from coming.
const BRING: usize = 4;

fn coming() -> MutexGuard<'static, Coming> {
    COMING.lock().unwrap_or_else(|e| e.into_inner())
}

/// Reads files on threads of their own, so that the service brings them.
fn bring(files: Vec<PathBuf>) {
    let mut c = coming();
    for f in files {
        if !c.now.contains(&f) && !c.next.contains(&f) {
            c.next.push_back(f);
        }
    }
    for _ in c.now.len()..BRING {
        let Some(first) = c.next.pop_front() else { return };
        c.now.insert(first.clone());
        let this = first.clone();
        let read = move || {
            let mut next = Some(first);
            while let Some(f) = next {
                // If it cannot get at one now, another sync asks for it again.
                let _ = File::open(&f).and_then(|mut f| std::io::copy(&mut f, &mut std::io::sink()));
                let mut c = coming();
                c.now.remove(&f);
                c.done += 1;
                next = c.next.pop_front();
                c.now.extend(next.clone());
            }
        };
        if std::thread::Builder::new().name("wax bring".into()).spawn(read).is_err() {
            c.now.remove(&this);
            return;
        }
    }
}

/// Whether nobody has written a file for so long that the service must be done with it. A date in the
/// future says as little as one long ago.
fn is_old(m: &fs::Metadata) -> bool {
    let now = std::time::SystemTime::now();
    m.modified()
        .is_ok_and(|t| now.duration_since(t).unwrap_or_else(|e| e.duration()).as_millis() > LATE as u128)
}

fn part_name(file: Id) -> String {
    format!("log/{}.wax", plain(file))
}
pub(crate) fn device_name(id: Id) -> String {
    format!("devices/{}.wax", plain(id))
}

pub(crate) fn write(path: &Path, what: &[u8]) -> Result<()> {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let part = path.with_file_name(format!(".{name}.part"));
    let written = (|| {
        let mut f = File::create(&part)?;
        f.write_all(what)?;
        f.sync_all()?;
        fs::rename(&part, path)
    })();
    if written.is_err() {
        let _ = fs::remove_file(&part);
    }
    // Not every service lets a program do this with its folder.
    let _ = path.parent().map(sync_folder);
    Ok(written?)
}

/// Locked by the one program that syncs. Closing the file is not enough to let go of it: a program that
/// this one is just starting has it open too, for a moment.
pub(crate) struct Syncing(pub Lock);
impl Drop for Syncing {
    fn drop(&mut self) {
        let _ = self.0.give_back();
    }
}

impl Store {
    /// The folder through which this store is shared, if it is.
    pub fn sharing(&self) -> Result<Option<Sharing>> {
        Ok(self.shared_folder()?.map(|(s, _)| s))
    }

    pub(crate) fn shared_folder(&self) -> Result<Option<(Sharing, Id)>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT place, code, name, id, server FROM shared")?;
        let row = |r: &Row| {
            let server: Option<String> = r.get(4)?;
            let sharing = Sharing {
                // The store may have moved.
                folder: if server.is_some() { self.mirror() } else { r.get::<_, String>(0)?.into() },
                server,
                code: Code::from_bytes(r.get(1)?),
                name: r.get(2)?,
            };
            Ok((sharing, r.get(3)?))
        };
        Ok(q.query_row([], row).optional()?)
    }

    /// Shares this store through a folder, which has to be empty or not be there yet. Every other device
    /// needs the code that this gives back to [join](Self::join). Nothing is copied before the first
    /// [`sync`](Self::sync).
    pub fn share(&self, folder: &Path, name: &str) -> Result<Sharing> {
        let folder = &std::path::absolute(folder)?;
        if Folder::whose(folder)?.is_some() {
            return Err(Folder::error(
                folder,
                "a store is shared through it already; join that one, or take another folder",
            ));
        }
        if folder.exists()
            && fs::read_dir(folder)?.any(|f| f.is_ok_and(|f| !is_hidden(&f.file_name().to_string_lossy())))
        {
            return Err(Folder::error(folder, "there is something else in it; take a folder of its own"));
        }
        let (id, code) = (Id::new(log::now()), Code::new());
        let whose = Whose {
            wax: 1,
            about: ABOUT.into(),
            id: plain(id),
            proof: hex(&Seal::new(&code, &id.0).proof()),
        };
        for within in ["log", "devices"] {
            fs::create_dir_all(folder.join(within))?;
        }
        write(&folder.join("wax.json"), &serde_json::to_vec_pretty(&whose).expect("it is plain text"))?;
        self.go_through(folder, id, code, name)
    }

    /// Makes this store the same as one that is shared through a folder already. Both keep what they have.
    pub fn join(&self, folder: &Path, code: &str, name: &str) -> Result<Sharing> {
        let folder = &std::path::absolute(folder)?;
        let code = Code::parse(code).ok_or(Error::Invalid("there is a mistake in the code"))?;
        let whose = Folder::whose(folder)?.ok_or_else(|| {
            Folder::error(folder, "no store is shared through it, or it is still on its way")
        })?;
        let id: Id = whose.id.parse()?;
        if whose.proof != hex(&Seal::new(&code, &id.0).proof()) {
            return Err(Error::Invalid("the code belongs to another folder"));
        }
        self.go_through(folder, id, code, name)
    }

    /// Shares through a folder that is ready for it, instead of what this store was shared through before.
    fn go_through(&self, folder: &Path, id: Id, code: Code, name: &str) -> Result<Sharing> {
        let before = self.shared_folder()?;
        self.leave_server()?;
        let sharing = self.share_through(folder, id, code, name, None)?;
        self.leave_folder(before, id);
        Ok(sharing)
    }

    /// Takes this device off the list in the folder that it shared through before, if it is another one than now. If
    /// that is out of reach, the others can do it.
    pub(crate) fn leave_folder(&self, before: Option<(Sharing, Id)>, now: Id) {
        let Some((s, id)) = before.filter(|(s, id)| s.server.is_none() && *id != now) else { return };
        // Whoever is syncing notices soon that it is another one.
        let Ok(_alone) = self.alone() else { return };
        if let (Ok(folder), Ok(own)) = (Folder::open(&s.folder, id, &s.code), self.own_origins()) {
            own.into_iter().for_each(|o| _ = folder.remove(&device_name(o)));
        }
    }

    pub(crate) fn share_through(
        &self,
        folder: &Path,
        id: Id,
        code: Code,
        name: &str,
        server: Option<&str>,
    ) -> Result<Sharing> {
        self.same_file()?;
        let place = folder.to_str().ok_or(Error::Invalid("the name of the folder is not readable text"))?;
        self.change(|t| {
            unshare(t)?;
            t.execute("DELETE FROM server_left WHERE place = ?", [plain(id)])?;
            t.execute(
                "INSERT INTO shared (place, id, code, name, server) VALUES (?, ?, ?, ?, ?)",
                params![place, id, code.bytes(), name, server],
            )?;
            Ok(())
        })?;
        Ok(Sharing { folder: folder.into(), server: server.map(Into::into), code, name: name.into() })
    }

    /// Stops sharing. What is here stays, and so does what other devices and the folder have. A server has yet to
    /// [hear](Self::servers_left) of it.
    pub fn stop_sharing(&self) -> Result<()> {
        self.same_file()?;
        let before = self.shared_folder()?;
        let own: Vec<String> = self.own_origins()?.into_iter().map(device_name).collect();
        self.change(|t| {
            if let Some((s, _)) = &before {
                mirror::leave(t, s, &own)?;
            }
            unshare(t)
        })?;
        // Whoever is syncing notices that soon.
        let _alone = self.alone()?;
        // If the folder is out of reach, the others can still take this device off their list.
        if let Some((s, id)) = before {
            if s.server.is_some() {
                self.clear_mirror()?;
            } else if let Ok(folder) = Folder::open(&s.folder, id, &s.code) {
                own.iter().for_each(|f| _ = folder.remove(f));
            }
        }
        Ok(())
    }

    /// Before this store is shared through something else.
    pub(crate) fn leave_server(&self) -> Result<()> {
        if self.server()?.is_some() { self.stop_sharing() } else { Ok(()) }
    }

    /// Waits for whoever syncs or does [errands](Self::errands), and keeps others from it.
    pub(crate) fn alone(&self) -> Result<(Errands, Syncing)> {
        let locks = (self.errands_lock()?, Syncing(Lock::open(&self.folder.join("lock-sync"))?));
        locks.0.0.take()?;
        locks.1.0.take()?;
        Ok(locks)
    }

    /// Takes a device off the list, such as one that is lost. It still has its memories and the code. If
    /// it comes back, it is on the list again.
    pub fn remove_device(&self, id: Id) -> Result<()> {
        let (s, shared) = self.shared_folder()?.ok_or(NOT_SHARED)?;
        if self.own_origins()?.first() == Some(&id) {
            return Err(Error::Invalid("this is the device itself; stop sharing instead"));
        }
        let name = device_name(id);
        self.will_go(&name, &[])?;
        if Folder::open(&s.folder, shared, &s.code)?.remove(&name) {
            Ok(())
        } else {
            Err(Folder::error(&s.folder, "the device could not be taken off the list; try again in a moment"))
        }
    }

    /// The ids that this one has among the [devices](Self::devices), or had before it was set back to a backup.
    pub fn own_devices(&self) -> Result<Vec<Id>> {
        self.own_origins()
    }
    /// Where the lines come from that were saved to this file, the newest first.
    pub(crate) fn own_origins(&self) -> Result<Vec<Id>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT id FROM origin WHERE file = ? ORDER BY origin DESC")?;
        Ok(q.query_map([&self.this], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?)
    }

    pub(crate) fn change<T>(&self, f: impl FnOnce(&Transaction) -> Result<T>) -> Result<T> {
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let done = f(&t)?;
        log::done(t)?;
        Ok(done)
    }

    /// The file with which this device gets on the list of those that share a store, before it has anything of it.
    pub(crate) fn introduction(&self, id: Id, code: &Code, name: &str) -> Result<(String, Vec<u8>)> {
        let origins = self.own_origins()?;
        let file = device_name(*origins.first().ok_or(Error::Changed)?);
        let about = About { name: name.into(), at: log::now(), origins, held: BTreeMap::new() };
        let what = serde_json::to_vec(&about).expect("it is plain text");
        let sealed = Seal::new(code, &id.0).close(&file, &what);
        Ok((file, sealed))
    }

    /// The devices that share this store, as far as is known here: this one first, and then those that
    /// were heard of last.
    pub fn devices(&self) -> Result<Vec<Device>> {
        let (s, id) = self.shared_folder()?.ok_or(NOT_SHARED)?;
        self.compare(Folder::open(&s.folder, id, &s.code)?.devices()?)
    }

    fn compare(&self, devices: Devices) -> Result<Vec<Device>> {
        // An older name of this one can be that of a clone.
        let (held, own) = (self.held()?, self.own_origins()?.first().copied());
        // Whoever forgot these may not have said so to that device either.
        let doubts = self.doubts()?;
        let mut all = Vec::new();
        for (id, d) in devices.known {
            let here = own == Some(id);
            let mut missing = BTreeMap::new();
            if !here {
                for (origin, lines) in &held {
                    let left =
                        d.held.get(origin).map_or_else(|| lines.clone(), |theirs| lines.without(theirs));
                    missing.insert(*origin, left);
                }
            }
            let (behind, mut to_forget) = self.count(&missing)?;
            if !here {
                to_forget += doubts;
            }
            all.push(Device { id, name: d.name, here, at: d.at, behind, to_forget, unreadable: false });
        }
        for id in devices.unreadable.into_iter().filter(|id| own != Some(*id)) {
            let end = plain(id).split_off(28).to_uppercase();
            let to_forget = self.count(&held)?.1 + doubts;
            let name = format!("Device {end}");
            all.push(Device { id, name, here: false, at: 0, behind: 0, to_forget, unreadable: true });
        }
        all.sort_by_key(|d| (!d.here, std::cmp::Reverse(d.at)));
        Ok(all)
    }

    /// How many memories came without their text, and without a word on who forgot them.
    fn doubts(&self) -> Result<u64> {
        let r = self.reader();
        Ok(r.db.prepare_cached("SELECT count(*) FROM shared_doubt")?.query_row([], |r| r.get(0))?)
    }

    /// Makes this store the same as the others that share its folder, as far as the folder has news of
    /// them. `None` if another program is at it. `go` is asked before every file, and stops this if it
    /// says no. Then the next time goes on from there.
    ///
    /// This does without files that the service has yet to bring. While it brings them, [`is_waiting`](Self::is_waiting)
    /// says so, and after that another sync finds more.
    pub fn sync(&self, go: &dyn Fn() -> bool) -> Result<Option<Synced>> {
        self.same_file()?;
        if log::is_newer(&self.reader().db)? {
            return Err(Error::Newer);
        }
        let syncing = Syncing(Lock::open(&self.folder.join("lock-sync"))?);
        if !syncing.0.try_take()? {
            return Ok(None);
        }
        let (s, id) = self.shared_folder()?.ok_or(NOT_SHARED)?;
        self.make_mirror(&s)?;
        let folder = Folder::open(&s.folder, id, &s.code)?;
        // Nothing that is over goes out.
        while self.expire()? {}
        let done = Synced::default();
        let mut sync =
            Sync { store: self, folder, id, go, done, there: BTreeSet::new(), last: None, unread: None };
        let done = sync.run(&s.name);
        // Even if something went wrong after that.
        let mut tally = self.tally();
        for (all, more) in
            tally.iter_mut().zip([sync.done.new, sync.done.sent, sync.done.erased, sync.done.told])
        {
            *all += more;
        }
        drop(tally);
        done?;
        Ok(Some(sync.done))
    }

    /// How many memories came, were sent and were erased by all that [`sync`](Self::sync) did since this was last
    /// asked, in any thread, and how often others were told to forget something.
    pub fn synced_since(&self) -> [usize; 4] {
        std::mem::take(&mut *self.tally())
    }
    fn tally(&self) -> MutexGuard<'_, [usize; 4]> {
        self.tally.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// How much was saved, corrected or forgotten here that the folder, or the server, does not have yet.
    pub fn unsent(&self) -> Result<u64> {
        let got_there = if self.server()?.is_some() { Some(self.got_there()?) } else { None };
        let mut there = Ranges::default();
        for (file, seqs) in self.files()? {
            if got_there.as_ref().is_none_or(|files| files.contains(&part_name(file))) {
                there.add_all(&seqs);
            }
        }
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT seq FROM log WHERE origin IN (SELECT origin FROM origin WHERE file = ?)",
        )?;
        let mut left = 0;
        for seq in q.query_map([&self.this], |r| r.get::<_, u64>(0))? {
            left += !there.has(seq?) as u64;
        }
        Ok(left)
    }

    /// Which entries of the log each of the files has that are known here.
    fn files(&self) -> Result<BTreeMap<Id, Ranges>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT file, first, last FROM shared_lines")?;
        let mut rows = q.query([])?;
        let mut all: BTreeMap<Id, Ranges> = BTreeMap::new();
        while let Some(r) = rows.next()? {
            all.entry(r.get(0)?).or_default().add(r.get(1)?..=r.get(2)?);
        }
        Ok(all)
    }

    /// Whether the last sync got everything done. If not, there is no point in trying again at once.
    pub fn is_in_step(&self) -> bool {
        self.synced.lock().unwrap_or_else(|e| e.into_inner()).is_some()
    }

    /// Whether the service is bringing files that a [`sync`](Self::sync) asked for.
    pub fn is_waiting(&self) -> bool {
        let c = coming();
        !c.next.is_empty() || !c.now.is_empty()
    }
    /// How many it has brought so far, or could not.
    pub fn brought(&self) -> u64 {
        coming().done
    }

    /// Whether [`sync`](Self::sync) may find something to do that it did not find the last time.
    pub fn has_news(&self) -> Result<bool> {
        let Some((s, _)) = self.shared_folder()? else { return Ok(false) };
        let last = self.last()?;
        let synced = self.synced.lock().unwrap_or_else(|e| e.into_inner());
        let Some((to, files, at)) = &*synced else { return Ok(true) };
        // If the folder cannot be read, that is news too.
        Ok(*to != last
            || !(0..STILL_HERE).contains(&(log::now() - at))
            || list(&s.folder.join("log")).map_or(true, |f| f != *files))
    }
}

const NOT_SHARED: Error = Error::Invalid("this store is not shared with other devices");

fn unshare(t: &Transaction) -> Result<()> {
    Ok(t.execute_batch(
        "DELETE FROM shared; DELETE FROM shared_file; DELETE FROM shared_text; DELETE FROM server_file;",
    )?)
}

/// Such as `.DS_Store`.
fn is_hidden(name: &str) -> bool {
    name.starts_with('.') || ["desktop.ini", "Icon\r"].contains(&name)
}

struct Sync<'a> {
    store: &'a Store,
    folder: Folder,
    id: Id,
    go: &'a dyn Fn() -> bool,
    done: Synced,
    /// The files that there were at the beginning.
    there: BTreeSet<Id>,
    /// The greatest name of a file that is known here.
    last: Option<Id>,
    /// And of one that may be read later.
    unread: Option<Id>,
}

impl Sync<'_> {
    fn run(&mut self, name: &str) -> Result<()> {
        let devices = self.folder.devices()?;
        self.introduce(name, &devices)?;
        self.fetch()?;
        if self.done.waiting + self.done.unreadable == 0 && self.store.doubts()? > 0 {
            self.store.change(|t| end_doubt(t, &self.store.this))?;
        }
        let before = self.store.last()?;
        self.publish(&devices.known)?;
        self.tidy()?;
        self.done.clean = self.scrub()?;
        self.pack()?;
        let told = self.say_what_is_here(name, &devices.known)?;
        self.done.devices = self.store.compare(self.folder.devices()?)?;
        // Files that are damaged for good do not change that. Another look now and then is enough.
        let clean = self.done.clean || !self.done.damaged.is_empty();
        let mut files = self.folder.list("log")?;
        // Others may have written some meanwhile that nobody has looked at here.
        let known = self.files()?;
        files.retain(|f| self.there.contains(f) || known.contains_key(f));
        let seen = (told && self.done.unreadable == 0 && self.done.waiting == 0 && clean).then_some((
            before,
            files,
            log::now(),
        ));
        if seen.is_none() {
            self.folder.bring(&["devices", "log"])?;
        }
        *self.store.synced.lock().unwrap_or_else(|e| e.into_inner()) = seen;
        Ok(())
    }

    /// Gets a new device on the list of the others, without a word yet on what it has. It can say that only once it
    /// is done with what it has to forget, and that may take a while.
    fn introduce(&self, name: &str, devices: &Devices) -> Result<()> {
        let origins = self.store.own_origins()?;
        let id = *origins.first().ok_or(Error::Changed)?;
        if devices.known.contains_key(&id) || devices.unreadable.contains(&id) {
            return Ok(());
        }
        let about = About { name: name.into(), at: log::now(), origins, held: BTreeMap::new() };
        self.folder.write(&device_name(id), &serde_json::to_vec(&about).expect("it is plain text"))?;
        Ok(())
    }

    fn go(&self) -> Result<()> {
        if !(self.go)() {
            return Err(Error::Paused);
        }
        // Another program may have stopped sharing, or begun with another folder.
        let r = self.store.reader();
        let same = r.db.prepare_cached("SELECT 1 FROM shared WHERE id = ?")?.exists([self.id])?;
        if same { Ok(()) } else { Err(NOT_SHARED) }
    }

    /// Merges the files that came since the last time.
    fn fetch(&mut self) -> Result<()> {
        let there = self.folder.list("log")?;
        let known: BTreeMap<Id, u64> = {
            let r = self.store.reader();
            let mut q = r.db.prepare_cached("SELECT file, size FROM shared_file")?;
            q.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<rusqlite::Result<_>>()?
        };
        self.last = known.keys().last().copied();
        let gone: Vec<Id> = known.keys().filter(|f| !there.contains(f)).copied().collect();
        if !gone.is_empty() {
            self.store.change(|t| gone.iter().try_for_each(|f| leave(t, *f)))?;
        }
        // Each time, one of them is read to see whether it is as it was. All of them would take too long.
        let one = log::now() as usize % known.len().max(1);
        for (i, (file, size)) in known.iter().enumerate().filter(|(_, (f, _))| there.contains(f)) {
            self.look_after(*file, *size, i == one)?;
        }
        let mut left: Vec<Id> = there.iter().filter(|f| !known.contains_key(f)).copied().collect();
        self.there = there;
        if left.is_empty() {
            return Ok(());
        }
        let mut held = self.store.held()?;
        // A conversation is saved in the order of its lines, so that is how they have to go into the log.
        // Lines that go on from ones that are not here yet have to wait for them.
        let mut late = false;
        loop {
            let (mut wait, mut news) = (Vec::new(), false);
            for &file in &left {
                self.go()?;
                let part = match self.folder.part(file)? {
                    Got::There(part) => part,
                    Got::Gone => continue,
                    Got::Unreadable => {
                        let path = self.folder.at.join(part_name(file));
                        if fs::metadata(&path).is_ok_and(|m| !is_away(&m) && is_old(&m)) {
                            self.done.damaged.push(path);
                        } else {
                            self.done.unreadable += 1;
                            self.unread = self.unread.max(Some(file));
                        }
                        continue;
                    }
                };
                let all = part.ranges();
                // Not for ever, though.
                let now = late && !(0..LATE).contains(&(log::now() - file.time()));
                #[cfg(test)]
                let now = now || late && IS_LATE.get();
                let mut some: BTreeMap<Id, Ranges> = BTreeMap::new();
                for (origin, lines) in &all {
                    let here = held.entry(*origin).or_default();
                    for r in lines.iter() {
                        if now || *r.start() == 1 || here.has(r.start() - 1) {
                            here.add(r.clone());
                            some.entry(*origin).or_default().add(r);
                        }
                    }
                }
                let whole = some == all;
                let lines: Vec<&Line> =
                    part.lines.iter().filter(|l| some.get(&l.origin).is_some_and(|s| s.has(l.n))).collect();
                let size = fs::metadata(self.folder.at.join(part_name(file))).map_or(0, |m| m.len());
                let merged = self.store.change(|t| {
                    let merged = merge(t, &self.store.this, &lines)?;
                    if whole {
                        enter(t, &self.store.this, file, size, part.by, &merged.seqs)?;
                    }
                    Ok(merged)
                })?;
                if whole {
                    self.last = self.last.max(Some(file));
                }
                self.done.new += merged.new;
                self.done.erased += merged.erased;
                news |= merged.new_lines > 0;
                if !whole {
                    wait.push(file);
                }
            }
            if wait.is_empty() || late && !news {
                self.done.waiting = wait.len();
                return Ok(());
            }
            // Those that waited may be able to go on now. If none is, some may have waited for too long.
            late = !news;
            left = wait;
        }
    }

    /// Sees to it that a file that is known here can still be read by those who do not know it yet.
    fn look_after(&mut self, file: Id, size: u64, read: bool) -> Result<()> {
        let Ok(m) = fs::metadata(self.folder.at.join(part_name(file))) else { return Ok(()) };
        if m.len() == size && !read || is_away(&m) {
            return Ok(());
        }
        self.go()?;
        match self.folder.part(file)? {
            Got::There(_) if m.len() == size => {}
            Got::There(_) => self.note_size(file, m.len())?,
            Got::Gone => self.store.change(|t| leave(t, file))?,
            Got::Unreadable => {
                if !self.mend(file)? {
                    self.done.unreadable += 1;
                }
            }
        }
        Ok(())
    }

    /// Writes a file again that is known here and cannot be read. Returns whether it did: not as long as the
    /// service may be at it.
    fn mend(&self, file: Id) -> Result<bool> {
        let name = part_name(file);
        if !fs::metadata(self.folder.at.join(&name)).is_ok_and(|m| !is_away(&m) && is_old(&m)) {
            return Ok(false);
        }
        let mut part = Part { by: self.store.own_origins()?.first().copied(), lines: Vec::new() };
        for r in self.files()?.remove(&file).unwrap_or_default().iter() {
            part.lines.extend(self.store.lines(r, usize::MAX)?.0);
        }
        // Under its own name, so that the service cannot take the damaged one for something else.
        let size = self.folder.write(&name, &serde_json::to_vec(&part).expect("it is plain text"))?;
        self.note_size(file, size)?;
        Ok(true)
    }

    fn note_size(&self, file: Id, size: u64) -> Result<()> {
        self.store.change(|t| {
            t.execute("UPDATE shared_file SET size = ? WHERE file = ?", params![size, file])?;
            Ok(())
        })
    }

    /// Writes lines to the folder that are not in it: those that were saved here, and those of devices
    /// that are not on the list any more. Not those that may be in a file that is still on its way.
    fn publish(&mut self, devices: &BTreeMap<Id, About>) -> Result<()> {
        let own = self.store.own_origins()?;
        // A server had them once, or they would not be here. If it lost them, the device they come from may be lost too.
        let is_whole = self.store.server()?.is_some();
        let others: BTreeSet<Id> = devices
            .values()
            .filter(|_| !is_whole)
            .flat_map(|d| &d.origins)
            .filter(|o| !own.contains(o))
            .copied()
            .collect();
        let mut all = Ranges::default();
        all.add(1..=self.store.last()?);
        let mut part = Vec::new();
        let mut size = 0;
        let mut not = self.covered()?;
        not.add_all(&self.store.seqs_of_notes()?);
        for r in all.without(&not).iter() {
            let (mut first, end) = r.into_inner();
            while first <= end {
                let (mut lines, last) = self.store.lines(first..=end, FULL - size)?;
                first = last + 1;
                lines.retain(|l| {
                    !others.contains(&l.origin) && self.unread.is_none_or(|u| l.id.time() > u.time())
                });
                size += lines.iter().map(Line::bytes).sum::<usize>();
                part.extend(lines);
                if size >= FULL {
                    self.send(std::mem::take(&mut part))?;
                    size = 0;
                }
            }
        }
        self.send(part)
    }

    fn send(&mut self, lines: Vec<Line>) -> Result<()> {
        if lines.is_empty() {
            return Ok(());
        }
        self.go()?;
        let memories = lines.iter().filter(|l| l.text.is_some()).count();
        let told = lines.iter().filter(|l| l.kind == 2).count();
        self.put(lines)?;
        // Not before, or what fails and is tried again would count twice.
        self.done.sent += memories;
        self.done.told += told;
        Ok(())
    }

    /// Writes a new file with lines that are in the log here.
    fn put(&mut self, lines: Vec<Line>) -> Result<()> {
        if lines.is_empty() {
            return Ok(());
        }
        let file = Id::after(log::now(), self.last);
        let part = Part { by: self.store.own_origins()?.first().copied(), lines };
        let mut seqs = Ranges::default();
        {
            let r = self.store.reader();
            let mut q = r.db.prepare_cached("SELECT seq FROM log WHERE id = ?")?;
            for l in &part.lines {
                let seq = q.query_row([l.id], |r| r.get(0))?;
                seqs.add(seq..=seq);
            }
        }
        let what = serde_json::to_vec(&part).expect("it is plain text");
        let size = self.folder.write(&part_name(file), &what)?;
        self.last = Some(file);
        self.store.change(|t| enter(t, &self.store.this, file, size, part.by, &seqs))
    }

    /// Which entries of the log are in the files that are known here.
    fn covered(&self) -> Result<Ranges> {
        let mut all = Ranges::default();
        self.files()?.values().for_each(|seqs| all.add_all(seqs));
        Ok(all)
    }
    fn files(&self) -> Result<BTreeMap<Id, Ranges>> {
        self.store.files()
    }

    /// Deletes files whose lines are all in files with greater names.
    fn tidy(&self) -> Result<()> {
        let mut later = Ranges::default();
        for (file, seqs) in self.files()?.into_iter().rev() {
            if seqs.without(&later).is_empty() {
                self.delete(file)?;
            } else {
                later.add_all(&seqs);
            }
        }
        Ok(())
    }
    /// Returns whether it is gone. If not, its lines are in later files, so the next time will do.
    fn delete(&self, file: Id) -> Result<bool> {
        let name = part_name(file);
        let mut all = self.files()?;
        let (mut left, mut instead) = (all.remove(&file).unwrap_or_default(), Vec::new());
        for (later, seqs) in all.range(file..).rev() {
            let without = left.without(seqs);
            if without != left {
                instead.push(part_name(*later));
                left = without;
            }
        }
        self.store.will_go(&name, &instead)?;
        let gone = self.folder.remove(&name);
        if gone {
            self.store.change(|t| leave(t, file))?;
        }
        Ok(gone)
    }

    /// Writes files again that have the text of something forgotten. Returns whether none has any more.
    fn scrub(&mut self) -> Result<bool> {
        let (texts, found): (Vec<u64>, Vec<Id>) = {
            let r = self.store.reader();
            let mut q = r.db.prepare_cached("SELECT seq FROM shared_text")?;
            let texts = q.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
            let mut q = r.db.prepare_cached(
                "SELECT DISTINCT file FROM shared_lines JOIN shared_text ON seq BETWEEN first AND last
                 ORDER BY file",
            )?;
            (texts, q.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?)
        };
        // Who knows what is in the files that cannot be read, if anything was ever forgotten.
        let all = self.done.unreadable + self.done.waiting + self.done.damaged.len() == 0;
        let mut clean = all || {
            let r = self.store.reader();
            let forgotten =
                format!("SELECT 1 FROM log WHERE kind < 2 AND text IS NULL AND origin <> {NOTES}");
            !r.db.prepare_cached(&forgotten)?.exists([])?
        };
        for file in found {
            self.go()?;
            match self.folder.part(file)? {
                Got::There(mut part) => {
                    if self.strip(&mut part.lines)? {
                        let all = self.files()?;
                        let mut later = Ranges::default();
                        let after = (Bound::Excluded(file), Bound::Unbounded);
                        all.range(after).for_each(|(_, seqs)| later.add_all(seqs));
                        // Unless that was done before, and only this one could not be deleted.
                        if all.get(&file).is_some_and(|seqs| !seqs.without(&later).is_empty()) {
                            self.put(part.lines)?;
                        }
                        clean &= self.delete(file)?;
                    }
                }
                Got::Gone => self.store.change(|t| leave(t, file))?,
                Got::Unreadable => clean &= self.mend(file)?,
            }
        }
        if clean && !texts.is_empty() {
            self.store.change(|t| {
                let mut q = t.prepare_cached("DELETE FROM shared_text WHERE seq = ?")?;
                texts.iter().try_for_each(|seq| q.execute([seq]).map(|_| ()))?;
                Ok(())
            })?;
        }
        Ok(clean)
    }

    /// Takes the text out of lines that are forgotten here. Returns whether there was any.
    fn strip(&self, lines: &mut [Line]) -> Result<bool> {
        let r = self.store.reader();
        let mut q = r.db.prepare_cached("SELECT text IS NULL FROM log WHERE id = ?")?;
        let mut any = false;
        for l in lines.iter_mut().filter(|l| l.has_text()) {
            if q.query_row([l.id], |r| r.get(0)).optional()?.unwrap_or(false) {
                l.strip();
                any = true;
            }
        }
        Ok(any)
    }

    /// Makes one file of many small ones that were written here.
    fn pack(&mut self) -> Result<()> {
        for small in SMALL {
            loop {
                let files: Vec<(Id, u64)> = {
                    let r = self.store.reader();
                    let mut q = r.db.prepare_cached(
                        "SELECT file, size FROM shared_file WHERE own AND size < ? ORDER BY file",
                    )?;
                    q.query_map([small], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<rusqlite::Result<_>>()?
                };
                if files.len() < MANY || !self.make_one(&files)? {
                    break;
                }
            }
        }
        Ok(())
    }

    /// Makes one file of the first of these, as many as it takes for a full one. Returns whether it did.
    fn make_one(&mut self, files: &[(Id, u64)]) -> Result<bool> {
        let mut lines: BTreeMap<Id, Line> = BTreeMap::new();
        let (mut size, mut old) = (0, Vec::new());
        for &(file, long) in files {
            if size >= FULL as u64 {
                break;
            }
            self.go()?;
            let Got::There(part) = self.folder.part(file)? else {
                self.mend(file)?;
                continue;
            };
            for l in part.lines {
                let same = lines.entry(l.id).or_insert_with(|| l.clone());
                // One of the two may be from before it was forgotten.
                if l.is_memory() && l.text.is_none() {
                    same.strip();
                }
            }
            size += long;
            old.push(file);
        }
        if old.len() < 2 {
            return Ok(false);
        }
        let mut lines: Vec<Line> = lines.into_values().collect();
        lines.sort_by_key(|l| (l.origin, l.n));
        self.strip(&mut lines)?;
        self.put(lines)?;
        let mut gone = true;
        for file in old {
            gone &= self.delete(file)?;
        }
        Ok(gone)
    }

    /// Tells the others what is here, and that everything forgotten is gone. Returns whether it did. If
    /// another program still reads the old text, the next time will do.
    fn say_what_is_here(&self, name: &str, devices: &BTreeMap<Id, About>) -> Result<bool> {
        let held = self.store.held()?;
        if !self.store.purge_now(self.go)? {
            return Ok(false);
        }
        self.go()?;
        let origins = self.store.own_origins()?;
        let id = *origins.first().ok_or(Error::Changed)?;
        let now = About { name: name.into(), at: log::now(), origins, held };
        let before = devices.get(&id);
        let same = before.is_some_and(|b| {
            (0..STILL_HERE).contains(&(now.at - b.at)) && *b == About { at: b.at, ..now.clone() }
        });
        if !same {
            self.folder.write(&device_name(id), &serde_json::to_vec(&now).expect("it is plain text"))?;
        }
        self.folder.sweep()?;
        Ok(true)
    }
}

/// Notes down what a file holds.
fn enter(t: &Transaction, this: &str, file: Id, size: u64, by: Option<Id>, seqs: &Ranges) -> Result<()> {
    t.prepare_cached(
        "INSERT OR REPLACE INTO shared_file (file, size, own)
         VALUES (?, ?, EXISTS (SELECT 1 FROM origin WHERE id = ? AND file = ?))",
    )?
    .execute(params![file, size, by, this])?;
    let mut q = t.prepare_cached("INSERT OR REPLACE INTO shared_lines VALUES (?, ?, ?)")?;
    for r in seqs.iter() {
        q.execute(params![file, r.start(), r.end()])?;
    }
    // Others may be deleted because of it.
    mirror::expect(t, &part_name(file))
}
fn leave(t: &Transaction, file: Id) -> Result<()> {
    t.prepare_cached("DELETE FROM shared_file WHERE file = ?")?.execute([file])?;
    Ok(())
}
