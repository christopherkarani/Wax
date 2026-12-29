//! Keeping the index in step with the log.
//!
//! What was saved waits in `todo` until the model has read it, then in `pending` until there is
//! enough for a segment. Small segments are merged into larger ones. One process at a time does
//! this, but others save, correct, forget and read meanwhile, and any process may be killed at any
//! point. So a new segment file is entered in one transaction, which first checks that nothing it
//! was based on has changed, and files that are not entered are removed.

use crate::{
    Error, Result, Store, begin,
    view::{Loaded, open_segment},
};
use rusqlite::{Connection, ErrorCode, OptionalExtension, ToSql, Transaction, params};
#[cfg(target_os = "android")]
use rustix::fs::FlockOperation;
use std::{
    fs::{self, File},
    io::Write,
    ops::RangeInclusive,
    path::Path,
    sync::Arc,
    time::{Duration, Instant},
};
use wax_core::{
    code::Code,
    segment::{Passage, Segment},
};

/// How many passages wait before they are put in a segment.
const SMALL: usize = if cfg!(test) { 16 } else { 1 << 10 };
/// Segments of at least this many passages are not merged further, so none is more than twice as
/// large. Forgetting something has to write its segment again, so this keeps that quick.
const LARGE: usize = if cfg!(test) { 256 } else { 1 << 14 };
/// How long forgetting something may take to clean up before it is left for later.
const PURGE: Duration = Duration::from_secs(10);
/// How long to wait for a piece of upkeep that somebody else does.
const MOMENT: Duration = Duration::from_secs(1);
/// How many segments of about one size there may be before they are merged.
const STEP: usize = 8;

/// An entry the model has to read.
#[derive(Clone, Debug, PartialEq)]
pub struct Todo {
    pub seq: u64,
    pub text: String,
    /// How many of its passages the model has read already.
    pub from: usize,
}

/// What the model has read of one entry.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Read {
    pub seq: u64,
    /// Which passages this is about: from this number up to another. If another process has read
    /// some of them meanwhile, this is left out.
    pub from: usize,
    pub to: usize,
    pub passages: Vec<Ready>,
    /// There are more passages after these.
    pub rest: bool,
}

/// A passage the model has read.
#[derive(Clone, Debug, PartialEq)]
pub struct Ready {
    /// Where it is in the text, in bytes.
    pub start: u32,
    pub end: u32,
    pub vector: Code,
    pub pieces: Vec<u16>,
    /// Which of the pieces have a code, and the codes.
    pub coded: Vec<u16>,
    pub codes: Vec<Code>,
}

/// A row of `pending`, with what the index needs from the log.
pub(crate) struct Row {
    pub seq: u64,
    pub ready: Ready,
    shelf: u32,
    at: i64,
}

fn codes_from(b: &[u8]) -> Vec<Code> {
    b.as_chunks::<48>()
        .0
        .iter()
        .map(|c| std::array::from_fn(|i| u64::from_le_bytes(c.as_chunks().0[i])))
        .collect()
}
fn numbers_from(b: &[u8]) -> Vec<u16> {
    b.as_chunks().0.iter().map(|b| u16::from_le_bytes(*b)).collect()
}
fn bytes_of_numbers(all: &[u16]) -> Vec<u8> {
    all.iter().flat_map(|x| x.to_le_bytes()).collect()
}
fn bytes_of(codes: &[Code]) -> Vec<u8> {
    codes.iter().flatten().flat_map(|w| w.to_le_bytes()).collect()
}

/// The columns that [`Row::read`] expects.
pub(crate) const ROW: &str = "SELECT row, pending.seq, start, end, vector, pieces, coded, codes, shelf, at
  FROM pending JOIN log USING (seq)";

/// Part of the index that cannot be used and has to be made again.
#[derive(Debug)]
pub(crate) enum Broken {
    Segment(String),
    /// What is pending of an entry.
    Entry(u64),
}

/// The connection for upkeep of the index, and the file that is locked meanwhile, so that only one
/// process does it at a time. The system unlocks it when a process ends, however it ends.
pub(crate) struct Keeper {
    db: Connection,
    lock: Lock,
}
impl Keeper {
    pub fn new(db: Connection, folder: &Path) -> Result<Self> {
        Ok(Self { db, lock: Lock::open(&folder.join("lock"))? })
    }
}

