//! Keeping the index in step with the log.
//!
//! What was saved waits in `todo` until the model has read it, then in `pending` until there is
//! enough for a segment. Small segments are merged into larger ones. Every step is one transaction
//! that starts by checking that nothing it was based on has changed, so any number of processes can
//! do this at once, and a process may be killed at any point.

use crate::{
    Error, Result, Store,
    view::{Loaded, open_segment},
};
use rusqlite::{Connection, OptionalExtension, ToSql, Transaction, TransactionBehavior::Immediate, params};
use std::{
    fs::{self, File},
    io::Write,
    path::Path,
    sync::Arc,
    time::{Duration, SystemTime},
};
use wax_core::{
    code::Code,
    segment::{Passage, Segment},
};

/// How many passages wait before they are put in a segment.
const SMALL: usize = if cfg!(test) { 16 } else { 1 << 10 };
/// Segments of at least this many passages are not merged further. Forgetting something has to
/// write its segment again, so this keeps that quick.
const LARGE: usize = if cfg!(test) { 256 } else { 1 << 16 };
/// How many segments of about one size there may be before they are merged.
const STEP: usize = 8;

/// An entry the model has to read.
#[derive(Clone, Debug, PartialEq)]
pub struct Todo {
    pub seq: u64,
    pub text: String,
}

