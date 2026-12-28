//! The log: what was saved, by whom and when.

use crate::{Error, Result, Store};
use rusqlite::{
    Connection, OptionalExtension, Row, Transaction,
    TransactionBehavior::Immediate,
    params,
    types::{Assign, FromSql, FromSqlResult, ToSql, ValueRef},
};
use std::{
    fmt,
    path::Path,
    str::FromStr,
    time::{SystemTime, UNIX_EPOCH},
};

const APPLICATION: i32 = i32::from_be_bytes(*b"WAX2");
const VERSION: i32 = 1;
/// The longest text of one memory, in bytes: a long book.
const LONGEST: usize = 16 << 20;

const SCHEMA: &str = "
-- What was said or done, in the order it reached this store. Rows are never removed.
CREATE TABLE log (
  seq     INTEGER PRIMARY KEY,
  id      BLOB NOT NULL UNIQUE,     -- the same in every copy of the store
  origin  INTEGER NOT NULL REFERENCES origin,
  n       INTEGER NOT NULL,         -- counts what each origin added, without gaps
  kind    INTEGER NOT NULL,         -- 0 said, 1 a correction of target, 2 target is to be forgotten
  target  BLOB,
  shelf   INTEGER NOT NULL REFERENCES shelf,
  at      INTEGER NOT NULL,         -- when it was said, in milliseconds since 1970
  saved   INTEGER NOT NULL,         -- when it was saved
  key     TEXT UNIQUE,              -- the caller's own name for it, so that nothing is saved twice
  meta    TEXT,                     -- the caller's own notes, as JSON
  text    TEXT,                     -- gone once forgotten
  ended   INTEGER                   -- the seq of what replaced it or had it forgotten
);
CREATE UNIQUE INDEX log_origin ON log (origin, n);
CREATE INDEX log_ended ON log (ended) WHERE ended IS NOT NULL;
CREATE INDEX log_shelf ON log (shelf, seq);
CREATE INDEX log_at ON log (at);
CREATE INDEX log_target ON log (target) WHERE target IS NOT NULL;

-- The copies of this store that things were saved in. The first is this one.
CREATE TABLE origin (origin INTEGER PRIMARY KEY, id BLOB NOT NULL UNIQUE);

-- Where things belong: a space, such as a project; a thread, such as one conversation; and who.
CREATE TABLE shelf (
  shelf  INTEGER PRIMARY KEY,
  space  TEXT NOT NULL,
  thread TEXT NOT NULL,
  who    INTEGER NOT NULL,          -- 0 the user, 1 an agent, 2 a tool, 3 a document
  UNIQUE (space, thread, who)
);

-- Everything below is made from the log and can be made again.

-- Not yet read by the model.
CREATE TABLE todo (seq INTEGER PRIMARY KEY);
-- Read, but not yet in a segment.
CREATE TABLE pending (
  row    INTEGER PRIMARY KEY AUTOINCREMENT,
  seq    INTEGER NOT NULL,
  start  INTEGER NOT NULL,
  end    INTEGER NOT NULL,
  vector BLOB NOT NULL,
  pieces BLOB NOT NULL,
  codes  BLOB NOT NULL
);
CREATE INDEX pending_seq ON pending (seq);
CREATE TABLE segment (
  file  TEXT PRIMARY KEY,
  first INTEGER NOT NULL,           -- the entries it covers; no two segments overlap
  last  INTEGER NOT NULL
);
-- Forgotten, but perhaps still in a segment. 0 stands for SQLite's own journal.
CREATE TABLE purge (seq INTEGER PRIMARY KEY);
-- What made the codes in pending and in the segments.
CREATE TABLE made (version INTEGER NOT NULL, model INTEGER NOT NULL);
";

/// Names a memory. It is the same in every copy of a store. The first part is the time, so ids sort
/// by age. This is a version 7 UUID.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Id(pub [u8; 16]);