/// A file that is there only to be locked.
pub(crate) struct Lock(#[cfg_attr(target_family = "wasm", expect(dead_code))] File);
impl Lock {
    pub fn open(file: &Path) -> Result<Self> {
        // Windows locks only files that are open for reading or for all of writing.
        Ok(Self(File::options().read(true).write(true).create(true).truncate(false).open(file)?))
    }
}
#[cfg(not(any(target_family = "wasm", target_os = "android")))]
impl Lock {
    /// Waits for whoever has it.
    pub fn take(&self) -> Result<()> {
        Ok(self.0.lock()?)
    }
    /// Returns whether it was free.
    pub fn try_take(&self) -> Result<bool> {
        match self.0.try_lock() {
            Err(std::fs::TryLockError::WouldBlock) => Ok(false),
            locked => Ok(locked.map(|()| true).map_err(std::io::Error::from)?),
        }
    }
    pub fn give_back(&self) -> Result<()> {
        Ok(self.0.unlock()?)
    }
}
/// Rust does the same everywhere else, but says that Android has no locks.
#[cfg(target_os = "android")]
impl Lock {
    fn flock(&self, how: FlockOperation) -> rustix::io::Result<()> {
        rustix::io::retry_on_intr(|| rustix::fs::flock(&self.0, how))
    }
    pub fn take(&self) -> Result<()> {
        Ok(self.flock(FlockOperation::LockExclusive).map_err(std::io::Error::from)?)
    }
    pub fn try_take(&self) -> Result<bool> {
        match self.flock(FlockOperation::NonBlockingLockExclusive) {
            Err(rustix::io::Errno::WOULDBLOCK) => Ok(false),
            locked => Ok(locked.map(|()| true).map_err(std::io::Error::from)?),
        }
    }
    pub fn give_back(&self) -> Result<()> {
        Ok(self.flock(FlockOperation::Unlock).map_err(std::io::Error::from)?)
    }
}
/// In a browser nothing can lock a file. Whoever opens the store there sees to it that nobody else does.
#[cfg(target_family = "wasm")]
impl Lock {
    pub fn take(&self) -> Result<()> {
        Ok(())
    }
    pub fn try_take(&self) -> Result<bool> {
        Ok(true)
    }
    pub fn give_back(&self) -> Result<()> {
        Ok(())
    }
}

/// While somebody has this, nobody else gets it, in this program or in another one.
pub struct Alone(Lock);
impl Alone {
    /// Waits for whoever has it. The file is there only for that.
    pub fn wait(file: &Path) -> Result<Self> {
        let lock = Lock::open(file)?;
        lock.take()?;
        Ok(Self(lock))
    }
}
impl Drop for Alone {
    fn drop(&mut self) {
        let _ = self.0.give_back();
    }
}

/// While this is there, no other program reads new texts in the background.
pub struct Reading<'a>(&'a Lock);
impl Drop for Reading<'_> {
    fn drop(&mut self) {
        let _ = self.0.give_back();
    }
}

impl Row {
    pub fn read(r: &rusqlite::Row) -> Result<std::result::Result<Self, Broken>> {
        let seq = r.get(1)?;
        let bytes = |i: usize| r.get::<_, Vec<u8>>(i);
        let ready = Ready {
            start: r.get(2)?,
            end: r.get(3)?,
            vector: codes_from(&bytes(4)?).first().copied().unwrap_or_default(),
            pieces: numbers_from(&bytes(5)?),
            coded: numbers_from(&bytes(6)?),
            codes: codes_from(&bytes(7)?),
        };
        let row = Self { seq, ready, shelf: r.get(8)?, at: r.get(9)? };
        Ok(if row.passage().is_sound() { Ok(row) } else { Err(Broken::Entry(seq)) })
    }
    pub fn passage(&self) -> Passage<'_> {
        self.ready.passage(self.seq, self.shelf, self.at)
    }
}

impl Ready {
    /// What an index needs of it, with what the log says about the entry.
    pub fn passage(&self, entry: u64, shelf: u32, at: i64) -> Passage<'_> {
        Passage {
            entry,
            start: self.start,
            end: self.end,
            shelf,
            at,
            vector: self.vector,
            pieces: &self.pieces,
            coded: &self.coded,
            codes: &self.codes,
        }
    }
}