/// A passage the model has read.
#[derive(Clone, Debug, PartialEq)]
pub struct Ready {
    /// Where it is in the text, in bytes.
    pub start: u32,
    pub end: u32,
    pub vector: Code,
    pub pieces: Vec<u16>,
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
fn bytes_of(codes: &[Code]) -> Vec<u8> {
    codes.iter().flatten().flat_map(|w| w.to_le_bytes()).collect()
}

/// The columns that [`Row::read`] expects.
pub(crate) const ROW: &str = "SELECT row, pending.seq, start, end, vector, pieces, codes, shelf, at
  FROM pending JOIN log USING (seq)";

impl Row {
    pub fn read(r: &rusqlite::Row) -> Result<Self> {
        let blob =
            |i: usize| r.get_ref(i)?.as_blob().map_err(|_| Error::Invalid("the index holds something odd"));
        let ready = Ready {
            start: r.get(2)?,
            end: r.get(3)?,
            vector: codes_from(blob(4)?).first().copied().unwrap_or_default(),
            pieces: blob(5)?.as_chunks().0.iter().map(|b| u16::from_le_bytes(*b)).collect(),
            codes: codes_from(blob(6)?),
        };
        if ready.pieces.len() != ready.codes.len() {
            return Err(Error::Invalid("the index holds something odd"));
        }
        Ok(Self { seq: r.get(1)?, ready, shelf: r.get(7)?, at: r.get(8)? })
    }
    pub fn passage(&self) -> Passage<'_> {
        Passage {
            entry: self.seq,
            start: self.ready.start,
            end: self.ready.end,
            shelf: self.shelf,
            at: self.at,
            vector: self.ready.vector,
            pieces: &self.ready.pieces,
            codes: &self.ready.codes,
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

impl Store {
    /// The oldest entries that the model has not read yet, up to about `bytes` of text.
    pub fn todo(&self, bytes: usize) -> Result<Vec<Todo>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT seq, text FROM todo JOIN log USING (seq) ORDER BY seq")?;
        let mut rows = q.query([])?;
        let (mut all, mut size) = (Vec::new(), 0);
        while size < bytes
            && let Some(r) = rows.next()?
        {
            let text: String = r.get::<_, Option<String>>(1)?.unwrap_or_default();
            size += text.len();
            all.push(Todo { seq: r.get(0)?, text });
        }
        Ok(all)
    }

    /// Records what the model made of some entries. Ones that another process did first, or that
    /// were replaced or forgotten meanwhile, are left out.
    pub fn done(&self, all: &[(u64, Vec<Ready>)]) -> Result<()> {
        let mut c = self.writer();
        let t = c.transaction_with_behavior(Immediate)?;
        self.same_codes(&t)?;
        for (seq, passages) in all {
            if t.prepare_cached("DELETE FROM todo WHERE seq = ?")?.execute([seq])? == 0 {
                continue;
            }
            for p in passages {
                let pieces: Vec<u8> = p.pieces.iter().flat_map(|x| x.to_le_bytes()).collect();
                t.prepare_cached(
                    "INSERT INTO pending (seq, start, end, vector, pieces, codes) VALUES (?, ?, ?, ?, ?, ?)",
                )?
                .execute(params![
                    seq,
                    p.start,
                    p.end,
                    bytes_of(&[p.vector]),
                    pieces,
                    bytes_of(&p.codes)
                ])?;
            }
        }
        Ok(t.commit()?)
    }

    /// Does one piece of upkeep, if any is due, and says whether it did. Call it again until it
    /// has nothing to do.
    pub fn tidy(&self) -> Result<bool> {
        let c = &mut self.keeper();
        Ok(self.purge_some(c)? || self.settle(c)? || self.merge(c)?)
    }

    /// Makes sure that nothing forgotten is left in the index or in SQLite's journal. Returns
    /// whether that worked.
    pub(crate) fn purge(&self) -> Result<bool> {
        let c = &mut self.keeper();
        while self.purge_some(c)? {}
        Ok(!c.prepare_cached("SELECT 1 FROM purge")?.exists([])?)
    }

    fn purge_some(&self, c: &mut Connection) -> Result<bool> {
        let due: Option<u64> = c.query_row("SELECT max(seq) FROM purge", [], |r| r.get(0))?;
        let Some(due) = due else { return Ok(false) };
        if due == 0 {
            // Other programs that are reading at this moment get a second to finish.
            c.busy_timeout(Duration::from_secs(1))?;
            let busy = c.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get::<_, i64>(0));
            c.busy_timeout(crate::PATIENCE)?;
            if busy? != 0 {
                return Ok(false);
            }
        } else {
            let view = self.view()?;
            let holds = view.segments.iter().find(|s| (s.first..=s.last).contains(&due));
            if let Some(s) = holds.filter(|s| !s.segment.find(due).is_empty()) {
                self.replace(c, std::slice::from_ref(s))?;
                return Ok(true);
            }
        }
        c.execute("DELETE FROM purge WHERE seq = ?", [due])?;
        Ok(true)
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
                let row = Row::read(r)?;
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
            // Another process may have done the same.
            let there =
                "SELECT count(*) FROM pending JOIN log USING (seq) WHERE pending.seq <= ? AND ended IS NULL";
            let same = t.query_row(there, [last], |r| r.get::<_, usize>(0))? == rows.len();
            Ok(same && t.execute("DELETE FROM pending WHERE seq <= ?", [last])? > 0)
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
                self.rebuild(&s.file)?;
                return Ok(true);
            }
            passages
                .extend((0..s.segment.len()).filter(|&i| !s.gone.contains(i)).map(|i| s.segment.passage(i)));
        }
        let done = self.enter(c, &passages, first, last, ended_then, |t| {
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
        })?;
        if done {
            old.iter().for_each(|s| remove(&self.folder.join("index").join(&s.file)));
        }
        Ok(done)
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
        let index = self.folder.join("index");
        let mut name = [0u8; 12];
        getrandom::fill(&mut name).expect("the system gives random numbers");
        let file: String = name.iter().map(|b| format!("{b:02x}")).collect::<String>() + ".seg";
        let path = index.join(&file);
        if !passages.is_empty() {
            let part = path.with_extension("part");
            let mut f = File::create(&part)?;
            f.write_all(&Segment::build(passages, self.codes.vocabulary, self.codes.model))?;
            f.sync_all()?;
            fs::rename(&part, &path)?;
            sync_folder(&index)?;
        }
        let entered = || -> Result<bool> {
            let t = c.transaction_with_behavior(Immediate)?;
            self.same_codes(&t)?;
            if ended(&t)? != ended_then || !check(&t)? {
                return Ok(false);
            }
            if !passages.is_empty() {
                t.execute("INSERT INTO segment VALUES (?, ?, ?)", params![file, first, last])?;
            }
            t.commit()?;
            Ok(true)
        };
        let entered = entered();
        if !matches!(entered, Ok(true)) {
            remove(&path);
        }
        entered
    }

    /// Takes a segment out and has its entries read again.
    pub(crate) fn rebuild(&self, file: &str) -> Result<()> {
        let mut c = self.writer();
        let t = c.transaction_with_behavior(Immediate)?;
        t.execute(
            "INSERT OR IGNORE INTO todo SELECT seq FROM log JOIN segment ON seq BETWEEN first AND last
             WHERE file = ? AND text IS NOT NULL AND ended IS NULL",
            [file],
        )?;
        t.execute("DELETE FROM segment WHERE file = ?", [file])?;
        t.commit()?;
        remove(&self.folder.join("index").join(file));
        Ok(())
    }

    /// Reads every segment in full, and has the damaged ones made again. Returns how many were.
    pub fn check(&self) -> Result<usize> {
        let mut bad = 0;
        for s in &self.view()?.segments {
            // The file, not the open copy, which may be from before the damage.
            let sound = open_segment(&self.folder.join("index").join(&s.file))?.and_then(|s| s.check());
            if sound.is_err() && self.view()?.segments.iter().any(|now| now.file == s.file) {
                self.rebuild(&s.file)?;
                bad += 1;
            }
        }
        Ok(bad)
    }

    /// Makes the index this process's own: if its codes were made another way, all are made again.
    pub(crate) fn adopt(&self) -> Result<()> {
        let mut c = self.writer();
        let t = c.transaction_with_behavior(Immediate)?;
        match made(&t)? {
            Some((version, _)) if version > self.codes.version => return Err(Error::Newer),
            Some(m) if m == (self.codes.version, self.codes.model) => {}
            _ => {
                t.execute_batch(
                    "INSERT OR IGNORE INTO todo SELECT seq FROM log WHERE text IS NOT NULL AND ended IS NULL;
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

    /// Removes files that a process left behind when it was killed.
    pub(crate) fn sweep(&self) -> Result<()> {
        const OLD: Duration = Duration::from_secs(3600);
        for f in fs::read_dir(self.folder.join("index"))? {
            let f = f?;
            let name = f.file_name().to_string_lossy().into_owned();
            let ours = name.ends_with(".seg") || name.ends_with(".part");
            // Another process may be about to enter a new one.
            let age = f
                .metadata()
                .and_then(|m| m.modified())
                .ok()
                .and_then(|m| SystemTime::now().duration_since(m).ok());
            if ours && age.is_some_and(|a| a > OLD) {
                let used =
                    self.writer().prepare_cached("SELECT 1 FROM segment WHERE file = ?")?.exists([&name])?;
                if !used {
                    remove(&f.path());
                }
            }
        }
        Ok(())
    }
}

/// A file that cannot be removed now, because a program on Windows has it open, is swept up later.
fn remove(path: &Path) {
    let _ = fs::remove_file(path);
}

/// So that the new name survives a power cut. Windows has no need of it, and no way to do it.
fn sync_folder(folder: &Path) -> Result<()> {
    if cfg!(unix) {
        File::open(folder)?.sync_all()?;
    }
    Ok(())
}