impl Id {
    fn new(now: i64) -> Self {
        let mut b = [0u8; 16];
        getrandom::fill(&mut b[6..]).expect("the system gives random numbers");
        b[..6].copy_from_slice(&now.to_be_bytes()[2..]);
        b[6] = b[6] & 0x0F | 0x70;
        b[8] = b[8] & 0x3F | 0x80;
        Self(b)
    }
}
impl fmt::Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (i, b) in self.0.iter().enumerate() {
            if matches!(i, 4 | 6 | 8 | 10) {
                f.write_str("-")?;
            }
            write!(f, "{b:02x}")?;
        }
        Ok(())
    }
}
impl fmt::Debug for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}
impl FromStr for Id {
    type Err = Error;
    fn from_str(s: &str) -> Result<Self> {
        let hex: Vec<u8> =
            s.bytes().filter(|&b| b != b'-').map(|b| (b as char).to_digit(16).unwrap_or(16) as u8).collect();
        let mut id = [0; 16];
        if hex.len() != 32 || hex.contains(&16) {
            return Err(Error::Invalid("that is not the id of a memory"));
        }
        id.iter_mut().zip(hex.as_chunks::<2>().0).for_each(|(b, h)| *b = h[0] << 4 | h[1]);
        Ok(Self(id))
    }
}
impl ToSql for Id {
    fn to_sql(&self, a: Assign) -> rusqlite::Result<()> {
        self.0.to_sql(a)
    }
}
impl FromSql for Id {
    fn column_result(v: ValueRef<'_>) -> FromSqlResult<Self> {
        FromSql::column_result(v).map(Id)
    }
}

/// Who a text comes from. Only the user's own words can become standing instructions.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Who {
    #[default]
    User = 0,
    Agent = 1,
    Tool = 2,
    Document = 3,
}
impl Who {
    fn from_number(n: i64) -> Self {
        match n {
            0 => Self::User,
            1 => Self::Agent,
            2 => Self::Tool,
            _ => Self::Document,
        }
    }
}

/// Something to save.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct New {
    pub text: String,
    pub who: Who,
    /// What it belongs to, such as a project. Empty means nothing in particular.
    pub space: String,
    /// The conversation it is part of.
    pub thread: String,
    /// When it was said, in milliseconds since 1970. `None` means now.
    pub at: Option<i64>,
    /// Your own name for it. Saving again with the same key does nothing, even once it is forgotten.
    pub key: Option<String>,
    /// Your own notes, as JSON. Wax gives them back and never looks inside.
    pub meta: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    /// Its place in this copy of the store.
    pub seq: u64,
    pub id: Id,
    /// `None` once it is forgotten.
    pub text: Option<String>,
    pub who: Who,
    pub space: String,
    pub thread: String,
    pub at: i64,
    pub saved: i64,
    pub key: Option<String>,
    pub meta: Option<String>,
    /// What this corrects.
    pub replaces: Option<Id>,
    /// False once it is replaced or forgotten.
    pub current: bool,
}

/// What forgetting did.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Forgotten {
    /// What was erased: what was asked for, and the older versions it had replaced.
    pub ids: Vec<Id>,
    /// Whether every copy that Wax had made of the text is gone too. If not, another program was
    /// using the store, and it happens later by itself.
    pub complete: bool,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Stats {
    /// Memories that can be found, and all that were ever saved.
    pub current: u64,
    pub ever: u64,
    pub spaces: u64,
    /// Memories the model has not read yet. They are not found until it has.
    pub unread: u64,
    pub segments: u64,
    pub log_bytes: u64,
    pub index_bytes: u64,
}

/// Which entries to list.
#[derive(Clone, Copy, Debug, Default)]
pub struct Page<'a> {
    pub space: Option<&'a str>,
    /// Only those before this place in the log.
    pub before: Option<u64>,
    /// Include what was replaced or forgotten.
    pub ended: bool,
    pub most: usize,
}