/// How far the log had got with replacing and forgetting. If this moves while a segment is being
/// made, the segment may hold something that is forgotten, and must not be used.
fn ended(c: &Connection) -> Result<u64> {
    Ok(c.prepare_cached("SELECT ifnull(max(ended), 0) FROM log WHERE ended IS NOT NULL")?
        .query_row([], |r| r.get(0))?)
}

fn made(c: &Connection) -> Result<Option<(u32, u64)>> {
    let mut q = c.prepare_cached("SELECT version, model FROM made")?;
    Ok(q.query_row([], |r| Ok((r.get(0)?, r.get::<_, i64>(1)? as u64))).optional()?)
}

/// Goes through the entries in `range` that the model has not read yet, until those that `take` says
/// yes to have `bytes` of text. Returns how much they have.
fn unread(
    c: &Connection,
    range: RangeInclusive<u64>,
    bytes: usize,
    newest: bool,
    mut take: impl FnMut(u64, usize, usize) -> Result<bool>,
) -> Result<usize> {
    const OLDEST: &str = "SELECT seq, octet_length(text), passages FROM todo JOIN log USING (seq)
                          WHERE seq BETWEEN ? AND ? ORDER BY seq";
    const NEWEST: &str = "SELECT seq, octet_length(text), passages FROM todo JOIN log USING (seq)
                          WHERE seq BETWEEN ? AND ? ORDER BY seq DESC";
    let most = |seq: u64| seq.min(i64::MAX as u64);
    let mut q = c.prepare_cached(if newest { NEWEST } else { OLDEST })?;
    let mut rows = q.query([most(*range.start()), most(*range.end())])?;
    let mut size = 0;
    while size < bytes
        && let Some(r) = rows.next()?
    {
        let long = r.get::<_, Option<usize>>(1)?.unwrap_or(0);
        if take(r.get(0)?, long, r.get(2)?)? {
            size += long.max(1);
        }
    }
    Ok(size)
}

impl Store {
    /// Entries in `range` of the log that the model has not read yet, up to about `bytes` of text in
    /// all, starting with the oldest or the newest. Leaves out those that `take` says no to, given
    /// the place in the log and the length.
    pub fn todo(
        &self,
        range: RangeInclusive<u64>,
        bytes: usize,
        newest: bool,
        mut take: impl FnMut(u64, usize) -> bool,
    ) -> Result<Vec<Todo>> {
        let r = self.reader();
        let mut text = r.db.prepare_cached("SELECT text FROM log WHERE seq = ? AND text IS NOT NULL")?;
        let mut all = Vec::new();
        unread(&r.db, range, bytes, newest, |seq, long, from| {
            let wanted = take(seq, long);
            if wanted {
                let text = text.query_row([seq], |r| r.get(0)).optional()?.unwrap_or_default();
                all.push(Todo { seq, text, from });
            }
            Ok(wanted)
        })?;
        Ok(all)
    }

    /// The same without the texts. Returns how much text there is.
    pub fn unread(
        &self,
        range: RangeInclusive<u64>,
        bytes: usize,
        newest: bool,
        mut take: impl FnMut(u64, usize) -> bool,
    ) -> Result<usize> {
        unread(&self.reader().db, range, bytes, newest, |seq, long, _| Ok(take(seq, long)))
    }