const ENTRY: &str = "SELECT log.seq, id, text, who, space, thread, at, saved, key, meta, kind, target, ended
  FROM log JOIN shelf USING (shelf)";

fn entry(r: &Row) -> rusqlite::Result<Entry> {
    Ok(Entry {
        seq: r.get(0)?,
        id: r.get(1)?,
        text: r.get(2)?,
        who: Who::from_number(r.get(3)?),
        space: r.get(4)?,
        thread: r.get(5)?,
        at: r.get(6)?,
        saved: r.get(7)?,
        key: r.get(8)?,
        meta: r.get(9)?,
        replaces: if r.get::<_, i64>(10)? == 1 { r.get(11)? } else { None },
        current: r.get::<_, Option<i64>>(12)?.is_none(),
    })
}

fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64)
}

/// Makes the tables in a new file, or checks that an old one is ours.
pub(crate) fn prepare(c: &mut Connection, folder: &Path) -> Result<()> {
    let number = |c: &Connection, name: &str| c.pragma_query_value(None, name, |r| r.get::<_, i32>(0));
    c.pragma_update(None, "journal_mode", "WAL")?;
    // Another process may be making the same store at this moment, so look again under the lock.
    let t = c.transaction_with_behavior(Immediate)?;
    let (app, version) = (number(&t, "application_id")?, number(&t, "user_version")?);
    let tables: i64 = t.query_row("SELECT count(*) FROM sqlite_schema", [], |r| r.get(0))?;
    match (app, version) {
        (0, 0) if tables == 0 => {
            t.execute_batch(SCHEMA)?;
            t.execute("INSERT INTO origin VALUES (1, ?)", [Id::new(now())])?;
            t.pragma_update(None, "application_id", APPLICATION)?;
            t.pragma_update(None, "user_version", VERSION)?;
        }
        (APPLICATION, VERSION) => {}
        (APPLICATION, v) if v > VERSION => return Err(Error::Newer),
        _ => return Err(Error::NotAStore(folder.into())),
    }
    Ok(t.commit()?)
}

struct Record<'a> {
    kind: i64,
    target: Option<Id>,
    shelf: i64,
    at: i64,
    key: Option<&'a str>,
    meta: Option<&'a str>,
    text: Option<&'a str>,
}