    /// Keeps all other programs from reading new texts in the background until the result is
    /// dropped, so that they do not all read the same ones. `None` if one of them is at it.
    pub fn reading(&self) -> Result<Option<Reading<'_>>> {
        Ok(self.reading.try_take()?.then(|| Reading(&self.reading)))
    }

    /// The place in the log of the newest entry.
    pub fn last(&self) -> Result<u64> {
        let r = self.reader();
        Ok(r.db.prepare_cached("SELECT ifnull(max(seq), 0) FROM log")?.query_row([], |r| r.get(0))?)
    }

    /// Records what the model made of some entries. Leaves out what another process did first, and
    /// entries that were replaced or forgotten meanwhile. Returns false, without having done
    /// anything, if others were writing until `end`.
    pub fn done(&self, all: &[Read], end: Option<Instant>) -> Result<bool> {
        if all.iter().flat_map(|r| &r.passages).any(|p| !p.passage(0, 0, 0).is_sound()) {
            return Err(Error::Invalid("every code needs a word piece"));
        }
        let Some(end) = end else {
            self.write_done(&self.writer(), all, self.patience)?;
            return Ok(true);
        };
        let Some(c) = self.writer_until(end) else { return Ok(false) };
        let patience = end.saturating_duration_since(Instant::now()).min(self.patience);
        match self.write_done(&c, all, patience) {
            Err(Error::Sqlite(e)) if e.sqlite_error_code() == Some(ErrorCode::DatabaseBusy) => Ok(false),
            done => done.map(|()| true),
        }
    }

    fn write_done(&self, c: &Connection, all: &[Read], patience: Duration) -> Result<()> {
        let t = begin(c, patience)?;
        self.same_codes(&t)?;
        for r in all {
            let still_to_do = if r.rest {
                t.prepare_cached("UPDATE todo SET passages = ? WHERE seq = ? AND passages = ?")?
                    .execute(params![r.to, r.seq, r.from])?
            } else {
                t.prepare_cached("DELETE FROM todo WHERE seq = ? AND passages = ?")?
                    .execute(params![r.seq, r.from])?
            };
            if still_to_do == 0 {
                continue;
            }
            for p in &r.passages {
                t.prepare_cached(
                    "INSERT INTO pending (seq, start, end, vector, pieces, coded, codes)
                     VALUES (?, ?, ?, ?, ?, ?, ?)",
                )?
                .execute(params![
                    r.seq,
                    p.start,
                    p.end,
                    bytes_of(&[p.vector]),
                    bytes_of_numbers(&p.pieces),
                    bytes_of_numbers(&p.coded),
                    bytes_of(&p.codes)
                ])?;
            }
        }
        Ok(t.commit()?)
    }

    /// Runs `f` while no other process does upkeep. `None` if another does and `wait` is false.
    pub(crate) fn keep<T>(
        &self,
        wait: bool,
        f: impl FnOnce(&mut Connection) -> Result<T>,
    ) -> Result<Option<T>> {
        let mut keeper = match self.keeper.try_lock() {
            // Another thread does.
            Err(std::sync::TryLockError::WouldBlock) if !wait => return Ok(None),
            Err(std::sync::TryLockError::Poisoned(e)) => e.into_inner(),
            Ok(k) => k,
            Err(_) => self.keeper(),
        };
        let k = &mut *keeper;
        if wait {
            k.lock.take()?;
        } else if !k.lock.try_take()? {
            return Ok(None);
        }
        let done = f(&mut k.db);
        k.lock.give_back()?;
        done.map(Some)
    }

    /// Does one piece of upkeep, if any is due, and says whether it did. Call it again until it
    /// has nothing to do.
    pub fn tidy(&self) -> Result<bool> {
        let done = self.keep(false, |c| Ok(self.purge_some(c)? || self.settle(c)? || self.merge(c)?))?;
        Ok(done.unwrap_or(false))
    }

    /// Makes sure that nothing forgotten is left in any file of the store. Returns whether that
    /// worked. If not, [`tidy`](Self::tidy) tries again.
    pub(crate) fn purge(&self) -> Result<bool> {
        let end = Instant::now() + PURGE;
        loop {
            let left = self.keep(true, |c| {
                while self.purge_some(c)? && Instant::now() < end {}
                Ok(c.prepare_cached("SELECT 1 FROM purge")?.exists([])?)
            })?;
            if left == Some(false) {
                return Ok(true);
            }
            if Instant::now() > end {
                return Ok(false);
            }
            // Another program is reading, and will be done in a moment.
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// The same, but only for as long as `go` says yes, and without waiting for anyone but a moment for whoever does
    /// upkeep.
    pub(crate) fn purge_now(&self, go: &dyn Fn() -> bool) -> Result<bool> {
        let late = Instant::now() + MOMENT;
        loop {
            if !self.reader().db.prepare_cached("SELECT 1 FROM purge")?.exists([])? {
                return Ok(true);
            }
            let left = self.keep(false, |c| {
                while go() && self.purge_some(c)? {}
                Ok(c.prepare_cached("SELECT 1 FROM purge")?.exists([])?)
            })?;
            match left {
                Some(left) => return Ok(!left),
                None if !go() || Instant::now() > late => return Ok(false),
                None => std::thread::sleep(Duration::from_millis(10)),
            }
        }
    }

    fn purge_some(&self, c: &mut Connection) -> Result<bool> {
        let due: Option<i64> = c.query_row("SELECT max(seq) FROM purge", [], |r| r.get(0))?;
        let Some(due) = due else { return Ok(false) };
        // This also closes files that are no longer in use, which Windows wants before they go.
        let view = self.view()?;
        if due > 0 {
            let due = due as u64;
            let holds = view.segments.iter().find(|s| (s.first..=s.last).contains(&due));
            if let Some(s) = holds.filter(|s| !s.segment.find(due).is_empty()) {
                self.replace(c, std::slice::from_ref(s))?;
            } else {
                c.execute("DELETE FROM purge WHERE seq = ?", [due])?;
            }
            return Ok(true);
        }
        // No segment in use holds anything forgotten. That leaves old files and the journal.
        let first_mark: i64 = c.query_row("SELECT min(seq) FROM purge", [], |r| r.get(0))?;
        if !self.sweep(c)? || !empty_journal(c, self.patience)? {
            return Ok(false);
        }
        // Marks made since then are lower.
        c.execute("DELETE FROM purge WHERE seq BETWEEN ? AND -1", [first_mark])?;
        Ok(true)
    }

    /// Removes index files that are not in use, such as those of a process that was killed. Only
    /// for the one that does upkeep. Returns whether none is left.
    fn sweep(&self, c: &Connection) -> Result<bool> {
        let mut clean = true;
        for f in fs::read_dir(self.folder.join("index"))? {
            let f = f?;
            let name = f.file_name().to_string_lossy().into_owned();
            let ours = name.strip_suffix(".seg").or(name.strip_suffix(".part"));
            if ours.is_some_and(|n| n.len() == 24 && n.bytes().all(|b| b.is_ascii_hexdigit()))
                && !c.prepare_cached("SELECT 1 FROM segment WHERE file = ?")?.exists([&name])?
            {
                clean &= remove(&f.path());
            }
        }
        Ok(clean)
    }

    /// Puts what is pending into a segment, once there is enough.
    fn settle(&self, c: &mut Connection) -> Result<bool> {
        let t = c.transaction()?;
        let one =
            |sql: &str, p: &[&dyn ToSql]| -> Result<Option<u64>> { Ok(t.query_row(sql, p, |r| r.get(0))?) };
        let Some(first) = one("SELECT min(seq) FROM pending", &[])? else { return Ok(false) };
        // Segments follow the log, so nothing after an entry that is still to be read.
        let unread = one("SELECT min(seq) FROM todo", &[])?;
        // Nor past the next segment, when these entries come from one that was taken out.
        let next = one("SELECT min(first) FROM segment WHERE first > ?", &[&first])?;
        let end = unread.into_iter().chain(next).min().unwrap_or(u64::MAX >> 1);
        let fills_a_gap = next.is_some() && Some(end) == next;

        let mut rows: Vec<Row> = Vec::new();
        let mut last = end - 1;
        {
            let sql = format!("{ROW} WHERE pending.seq < ? AND ended IS NULL ORDER BY pending.seq, row");
            let mut q = t.prepare_cached(&sql)?;
            let mut found = q.query([end])?;
            while let Some(r) = found.next()? {
                let row = match Row::read(r)? {
                    Ok(row) => row,
                    Err(broken) => {
                        self.rebuild(&broken)?;
                        return Ok(true);
                    }
                };
                if rows.len() >= LARGE && rows[rows.len() - 1].seq != row.seq {
                    last = row.seq - 1;
                    break;
                }
                rows.push(row);
            }
        }
        // The segment ends at an entry that exists, so that later ones are not taken to be in it.
        last = one("SELECT max(seq) FROM log WHERE seq <= ?", &[&last])?.unwrap_or(first);
        let ended_then = ended(&t)?;
        t.commit()?;
        if last < first || (rows.len() < SMALL && !fills_a_gap) {
            return Ok(false);
        }
        let passages: Vec<Passage> = rows.iter().map(Row::passage).collect();
        self.enter(c, &passages, first, last, ended_then, |t| {
            Ok(t.execute("DELETE FROM pending WHERE seq BETWEEN ? AND ?", params![first, last])? > 0)
        })
    }

    /// Merges neighbours once there are many of about one size.
    fn merge(&self, c: &mut Connection) -> Result<bool> {
        let view = self.view()?;
        for target in [SMALL * STEP, LARGE] {
            for run in view.segments.chunk_by(|a, b| a.segment.len() < target && b.segment.len() < target) {
                let mut total = 0;
                let enough = run.iter().position(|s| {
                    total += s.segment.len();
                    total >= target
                });
                if let Some(end) = enough
                    && end > 0
                {
                    return self.replace(c, &run[..=end]);
                }
            }
        }
        Ok(false)
    }

    /// Writes some neighbouring segments again as one, without what is gone.
    fn replace(&self, c: &mut Connection, old: &[Arc<Loaded>]) -> Result<bool> {
        let ended_then = ended(c)?;
        // The view these came from may be older than that, so look again at what is gone.
        let view = self.view()?;
        let old: Option<Vec<&Arc<Loaded>>> =
            old.iter().map(|o| view.segments.iter().find(|s| s.file == o.file)).collect();
        let Some(old) = old else { return Ok(false) };
        let (first, last) = (old[0].first, old[old.len() - 1].last);
        let mut passages: Vec<Passage> = Vec::new();
        for s in &old {
            // Never carry damage over into a new file that then looks sound.
            if s.segment.check().is_err() {
                self.rebuild(&Broken::Segment(s.file.clone()))?;
                return Ok(true);
            }
            passages
                .extend((0..s.segment.len()).filter(|&i| !s.gone.contains(i)).map(|i| s.segment.passage(i)));
        }
        self.enter(c, &passages, first, last, ended_then, |t| {
            // The new segment covers all between them, so there must be nothing between that is
            // still on its way, from a segment that was taken out.
            let between = "SELECT EXISTS (SELECT 1 FROM todo WHERE seq BETWEEN ?1 AND ?2)
                               OR EXISTS (SELECT 1 FROM pending WHERE seq BETWEEN ?1 AND ?2)";
            if t.query_row(between, params![first, last], |r| r.get(0))? {
                return Ok(false);
            }
            for s in &old {
                if t.execute("DELETE FROM segment WHERE file = ?", [&s.file])? == 0 {
                    return Ok(false);
                }
            }
            t.execute("DELETE FROM purge WHERE seq BETWEEN ? AND ?", params![first, last])?;
            Ok(true)
        })
    }

    /// Writes a segment file and enters it, if `check` agrees that all is still as it was. `check`
    /// also removes what the segment replaces.
    fn enter(
        &self,
        c: &mut Connection,
        passages: &[Passage],
        first: u64,
        last: u64,
        ended_then: u64,
        check: impl FnOnce(&Transaction) -> Result<bool>,
    ) -> Result<bool> {
        let mut name = [0u8; 12];
        getrandom::fill(&mut name).expect("the system gives random numbers");
        let file: String = name.iter().map(|b| format!("{b:02x}")).collect::<String>() + ".seg";
        let entered = (|| -> Result<bool> {
            if !passages.is_empty() {
                let index = self.folder.join("index");
                let part = index.join(&file).with_extension("part");
                let mut f = crate::private_file(&part, true)?;
                f.write_all(&Segment::build(passages, self.codes.vocabulary, self.codes.model))?;
                f.sync_all()?;
                fs::rename(&part, index.join(&file))?;
                sync_folder(&index)?;
            }
            let t = begin(c, self.patience)?;
            self.same_codes(&t)?;
            // What was only corrected since is taken out when the segment is opened.
            let forgotten =
                "SELECT EXISTS (SELECT 1 FROM log WHERE ended > ? AND seq BETWEEN ? AND ? AND text IS NULL)";
            if t.query_row(forgotten, params![ended_then, first, last], |r| r.get(0))? || !check(&t)? {
                return Ok(false);
            }
            if !passages.is_empty() {
                // Entries of a damaged segment may have been read again and settled since.
                let overlaps = "SELECT EXISTS (SELECT 1 FROM segment WHERE first <= ? AND last >= ?)";
                if t.query_row(overlaps, params![last, first], |r| r.get(0))? {
                    return Ok(false);
                }
                t.execute("INSERT INTO segment VALUES (?, ?, ?)", params![file, first, last])?;
            }
            t.commit()?;
            Ok(true)
        })();
        // Whatever is not in use now: the new file if it was not entered, or else what it replaces.
        let swept = self.view().and_then(|_| self.sweep(c));
        let entered = entered?;
        swept?;
        Ok(entered)
    }

    /// Takes out what cannot be used and has its entries read again.
    pub(crate) fn rebuild(&self, broken: &Broken) -> Result<()> {
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        match broken {
            Broken::Segment(file) => {
                t.execute(
                    "INSERT OR IGNORE INTO todo (seq) SELECT seq FROM log JOIN segment ON seq BETWEEN first AND last
                     WHERE file = ? AND text IS NOT NULL AND ended IS NULL",
                    [file],
                )?;
                t.execute("DELETE FROM segment WHERE file = ?", [file])?;
            }
            Broken::Entry(seq) => {
                if t.execute("DELETE FROM pending WHERE seq = ?", [seq])? > 0 {
                    t.execute("INSERT OR REPLACE INTO todo (seq) VALUES (?)", [seq])?;
                }
            }
        }
        Ok(t.commit()?)
    }

    /// Reads every segment in full, and has the damaged ones made again. Returns how many were.
    pub fn check(&self) -> Result<usize> {
        let mut bad = 0;
        for s in &self.view()?.segments {
            // The file, not the open copy, which may be from before the damage.
            let sound = open_segment(&self.folder.join("index").join(&s.file))?.and_then(|s| s.check());
            if sound.is_err() && self.view()?.segments.iter().any(|now| now.file == s.file) {
                self.rebuild(&Broken::Segment(s.file.clone()))?;
                bad += 1;
            }
        }
        Ok(bad)
    }

    /// Makes the index this process's own: if its codes were made another way, all are made again.
    pub(crate) fn adopt(&self) -> Result<()> {
        let c = self.writer();
        if made(&c)? == Some((self.codes.version, self.codes.model)) {
            // Nothing to write, so nobody has to be waited for.
            return Ok(());
        }
        let t = begin(&c, self.patience)?;
        match made(&t)? {
            Some((version, _)) if version > self.codes.version => return Err(Error::Newer),
            Some(m) if m == (self.codes.version, self.codes.model) => {}
            _ => {
                t.execute_batch(
                    "INSERT OR REPLACE INTO todo (seq) SELECT seq FROM log WHERE text IS NOT NULL AND ended IS NULL;
                     DELETE FROM segment;
                     DELETE FROM pending;
                     DELETE FROM made;",
                )?;
                t.execute(
                    "INSERT INTO made VALUES (?, ?)",
                    params![self.codes.version, self.codes.model as i64],
                )?;
            }
        }
        Ok(t.commit()?)
    }

    /// Another version of Wax may have opened the store since and made the index its own.
    pub(crate) fn same_codes(&self, c: &Connection) -> Result<()> {
        if made(c)? == Some((self.codes.version, self.codes.model)) { Ok(()) } else { Err(Error::Changed) }
    }
}

/// Returns whether the file is gone. On Windows it cannot go while a program has it open.
fn remove(path: &Path) -> bool {
    match fs::remove_file(path) {
        Err(e) => e.kind() == std::io::ErrorKind::NotFound,
        Ok(()) => true,
    }
}

/// Puts everything in SQLite's journal in its place and empties it. Returns false if another
/// program is reading what is still in there.
fn empty_journal(c: &Connection, patience: Duration) -> Result<bool> {
    // First without keeping anyone from saving. Only if that did it all is the rest quick.
    let row = |r: &rusqlite::Row| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?));
    let (busy, there, moved) = c.query_row("PRAGMA wal_checkpoint(PASSIVE)", [], row)?;
    if busy != 0 || moved < there {
        return Ok(false);
    }
    c.busy_timeout(Duration::from_millis(50))?;
    let emptied = c.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], row);
    c.busy_timeout(patience)?;
    match emptied {
        Err(e) if e.sqlite_error_code() == Some(ErrorCode::DatabaseBusy) => Ok(false),
        emptied => Ok(emptied?.0 == 0),
    }
}

/// So that the new name survives a power cut. Windows has no need of it, and no way to do it.
pub(crate) fn sync_folder(folder: &Path) -> Result<()> {
    if cfg!(unix) {
        File::open(folder)?.sync_all()?;
    }
    Ok(())
}