fn write(t: &Transaction, now: i64, r: Record) -> Result<(u64, Id)> {
    let id = Id::new(now);
    t.prepare_cached(
        "INSERT INTO log (id, origin, n, kind, target, shelf, at, saved, key, meta, text)
         VALUES (?1, 1, (SELECT ifnull(max(n), 0) + 1 FROM log WHERE origin = 1), ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
    )?
    .execute(params![id, r.kind, r.target, r.shelf, r.at, now, r.key, r.meta, r.text])?;
    let seq = t.last_insert_rowid() as u64;
    if r.text.is_some() {
        t.prepare_cached("INSERT INTO todo VALUES (?)")?.execute([seq])?;
    }
    Ok((seq, id))
}

fn shelf(t: &Transaction, space: &str, thread: &str, who: Who) -> Result<i64> {
    let key = params![space, thread, who as i64];
    let mut find = t.prepare_cached("SELECT shelf FROM shelf WHERE space = ? AND thread = ? AND who = ?")?;
    if let Some(s) = find.query_row(key, |r| r.get(0)).optional()? {
        return Ok(s);
    }
    t.prepare_cached("INSERT INTO shelf (space, thread, who) VALUES (?, ?, ?)")?.execute(key)?;
    Ok(t.last_insert_rowid())
}

fn sound(text: &str) -> Result<()> {
    match text {
        _ if text.trim().is_empty() => Err(Error::Invalid("there is no text to save")),
        _ if text.len() > LONGEST => Err(Error::Invalid("the text is longer than 16 MB; save it in parts")),
        _ => Ok(()),
    }
}

impl Store {
    /// Adds to the log, all or nothing. Once this returns, it is on disk. Gives back the id of
    /// each, in order: the old one, for a key that was saved before.
    pub fn save(&self, all: &[New]) -> Result<Vec<Id>> {
        all.iter().try_for_each(|n| sound(&n.text))?;
        let mut c = self.writer();
        let t = c.transaction_with_behavior(Immediate)?;
        let now = now();
        let mut ids = Vec::with_capacity(all.len());
        for n in all {
            if let Some(key) = &n.key {
                let mut old = t.prepare_cached("SELECT id FROM log WHERE key = ?")?;
                if let Some(id) = old.query_row([key], |r| r.get(0)).optional()? {
                    ids.push(id);
                    continue;
                }
            }
            let shelf = shelf(&t, &n.space, &n.thread, n.who)?;
            let (key, meta) = (n.key.as_deref(), n.meta.as_deref());
            let r = Record {
                kind: 0,
                target: None,
                shelf,
                at: n.at.unwrap_or(now),
                key,
                meta,
                text: Some(&n.text),
            };
            ids.push(write(&t, now, r)?.1);
        }
        t.commit()?;
        Ok(ids)
    }

    /// Replaces the text of a memory. The old one stays in the log, but is no longer found.
    pub fn correct(&self, id: Id, text: &str, who: Who) -> Result<Id> {
        sound(text)?;
        let mut c = self.writer();
        let t = c.transaction_with_behavior(Immediate)?;
        let find = "SELECT seq, space, thread, meta FROM log JOIN shelf USING (shelf)
                    WHERE id = ? AND text IS NOT NULL AND ended IS NULL";
        let old = t.query_row(find, [id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))).optional()?;
        let (seq, space, thread, meta): (u64, String, String, Option<String>) =
            old.ok_or(Error::NotFound(id))?;
        let (now, shelf) = (now(), shelf(&t, &space, &thread, who)?);
        let r = Record {
            kind: 1,
            target: Some(id),
            shelf,
            at: now,
            key: None,
            meta: meta.as_deref(),
            text: Some(text),
        };
        let (new, new_id) = write(&t, now, r)?;
        t.execute("UPDATE log SET ended = ? WHERE seq = ?", [new, seq])?;
        t.execute("DELETE FROM todo WHERE seq = ?", [seq])?;
        t.commit()?;
        Ok(new_id)
    }

    /// Erases memories, and every older version of them, for good. All or nothing.
    pub fn forget(&self, ids: &[Id]) -> Result<Forgotten> {
        let mut erased = Vec::new();
        {
            let mut c = self.writer();
            let t = c.transaction_with_behavior(Immediate)?;
            let now = now();
            for &id in ids {
                let mut next = Some(id);
                while let Some(id) = next {
                    let find = "SELECT seq, shelf, kind, target FROM log WHERE id = ? AND text IS NOT NULL";
                    let row = |r: &Row| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?));
                    let found: Option<(u64, i64, i64, Option<Id>)> =
                        t.prepare_cached(find)?.query_row([id], row).optional()?;
                    let Some((seq, shelf, kind, target)) = found else { break };
                    let r = Record {
                        kind: 2,
                        target: Some(id),
                        shelf,
                        at: now,
                        key: None,
                        meta: None,
                        text: None,
                    };
                    let (by, _) = write(&t, now, r)?;
                    t.prepare_cached("UPDATE log SET text = NULL, meta = NULL, ended = ? WHERE seq = ?")?
                        .execute([by, seq])?;
                    for clear in ["DELETE FROM todo WHERE seq = ?", "DELETE FROM pending WHERE seq = ?"] {
                        t.prepare_cached(clear)?.execute([seq])?;
                    }
                    t.prepare_cached("INSERT OR IGNORE INTO purge VALUES (?)")?.execute([seq])?;
                    erased.push(id);
                    next = target.filter(|_| kind == 1);
                }
                // Forgetting something twice is fine, but forgetting what never was is a mistake.
                let known = "SELECT 1 FROM log WHERE id = ? AND kind < 2";
                if next == Some(id) && !t.prepare_cached(known)?.exists([id])? {
                    return Err(Error::NotFound(id));
                }
            }
            if !erased.is_empty() {
                t.execute("INSERT OR IGNORE INTO purge VALUES (0)", [])?;
            }
            t.commit()?;
        }
        let complete = self.purge()?;
        Ok(Forgotten { ids: erased, complete })
    }

    pub fn entry(&self, id: Id) -> Result<Option<Entry>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(&format!("{ENTRY} WHERE id = ? AND kind < 2"))?;
        Ok(q.query_row([id], entry).optional()?)
    }

    /// The entries at these places in the log, in the order asked for. Leaves out any that are not
    /// there or were forgotten.
    pub fn entries(&self, seqs: &[u64]) -> Result<Vec<Entry>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(&format!("{ENTRY} WHERE log.seq = ? AND text IS NOT NULL"))?;
        let found: rusqlite::Result<Vec<_>> =
            seqs.iter().map(|&s| q.query_row([s], entry).optional()).collect();
        Ok(found?.into_iter().flatten().collect())
    }

    /// Every version of a memory, the oldest first.
    pub fn history(&self, id: Id) -> Result<Vec<Entry>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(&format!(
            "WITH RECURSIVE
               older(id) AS (SELECT ?1 UNION SELECT target FROM log JOIN older USING (id) WHERE kind = 1),
               newer(id) AS (SELECT ?1 UNION SELECT log.id FROM log JOIN newer ON target = newer.id WHERE kind = 1)
             {ENTRY} WHERE id IN (SELECT id FROM older UNION SELECT id FROM newer) ORDER BY log.seq"
        ))?;
        Ok(q.query_map([id], entry)?.collect::<rusqlite::Result<_>>()?)
    }

    /// The newest entries first.
    pub fn list(&self, p: Page) -> Result<Vec<Entry>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(&format!(
            "{ENTRY} WHERE kind < 2 AND log.seq < ?1 AND (?2 OR ended IS NULL) AND (?3 IS NULL OR space = ?3)
             ORDER BY log.seq DESC LIMIT ?4"
        ))?;
        let before = p.before.map_or(i64::MAX, |b| b.min(i64::MAX as u64) as i64);
        let rows = q.query_map(params![before, p.ended, p.space, p.most as i64], entry)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// The spaces in use and how many memories each holds, the largest first.
    pub fn spaces(&self) -> Result<Vec<(String, u64)>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT space, count(*) FROM log JOIN shelf USING (shelf) WHERE ended IS NULL AND kind < 2
             GROUP BY space ORDER BY 2 DESC, 1",
        )?;
        let rows = q.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn stats(&self) -> Result<Stats> {
        let r = self.reader();
        let s = r.db.query_row(
            "SELECT (SELECT count(*) FROM log WHERE kind < 2 AND ended IS NULL),
                    (SELECT count(*) FROM log WHERE kind < 2),
                    (SELECT count(DISTINCT space) FROM shelf),
                    (SELECT count(*) FROM todo),
                    (SELECT count(*) FROM segment)",
            [],
            |r| {
                Ok(Stats {
                    current: r.get(0)?,
                    ever: r.get(1)?,
                    spaces: r.get(2)?,
                    unread: r.get(3)?,
                    segments: r.get(4)?,
                    ..Stats::default()
                })
            },
        )?;
        let size = |folder: &Path, of: &dyn Fn(&str) -> bool| -> Result<u64> {
            let mut n = 0;
            for f in std::fs::read_dir(folder)? {
                let f = f?;
                if of(&f.file_name().to_string_lossy()) {
                    // It may have been removed since.
                    n += f.metadata().map_or(0, |m| m.len());
                }
            }
            Ok(n)
        };
        let log_bytes = size(&self.folder, &|n| n.starts_with("log.db"))?;
        Ok(Stats { log_bytes, index_bytes: size(&self.folder.join("index"), &|_| true)?, ..s })
    }
}
