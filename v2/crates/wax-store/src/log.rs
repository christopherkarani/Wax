//! The log: what was saved, by whom and when.

use crate::{Error, Result, Store, begin, notes};
use rusqlite::{
    Connection, ErrorCode, OptionalExtension, Row, Transaction, params,
    types::{Assign, FromSql, FromSqlResult, ToSql, ValueRef},
};
use std::{
    cmp::Reverse,
    collections::{HashMap, HashSet},
    fmt,
    ops::Range,
    path::Path,
    str::FromStr,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use wax_core::rules;

const APPLICATION: i32 = i32::from_be_bytes(*b"WAX2");
const VERSION: i32 = 10;
/// How many entries to look through for rules at once. This takes about a tenth of a second.
const LOOK: i64 = 10_000;
/// The longest text of one memory, in bytes: a long book.
pub const LONGEST: usize = 16 << 20;
/// The longest text that others can suggest as a rule, in bytes. The user should read all of it.
pub const LONGEST_SUGGESTION: usize = 1000;

const SCHEMA: &str = "
-- What was said or done, in the order it reached this store. Rows are never removed.
CREATE TABLE log (
  seq     INTEGER PRIMARY KEY,
  id      BLOB NOT NULL UNIQUE,     -- the same in every copy of the store
  origin  INTEGER NOT NULL REFERENCES origin,
  n       INTEGER NOT NULL,         -- counts what each origin added, without gaps
  kind    INTEGER NOT NULL,         -- 0 said, 1 a correction of target, 2 target is to be forgotten,
                                    -- 3 meta says whether target is a rule: the user decides
                                    -- that, and others may suggest it
  target  BLOB,
  shelf   INTEGER NOT NULL REFERENCES shelf,
  at      INTEGER NOT NULL,         -- when it was said, in milliseconds since 1970
  saved   INTEGER NOT NULL,         -- when it was saved
  key     TEXT,                     -- the caller's own name for it, so that nothing is saved twice
  meta    TEXT,                     -- the caller's own notes, as JSON
  text    TEXT,                     -- gone once forgotten
  ended   INTEGER,                  -- the seq of what replaced it or had it forgotten
  until   INTEGER                   -- when it is to be forgotten by itself
);
CREATE UNIQUE INDEX log_origin ON log (origin, n);
CREATE INDEX log_ended ON log (ended) WHERE ended IS NOT NULL;
CREATE INDEX log_shelf ON log (shelf, seq);
CREATE INDEX log_at ON log (at);
CREATE INDEX log_target ON log (target) WHERE target IS NOT NULL;
CREATE INDEX log_until ON log (until) WHERE until IS NOT NULL AND text IS NOT NULL;
CREATE INDEX log_marks ON log (seq) WHERE kind = 3;
-- Not unique, because two copies of a store may each have saved it before they are merged.
CREATE INDEX log_key ON log (key) WHERE key IS NOT NULL;

-- The copies of this store that things were saved in.
CREATE TABLE origin (
  origin INTEGER PRIMARY KEY,
  id     BLOB NOT NULL UNIQUE,
  file   TEXT                       -- tells this copy's own file from a copy of it
);

-- Where things belong: a space, such as a project; a thread, such as one conversation; and who.
CREATE TABLE shelf (
  shelf  INTEGER PRIMARY KEY,
  space  TEXT NOT NULL,
  thread TEXT NOT NULL,
  who    INTEGER NOT NULL,          -- 0 the user, 1 an agent, 2 a tool, 3 a document, 5 a note about what was said
  ever    INTEGER NOT NULL DEFAULT 0, -- how many entries were saved on it
  current INTEGER NOT NULL DEFAULT 0, -- and how many can still be found
  UNIQUE (space, thread, who)
);
CREATE TRIGGER entry_saved AFTER INSERT ON log WHEN new.kind < 2 BEGIN
  UPDATE shelf SET ever = ever + 1, current = current + (new.ended IS NULL) WHERE shelf = new.shelf;
END;
CREATE TRIGGER entry_ended AFTER UPDATE OF ended ON log WHEN old.ended IS NULL AND new.ended IS NOT NULL BEGIN
  UPDATE shelf SET current = current - 1 WHERE shelf = new.shelf;
END;

-- Everything below is made from the log and can be made again.

-- Not yet read by the model, or only as many passages as it says here.
CREATE TABLE todo (seq INTEGER PRIMARY KEY, passages INTEGER NOT NULL DEFAULT 0);
-- Read, but not yet in a segment.
CREATE TABLE pending (
  row    INTEGER PRIMARY KEY AUTOINCREMENT,
  seq    INTEGER NOT NULL,
  start  INTEGER NOT NULL,
  end    INTEGER NOT NULL,
  vector BLOB NOT NULL,
  pieces BLOB NOT NULL,
  coded  BLOB NOT NULL,             -- which of the pieces have a code
  codes  BLOB NOT NULL
);
CREATE INDEX pending_seq ON pending (seq);
CREATE TABLE segment (
  file  TEXT PRIMARY KEY,
  first INTEGER NOT NULL,           -- the entries it covers; no two segments overlap
  last  INTEGER NOT NULL
);
-- Forgotten, but perhaps still in a segment. A number below 0 means that something forgotten may
-- still be in SQLite's own journal or in a file that is no longer in use.
CREATE TABLE purge (seq INTEGER PRIMARY KEY);
-- What made the codes in pending and in the segments.
CREATE TABLE made (version INTEGER NOT NULL, model INTEGER NOT NULL);
-- The parts of what the user said that ask for something from now on, in bytes.
CREATE TABLE rule (
  seq   INTEGER NOT NULL,
  start INTEGER NOT NULL,
  end   INTEGER NOT NULL,
  PRIMARY KEY (seq, start)
) WITHOUT ROWID;
-- What found them, and up to which entry it has looked.
CREATE TABLE finder (version INTEGER NOT NULL, seen INTEGER NOT NULL);

-- The folder through which this store and its other copies are kept the same, if there is one.
CREATE TABLE shared (
  place TEXT NOT NULL,
  id    BLOB NOT NULL,              -- the same for every copy
  code  BLOB NOT NULL,              -- what it takes to read the files in it
  name  TEXT NOT NULL,              -- what the user calls this device
  server TEXT                       -- the address of a Wax server that has the same files as the place
);
-- Memories that came from another copy without their text, and nobody here has heard yet who forgot them.
CREATE TABLE shared_doubt (seq INTEGER PRIMARY KEY, id BLOB NOT NULL UNIQUE);
-- The files that were the same there and here, and what tells them from others with their names.
CREATE TABLE server_file (
  name TEXT PRIMARY KEY,
  mark TEXT NOT NULL,
  gone TEXT                         -- if it was deleted here, the names of the files that have what was in it, as JSON
) WITHOUT ROWID;
-- The servers that have yet to hear that this copy does not share through them any more.
CREATE TABLE server_left (
  place   TEXT PRIMARY KEY,
  address TEXT NOT NULL,
  key     TEXT,
  token   TEXT NOT NULL,
  files   TEXT NOT NULL,            -- in which this copy said what it has, as JSON
  at      INTEGER NOT NULL
) WITHOUT ROWID;
-- The files in it that this copy has merged, and which entries of the log each holds.
CREATE TABLE shared_file (
  file  BLOB PRIMARY KEY,
  size  INTEGER NOT NULL,
  own   INTEGER NOT NULL            -- written by this copy
) WITHOUT ROWID;
CREATE TABLE shared_lines (
  file  BLOB NOT NULL REFERENCES shared_file ON DELETE CASCADE,
  first INTEGER NOT NULL,           -- from this `seq` to the other
  last  INTEGER NOT NULL,
  PRIMARY KEY (file, first)
) WITHOUT ROWID;
-- Forgotten, but its text may still be in one of those files.
CREATE TABLE shared_text (seq INTEGER PRIMARY KEY);
";
/// What stores of each version, from 1 on, did not have before the next.
const SINCE: [&str; VERSION as usize - 1] = [
    "ALTER TABLE log ADD COLUMN until INTEGER;
     CREATE INDEX log_until ON log (until) WHERE until IS NOT NULL AND text IS NOT NULL;",
    "CREATE TABLE rule (seq INTEGER NOT NULL, start INTEGER NOT NULL, end INTEGER NOT NULL,
       PRIMARY KEY (seq, start)) WITHOUT ROWID;
     CREATE TABLE finder (version INTEGER NOT NULL, seen INTEGER NOT NULL);",
    "CREATE INDEX log_marks ON log (seq) WHERE kind = 3;",
    // The codes are of an earlier version too, so all that was in here is made again.
    "DROP TABLE pending;
     CREATE TABLE pending (row INTEGER PRIMARY KEY AUTOINCREMENT, seq INTEGER NOT NULL,
       start INTEGER NOT NULL, end INTEGER NOT NULL, vector BLOB NOT NULL, pieces BLOB NOT NULL,
       coded BLOB NOT NULL, codes BLOB NOT NULL);
     CREATE INDEX pending_seq ON pending (seq);",
    "CREATE TABLE shared (place TEXT NOT NULL, id BLOB NOT NULL, code BLOB NOT NULL, name TEXT NOT NULL);
     CREATE TABLE shared_file (file BLOB PRIMARY KEY, size INTEGER NOT NULL, own INTEGER NOT NULL) WITHOUT ROWID;
     CREATE TABLE shared_lines (file BLOB NOT NULL REFERENCES shared_file ON DELETE CASCADE,
       origin INTEGER NOT NULL REFERENCES origin, first INTEGER NOT NULL, last INTEGER NOT NULL,
       PRIMARY KEY (file, origin, first)) WITHOUT ROWID;
     CREATE INDEX shared_origin ON shared_lines (origin, last);
     CREATE TABLE shared_text (seq INTEGER PRIMARY KEY);",
    // What the shared files hold was noted in another way, so they are all read again.
    "DROP TABLE shared_lines;
     DELETE FROM shared_file;
     CREATE TABLE shared_lines (file BLOB NOT NULL REFERENCES shared_file ON DELETE CASCADE,
       first INTEGER NOT NULL, last INTEGER NOT NULL, PRIMARY KEY (file, first)) WITHOUT ROWID;",
    "ALTER TABLE shared ADD COLUMN server TEXT;
     CREATE TABLE server_file (name TEXT PRIMARY KEY, mark TEXT NOT NULL) WITHOUT ROWID;",
    "CREATE TABLE shared_doubt (seq INTEGER PRIMARY KEY, id BLOB NOT NULL UNIQUE);
     ALTER TABLE server_file ADD COLUMN gone TEXT;
     CREATE TABLE server_left (place TEXT PRIMARY KEY, address TEXT NOT NULL, key TEXT, token TEXT NOT NULL,
       files TEXT NOT NULL, at INTEGER NOT NULL) WITHOUT ROWID;",
    notes::SCHEMA,
];

/// Names a memory. It is the same in every copy of a store. The first part is the time, so ids sort
/// by age. This is a version 7 UUID.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Id(pub [u8; 16]);

impl Id {
    pub(crate) fn new(now: i64) -> Self {
        let mut b = [0u8; 16];
        getrandom::fill(&mut b[6..]).expect("the system gives random numbers");
        b[..6].copy_from_slice(&now.to_be_bytes()[2..]);
        b[6] = b[6] & 0x0F | 0x70;
        b[8] = b[8] & 0x3F | 0x80;
        Self(b)
    }
    /// A new one that comes after another, even if a clock is wrong.
    pub(crate) fn after(now: i64, before: Option<Self>) -> Self {
        Self::new(before.map_or(now, |b| now.max(b.time() + 1)))
    }
    /// When it was made, in milliseconds since 1970.
    pub(crate) fn time(&self) -> i64 {
        self.0[..6].iter().fold(0, |t, &b| t << 8 | b as i64)
    }
    /// Another id for something that has to do with this one, always the same. It is of the same time and kind, but
    /// whoever may choose this one, and `what`, still cannot have a certain id come out.
    pub fn mixed_with(&self, what: &str) -> Self {
        let (mut id, new) = (*self, wax_seal::digest(what, &self.0));
        (id.0[6], id.0[8]) = (id.0[6] & 0xF0 | new[6] & 0x0F, id.0[8] & 0xC0 | new[8] & 0x3F);
        id.0[7] = new[7];
        id.0[9..].copy_from_slice(&new[9..16]);
        id
    }
    /// Whether it is from before the year 6000 or so. Then there is room for later ones.
    pub(crate) fn is_sound(&self) -> bool {
        self.0[0] < 0x80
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
    /// Somebody else in a team, in their own words. Wax says this of what comes from a team's store. In
    /// that store, whoever saves something is the user.
    Member = 4,
    /// A language model that wrote down what a conversation came to, see [`Store::next_stretch`].
    Note = 5,
}
impl Who {
    pub(crate) fn from_number(n: i64) -> Self {
        match n {
            0 => Self::User,
            1 => Self::Agent,
            2 => Self::Tool,
            5 => Self::Note,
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
    /// When it is over, in milliseconds since 1970. From then on it is not found any more, and
    /// soon after it is erased for good. `None` means never.
    pub until: Option<i64>,
    /// The user says that all of it is a rule. If somebody else says so, it is a
    /// [suggestion](Store::suggestions).
    pub rule: bool,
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
    /// When it is over and forgotten by itself.
    pub until: Option<i64>,
    /// The team whose memory it is, unless it is the user's own, and who of them saved it.
    pub team: Option<String>,
    pub by: Option<String>,
}

/// Something that the user asked for from now on.
#[derive(Clone, Debug, PartialEq)]
pub struct Rule {
    pub entry: Entry,
    /// The parts of its text that say so, in bytes.
    pub parts: Vec<Range<usize>>,
    /// The user said that it is one. Otherwise, it only sounds like one.
    pub marked: bool,
}

/// What came of saving.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Saved {
    /// Of each, in order: the old one, for a key that was saved before.
    pub ids: Vec<Id>,
    /// How many were not saved before.
    pub new: usize,
}

/// What forgetting did.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Forgotten {
    /// What was erased: every version of what was asked for, the newest first.
    pub ids: Vec<Id>,
    /// Whether every copy that Wax had made of the text is gone too. If not, another program was
    /// using the store, and it happens later by itself.
    pub complete: bool,
    /// How many notes were made from it, and so are erased too.
    pub notes: usize,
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

/// Where to look. An empty list, or `None`, does not limit anything.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Shelves {
    pub spaces: Vec<String>,
    pub who: Vec<Who>,
    pub thread: Option<String>,
    /// A conversation to leave out, such as the present one, which the agent has in front of it.
    pub not_thread: Option<String>,
}
impl Shelves {
    /// Whether they are where an entry is.
    pub fn have(&self, e: &Entry) -> bool {
        self.fits(&e.space, &e.thread, e.who)
    }
    fn fits(&self, space: &str, thread: &str, who: Who) -> bool {
        (self.spaces.is_empty() || self.spaces.iter().any(|s| s == space))
            && (self.who.is_empty() || self.who.contains(&who))
            && self.thread.as_deref().is_none_or(|t| t == thread)
            && self.not_thread.as_deref().is_none_or(|t| t != thread)
    }
}

/// A time as people write it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Moment {
    pub year: u32,
    /// From 1.
    pub month: u32,
    pub day: u32,
    /// From 0, which is Sunday.
    pub weekday: u32,
    pub hour: u32,
    pub minute: u32,
}

const ENTRY: &str = "SELECT log.seq, id, text, who, space, thread, at, saved, key, meta, kind, target, ended,
    until, ifnull(until <= unixepoch('subsec') * 1000, false)
  FROM log JOIN shelf USING (shelf)";

/// A conversation: its space and its thread.
type Talk = (String, String);

/// How far to go back through the log for the latest conversations, in lines.
const BACK: usize = 10_000;

/// The conversations that something was said in last, by going back through the log. `None` if that takes
/// longer than looking at each conversation, such as when none of them is recent.
fn latest_by_time(
    c: &Connection,
    look: &Shelves,
    time: &Range<i64>,
    most: usize,
) -> Result<Option<Vec<Talk>>> {
    if look.thread.is_some() {
        return Ok(None);
    }
    let all: usize = if look.spaces.is_empty() {
        c.prepare_cached("SELECT ifnull(max(shelf), 0) FROM shelf")?.query_row([], |r| r.get(0))?
    } else {
        let mut q = c.prepare_cached("SELECT count(*) FROM shelf WHERE space = ?")?;
        let counts = look.spaces.iter().map(|s| q.query_row([s], |r| r.get::<_, usize>(0)));
        counts.sum::<rusqlite::Result<_>>()?
    };
    let mut q = c.prepare_cached(&format!(
        "SELECT shelf, kind < 2 AND {CURRENT} FROM log WHERE at >= ? AND at < ? ORDER BY at DESC, seq DESC"
    ))?;
    let mut shelf = c.prepare_cached("SELECT space, thread, who FROM shelf WHERE shelf = ?")?;
    let mut seen = HashSet::new();
    let mut found: Vec<Talk> = Vec::new();
    let mut rows = q.query([time.start, time.end])?;
    for _ in 0..all.saturating_mul(4).min(BACK) {
        if found.len() >= most {
            return Ok(Some(found));
        }
        let Some(row) = rows.next()? else { return Ok(Some(found)) };
        let on: i64 = row.get(0)?;
        if row.get(1)? && seen.insert(on) {
            let of = |r: &Row| Ok(((r.get(0)?, r.get(1)?), Who::from_number(r.get(2)?)));
            let (talk, who): (Talk, Who) = shelf.query_row([on], of)?;
            if who != Who::Note && look.fits(&talk.0, &talk.1, who) && !found.contains(&talk) {
                found.push(talk);
            }
        }
    }
    Ok(None)
}

/// The same, by looking at what was saved last in each conversation.
fn latest_by_shelf(c: &Connection, look: &Shelves, time: &Range<i64>, most: usize) -> Result<Vec<Talk>> {
    let mut last = c.prepare_cached(&format!(
        "SELECT at, seq FROM log WHERE shelf = ?1 AND kind < 2 AND {CURRENT} AND at >= ?2 AND at < ?3
         ORDER BY seq DESC LIMIT 1"
    ))?;
    let mut found: HashMap<Talk, (i64, i64)> = HashMap::new();
    let mut add = |rows: &mut rusqlite::Rows| -> Result<()> {
        while let Some(row) = rows.next()? {
            let talk: Talk = (row.get(1)?, row.get(2)?);
            if look.fits(&talk.0, &talk.1, Who::from_number(row.get(3)?)) {
                let shelf: i64 = row.get(0)?;
                let place = |r: &Row| Ok((r.get(0)?, r.get(1)?));
                if let Some(last) = last.query_row(params![shelf, time.start, time.end], place).optional()? {
                    let known = found.entry(talk).or_insert(last);
                    *known = last.max(*known);
                }
            }
        }
        Ok(())
    };
    const ALL: &str = "SELECT shelf, space, thread, who FROM shelf
                       WHERE current > 0 AND who <> 5 AND (?1 IS NULL OR thread = ?1)";
    if look.spaces.is_empty() {
        add(&mut c.prepare_cached(ALL)?.query([&look.thread])?)?;
    }
    for space in &look.spaces {
        let one = format!("{ALL} AND space = ?2");
        add(&mut c.prepare_cached(&one)?.query(params![look.thread, space])?)?;
    }
    let mut found: Vec<_> = found.into_iter().collect();
    found.sort_unstable_by_key(|c| Reverse(c.1));
    found.truncate(most);
    Ok(found.into_iter().map(|c| c.0).collect())
}

/// Which of them can be found: those that were not replaced or forgotten, and are not over.
const CURRENT: &str = "ended IS NULL AND ifnull(until > unixepoch('subsec') * 1000, true)";
fn entry(r: &Row) -> rusqlite::Result<Entry> {
    // It may take a moment until it is really erased.
    let over: bool = r.get(14)?;
    Ok(Entry {
        seq: r.get(0)?,
        id: r.get(1)?,
        text: if over { None } else { r.get(2)? },
        who: Who::from_number(r.get(3)?),
        space: r.get(4)?,
        thread: r.get(5)?,
        at: r.get(6)?,
        saved: r.get(7)?,
        key: r.get(8)?,
        meta: if over { None } else { r.get(9)? },
        replaces: if r.get::<_, i64>(10)? == 1 { r.get(11)? } else { None },
        current: r.get::<_, Option<i64>>(12)?.is_none() && !over,
        until: r.get(13)?,
        team: None,
        by: None,
    })
}

pub(crate) fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64)
}

/// Whether a later version of Wax made or changed this store.
pub(crate) fn is_newer(c: &Connection) -> rusqlite::Result<bool> {
    let ours: i32 = c.pragma_query_value(None, "application_id", |r| r.get(0))?;
    let version: i32 = c.pragma_query_value(None, "user_version", |r| r.get(0))?;
    Ok(ours == APPLICATION && version > VERSION)
}

/// Makes the tables in a new file, or checks that an old one is ours. Returns what tells this file
/// from others.
pub(crate) fn prepare(c: &mut Connection, folder: &Path, patience: Duration) -> Result<String> {
    let ours = |c: &Connection| -> Result<bool> {
        let number = |name: &str| c.pragma_query_value(None, name, |r| r.get::<_, i32>(0));
        let tables: i64 = c.query_row("SELECT count(*) FROM sqlite_schema", [], |r| r.get(0))?;
        match (number("application_id")?, number("user_version")?) {
            (0, 0) if tables == 0 => Ok(false),
            (APPLICATION, VERSION) => Ok(true),
            (APPLICATION, 1..VERSION) => Ok(false),
            (APPLICATION, v) if v > VERSION => Err(Error::Newer),
            _ => Err(Error::NotAStore(folder.into())),
        }
    };
    // Whoever copies a store and saves to both copies must not end up with two entries of one
    // origin that have the same number.
    let file = this_file(&folder.join("log.db"))?;
    // Before anything is changed. All from one moment, as another process may be making the tables.
    let t = c.transaction()?;
    if ours(&t)? && origin(&t, &file)?.is_some() && !unseen(&t)? {
        // Nothing to write, so nobody has to be waited for.
        drop(t);
        return Ok(file);
    }
    drop(t);
    let end = Instant::now() + patience;
    while let Err(e) = c.pragma_update(None, "journal_mode", "WAL") {
        // SQLite does not wait by itself here, when another process is making the same store.
        if e.sqlite_error_code() != Some(ErrorCode::DatabaseBusy) || Instant::now() > end {
            return Err(e.into());
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    // Look again under the lock.
    let t = begin(c, patience)?;
    if !ours(&t)? {
        if t.query_row("SELECT count(*) = 0 FROM sqlite_schema", [], |r| r.get(0))? {
            t.execute_batch(SCHEMA)?;
            t.execute_batch(notes::SCHEMA)?;
        } else {
            let version: usize = t.pragma_query_value(None, "user_version", |r| r.get(0))?;
            SINCE[version - 1..].iter().try_for_each(|s| t.execute_batch(s))?;
        }
        t.pragma_update(None, "application_id", APPLICATION)?;
        t.pragma_update(None, "user_version", VERSION)?;
    }
    find_rules(&t)?;
    if origin(&t, &file)?.is_none() {
        new_origin(&t, &file)?;
    }
    t.commit()?;
    Ok(file)
}

/// The origin of what is saved to this file. If it has had several, the last one counts.
pub(crate) fn origin(c: &Connection, this: &str) -> Result<Option<i64>> {
    Ok(c.prepare_cached("SELECT max(origin) FROM origin WHERE file = ?")?.query_row([this], |r| r.get(0))?)
}

/// From now on, what is saved to this file has an origin of its own.
pub(crate) fn new_origin(t: &Transaction, this: &str) -> Result<i64> {
    t.execute("INSERT INTO origin (id, file) VALUES (?, ?)", params![Id::new(now()), this])?;
    Ok(t.last_insert_rowid())
}

/// Whether there is something in which nobody has looked for rules. A program from before there were
/// any does not look, and a later version knows better.
fn unseen(c: &Connection) -> Result<bool> {
    let finder =
        "SELECT version > ?1 OR version = ?1 AND seen >= (SELECT ifnull(max(seq), 0) FROM log) FROM finder";
    Ok(!c.query_row(finder, [rules::VERSION], |r| r.get(0)).optional()?.unwrap_or(false))
}

/// Looks for rules in the next entries in which nobody has. Returns whether there may be more.
fn find_rules(t: &Transaction) -> Result<bool> {
    let row = |r: &Row| Ok((r.get(0)?, r.get(1)?));
    let finder: Option<(u32, i64)> =
        t.prepare_cached("SELECT version, seen FROM finder")?.query_row([], row).optional()?;
    let seen = match finder {
        Some((v, _)) if v > rules::VERSION => return Ok(false),
        Some((rules::VERSION, seen)) => seen,
        _ => {
            // What an earlier version found counts until this one has looked at the same entry.
            t.execute("DELETE FROM finder", [])?;
            t.execute("INSERT INTO finder VALUES (?, 0)", [rules::VERSION])?;
            0
        }
    };
    let last: i64 = t.prepare_cached("SELECT ifnull(max(seq), 0) FROM log")?.query_row([], |r| r.get(0))?;
    let now = last.min(seen + LOOK);
    if now > seen {
        t.prepare_cached("DELETE FROM rule WHERE seq > ? AND seq <= ?")?.execute([seen, now])?;
        let mut said = t.prepare_cached(
            "SELECT seq, id, text FROM log CROSS JOIN shelf USING (shelf)
             WHERE seq > ? AND seq <= ? AND kind < 2 AND who = 0 AND text IS NOT NULL AND ended IS NULL",
        )?;
        let mut rows = said.query([seen, now])?;
        while let Some(r) = rows.next()? {
            note_rules(t, r.get(0)?, r.get_ref(2)?.as_str().unwrap_or(""), marked(t, r.get(1)?)?)?;
        }
        t.prepare_cached("UPDATE finder SET seen = ?")?.execute([now])?;
    }
    Ok(now < last)
}

/// Ends a change of the log.
pub(crate) fn done(t: Transaction) -> Result<()> {
    find_rules(&t)?;
    Ok(t.commit()?)
}

/// Whether the user said of an entry that it is a rule, or that it is none.
pub(crate) fn marked(t: &Transaction, id: Id) -> Result<Option<bool>> {
    let mut q = t.prepare_cached(
        "SELECT CASE json_type(meta, '$.rule') WHEN 'true' THEN 1 WHEN 'false' THEN 0 END
         FROM log WHERE target = ? AND kind = 3 ORDER BY id DESC LIMIT 1",
    )?;
    Ok(q.query_row([id], |r| r.get(0)).optional()?.flatten())
}

/// Whether others suggest that it is a rule, and the user has not said anything about it.
fn suggested(t: &Transaction, id: Id) -> Result<bool> {
    let mut q = t.prepare_cached(
        "SELECT ifnull(meta ->> '$.suggested', 0) FROM log WHERE target = ? AND kind = 3 ORDER BY id DESC LIMIT 1",
    )?;
    Ok(q.query_row([id], |r| r.get(0)).optional()?.unwrap_or(false))
}

/// Writes down which parts of what the user said are rules: all of it, if the user said so.
pub(crate) fn note_rules(t: &Transaction, seq: u64, text: &str, marked: Option<bool>) -> Result<()> {
    let found = match marked {
        None => rules::rules(text),
        Some(true) => vec![0..text.len()],
        Some(false) => Vec::new(),
    };
    let mut add = t.prepare_cached("INSERT OR IGNORE INTO rule VALUES (?, ?, ?)")?;
    found.into_iter().try_for_each(|r| add.execute(params![seq, r.start, r.end]).map(|_| ()))?;
    Ok(())
}

/// Something that stays the same while a file is written or renamed, but differs for a copy.
/// The first text that comes after all with this beginning: the same, but with a later last character.
fn after_all(begins: &str) -> Result<String> {
    let mut end: Vec<char> = begins.chars().collect();
    loop {
        match end.pop().map(|c| (c..=char::MAX).nth(1)) {
            None => return Err(Error::Invalid("this is no beginning of a key")),
            Some(None) => {}
            Some(Some(next)) => return Ok(end.iter().chain([&next]).collect()),
        }
    }
}

fn this_file(path: &Path) -> Result<String> {
    let m = std::fs::metadata(path)?;
    let made = m.created().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map_or(0, |d| d.as_nanos());
    #[cfg(unix)]
    let number = std::os::unix::fs::MetadataExt::ino(&m);
    #[cfg(not(unix))]
    let number = 0;
    Ok(format!("{number}-{made}"))
}

pub(crate) fn same_file(folder: &Path, this: &str) -> Result<()> {
    match this_file(&folder.join("log.db")) {
        Ok(f) if f == this => Ok(()),
        _ => Err(Error::Changed),
    }
}

pub(crate) struct Record<'a> {
    pub kind: i64,
    pub target: Option<Id>,
    pub shelf: i64,
    pub at: i64,
    pub key: Option<&'a str>,
    pub meta: Option<&'a str>,
    pub until: Option<i64>,
    pub text: Option<&'a str>,
    /// It is a [note](notes), or about one.
    pub note: bool,
}

pub(crate) fn write(t: &Transaction, this: &str, now: i64, r: Record) -> Result<(u64, Id)> {
    let origin = if r.note { notes::origin(t)? } else { origin(t, this)?.ok_or(Error::Changed)? };
    // Of all that is said about an entry, the last one counts, so it has to come after the others.
    let last = "SELECT max(id) FROM log WHERE id = ?1 OR target = ?1";
    let last = match r.target {
        Some(target) => t.prepare_cached(last)?.query_row([target], |r| r.get(0))?,
        None => None,
    };
    let id = Id::after(now, last);
    t.prepare_cached(
        "INSERT INTO log (id, origin, n, kind, target, shelf, at, saved, key, meta, text, until)
         VALUES (?1, ?2, (SELECT ifnull(max(n), 0) + 1 FROM log WHERE origin = ?2), ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10,
                 ?11)",
    )?
    .execute(params![id, origin, r.kind, r.target, r.shelf, r.at, now, r.key, r.meta, r.text, r.until])?;
    let seq = t.last_insert_rowid() as u64;
    if r.text.is_some() {
        t.prepare_cached("INSERT INTO todo (seq) VALUES (?)")?.execute([seq])?;
    }
    Ok((seq, id))
}

/// What somebody says about whether an entry is a rule.
const RULE: &str = r#"{"rule":true}"#;
const NO_RULE: &str = r#"{"rule":false}"#;
const SUGGESTED: &str = r#"{"suggested":true}"#;

/// Adds that to the log.
fn mark(t: &Transaction, this: &str, now: i64, target: Id, shelf: i64, what: &str) -> Result<()> {
    let (target, meta) = (Some(target), Some(what));
    let r = Record { kind: 3, target, shelf, at: now, key: None, meta, until: None, text: None, note: false };
    write(t, this, now, r).map(|_| ())
}

pub(crate) fn shelf(t: &Transaction, space: &str, thread: &str, who: Who) -> Result<i64> {
    let key = params![space, thread, who as i64];
    let mut find = t.prepare_cached("SELECT shelf FROM shelf WHERE space = ? AND thread = ? AND who = ?")?;
    if let Some(s) = find.query_row(key, |r| r.get(0)).optional()? {
        return Ok(s);
    }
    t.prepare_cached("INSERT INTO shelf (space, thread, who) VALUES (?, ?, ?)")?.execute(key)?;
    Ok(t.last_insert_rowid())
}

/// All versions of the memory that ?1 is one of, also those that are not here. Copies of a store may
/// have corrected one memory in different ways, or each have saved it under the same key.
const VERSIONS: &str = "WITH RECURSIVE version(id) AS (
    SELECT ?1
    UNION SELECT target FROM log JOIN version USING (id) WHERE kind = 1
    UNION SELECT log.id FROM log JOIN version ON target = version.id WHERE kind = 1
    UNION SELECT other.id FROM version JOIN log USING (id) JOIN log other USING (key))";

pub(crate) struct Version {
    pub id: Id,
    /// `None` if it is not here yet. Then the rest says nothing either, but for the last.
    pub seq: Option<u64>,
    shelf: i64,
    /// What it corrects.
    pub target: Option<Id>,
    /// Not replaced or forgotten.
    pub current: bool,
    pub text: bool,
    /// Somebody asked to forget it.
    pub forgotten: bool,
    /// It is a [note](notes).
    pub note: bool,
}

/// All versions of a memory, the oldest first.
pub(crate) fn versions(t: &Transaction, id: Id) -> Result<Vec<Version>> {
    let mut q = t.prepare_cached(&format!(
        "{VERSIONS} SELECT version.id, seq, ifnull(shelf, 0), iif(kind = 1, target, NULL),
           seq IS NOT NULL AND ended IS NULL, text IS NOT NULL,
           EXISTS (SELECT 1 FROM log AS f WHERE f.target = version.id AND f.kind = 2),
           ifnull(log.origin = {}, false)
         FROM version LEFT JOIN log USING (id) ORDER BY kind, version.id",
        notes::NOTES
    ))?;
    let row = |r: &Row| {
        Ok(Version {
            id: r.get(0)?,
            seq: r.get(1)?,
            shelf: r.get(2)?,
            target: r.get(3)?,
            current: r.get(4)?,
            text: r.get(5)?,
            forgotten: r.get(6)?,
            note: r.get(7)?,
        })
    };
    Ok(q.query_map([id], row)?.collect::<rusqlite::Result<_>>()?)
}

/// Erases the text of an entry that is here, because of what `by` says. The index and the journal have
/// to be cleaned after that.
pub(crate) fn erase(t: &Transaction, v: &Version, by: u64) -> Result<()> {
    let Some(seq) = v.seq else { return Ok(()) };
    t.prepare_cached("UPDATE log SET text = NULL, meta = NULL, ended = ? WHERE seq = ?")?
        .execute([by, seq])?;
    for clear in [
        "DELETE FROM todo WHERE seq = ?",
        "DELETE FROM pending WHERE seq = ?",
        "DELETE FROM rule WHERE seq = ?",
        "INSERT OR IGNORE INTO purge VALUES (?)",
        &format!(
            "INSERT OR IGNORE INTO shared_text
             SELECT seq FROM log WHERE seq = ? AND origin <> {} AND EXISTS (SELECT 1 FROM shared)",
            notes::NOTES
        ),
    ] {
        t.prepare_cached(clear)?.execute([seq])?;
    }
    Ok(())
}

/// Says of all versions that still have their text that they are forgotten. Returns which.
pub(crate) fn forget_all(t: &Transaction, this: &str, all: &[Version]) -> Result<Vec<Id>> {
    let mut done = Vec::new();
    for v in all.iter().rev().filter(|v| v.text) {
        erase(t, v, say_forgotten(t, this, v)?)?;
        done.push(v.id);
    }
    Ok(done)
}
pub(crate) fn say_forgotten(t: &Transaction, this: &str, v: &Version) -> Result<u64> {
    let now = now();
    let (key, meta, until, text) = (None, None, None, None);
    let r =
        Record { kind: 2, target: Some(v.id), shelf: v.shelf, at: now, key, meta, until, text, note: v.note };
    Ok(write(t, this, now, r)?.0)
}

/// Has the index files and the journal cleaned, even if there is nothing to take out of the index.
pub(crate) fn clean_later(t: &Transaction) -> Result<()> {
    t.execute("INSERT OR IGNORE INTO purge SELECT -max(seq) FROM log", [])?;
    Ok(())
}

pub(crate) fn sound(text: &str) -> Result<()> {
    match text {
        _ if text.trim().is_empty() => Err(Error::Invalid("there is no text to save")),
        _ if text.len() > LONGEST => Err(Error::Invalid("the text is longer than 16 MB; save it in parts")),
        _ => Ok(()),
    }
}

fn savable(who: Who) -> Result<()> {
    match who {
        Who::Member => Err(Error::Invalid("what somebody else says is for them to save")),
        Who::Note => Err(Error::Invalid("only what Wax asked a language model for can be a note")),
        _ => Ok(()),
    }
}

impl Store {
    /// What is written to a file that was deleted is lost, and nothing else would say so.
    pub(crate) fn same_file(&self) -> Result<()> {
        same_file(&self.folder, &self.this)
    }

    /// Adds to the log, all or nothing. Once this returns, it is on disk.
    pub fn save(&self, all: &[New]) -> Result<Saved> {
        all.iter().try_for_each(|n| sound(&n.text))?;
        self.same_file()?;
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let now = now();
        let (mut ids, mut new) = (Vec::with_capacity(all.len()), 0);
        for n in all {
            savable(n.who)?;
            if n.rule && n.who != Who::User && n.text.len() > LONGEST_SUGGESTION {
                return Err(Error::Invalid("a rule that is suggested can have at most 1000 bytes"));
            }
            if let Some(key) = &n.key {
                let mut old = t.prepare_cached(
                    "SELECT id FROM log WHERE key = ? ORDER BY ended IS NOT NULL, id LIMIT 1",
                )?;
                if let Some(id) = old.query_row([key], |r| r.get(0)).optional()? {
                    if n.rule && n.who != Who::User {
                        self.suggest(&t, id, now)?;
                    }
                    ids.push(id);
                    continue;
                }
            }
            if let Some(meta) = &n.meta
                // SQLite takes some things for JSON that others do not, such as half a character.
                && serde_json::from_str::<serde_json::Value>(meta).is_err()
            {
                return Err(Error::Invalid("the notes on a memory have to be JSON"));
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
                until: n.until,
                text: Some(&n.text),
                note: false,
            };
            let (_, id) = write(&t, &self.this, now, r)?;
            if n.rule {
                mark(&t, &self.this, now, id, shelf, if n.who == Who::User { RULE } else { SUGGESTED })?;
            }
            ids.push(id);
            new += 1;
        }
        done(t)?;
        Ok(Saved { ids, new })
    }

    /// Suggests something as a rule that is saved already, unless something was said about that before.
    fn suggest(&self, t: &Transaction, id: Id, now: i64) -> Result<()> {
        let mut find = t.prepare_cached(&format!(
            "SELECT shelf FROM log WHERE id = ?1 AND {CURRENT}
             AND NOT EXISTS (SELECT 1 FROM log WHERE target = ?1 AND kind = 3)"
        ))?;
        match find.query_row([id], |r| r.get(0)).optional()? {
            Some(shelf) => mark(t, &self.this, now, id, shelf, SUGGESTED),
            None => Ok(()),
        }
    }

    /// Replaces the text of a memory. The old one stays in the log, but is no longer found.
    pub fn correct(&self, id: Id, text: &str, who: Who) -> Result<Id> {
        self.correct_with(id, text, who, None)
    }
    /// The same, and replaces its [`meta`](New::meta) too, if there is another.
    pub fn correct_with(&self, id: Id, text: &str, who: Who, meta: Option<&str>) -> Result<Id> {
        sound(text)?;
        savable(who)?;
        self.same_file()?;
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let mut is_rule =
            t.prepare_cached("SELECT EXISTS (SELECT 1 FROM rule JOIN log USING (seq) WHERE id = ?)")?;
        // What was said about it holds for the new text too, but if that is not the user's, it is a rule
        // only once the user agrees.
        let what = match marked(&t, id)? {
            Some(false) => Some(NO_RULE),
            Some(true) if who == Who::User => Some(RULE),
            None if suggested(&t, id)? => Some(SUGGESTED),
            _ if who != Who::User && is_rule.query_row([id], |r| r.get(0))? => Some(SUGGESTED),
            _ => None,
        };
        drop(is_rule);
        let what = what.filter(|w| *w != SUGGESTED || text.len() <= LONGEST_SUGGESTION);
        let new = self.put_instead(&t, id, Some((text, meta)), who, what)?;
        done(t)?;
        Ok(new)
    }

    /// Replaces an entry with another one, which has the same text and notes if there are no new ones.
    fn put_instead(
        &self,
        t: &Transaction,
        id: Id,
        new: Option<(&str, Option<&str>)>,
        who: Who,
        what: Option<&str>,
    ) -> Result<Id> {
        let find = format!(
            "SELECT seq, space, thread, meta, until, text FROM log JOIN shelf USING (shelf)
                    WHERE id = ? AND text IS NOT NULL AND {CURRENT}"
        );
        let now = now();
        type Old = (u64, String, String, Option<String>, Option<i64>, String);
        let row = |r: &Row| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?));
        let old: Option<Old> = t.query_row(&find, [id], row).optional()?;
        let (seq, space, thread, meta, until, same) = old.ok_or(Error::NotFound(id))?;
        let shelf_of = "SELECT who FROM shelf JOIN log USING (shelf) WHERE seq = ?";
        if t.prepare_cached(shelf_of)?.query_row([seq], |r| Ok(Who::from_number(r.get(0)?)))? == Who::Note {
            return Err(Error::Invalid(
                "a note can only be forgotten; save what is right as a memory of its own",
            ));
        }
        let shelf = shelf(t, &space, &thread, who)?;
        let (text, other) = new.unwrap_or((&same, None));
        let r = Record {
            kind: 1,
            target: Some(id),
            shelf,
            at: now,
            key: None,
            meta: other.or(meta.as_deref()),
            until,
            text: Some(text),
            note: false,
        };
        let (new, new_id) = write(t, &self.this, now, r)?;
        t.execute("UPDATE log SET ended = ? WHERE seq = ?", [new, seq])?;
        if let Some(what) = what {
            mark(t, &self.this, now, new_id, shelf, what)?;
        }
        t.execute("DELETE FROM todo WHERE seq = ?", [seq])?;
        Ok(new_id)
    }

    /// The user says that something is a rule, all of it, or that nothing in it is. If somebody else had
    /// said it, the user now says it too, in its place, and this gives back the new id.
    pub fn set_rule(&self, id: Id, rule: bool) -> Result<Id> {
        self.same_file()?;
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let find = format!(
            "SELECT seq, shelf, who, text FROM log JOIN shelf USING (shelf)
             WHERE id = ? AND text IS NOT NULL AND {CURRENT}"
        );
        let row = |r: &Row| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?));
        let (seq, shelf, who, text): (u64, i64, i64, String) =
            t.query_row(&find, [id], row).optional()?.ok_or(Error::NotFound(id))?;
        if Who::from_number(who) == Who::Note {
            return Err(Error::Invalid("a note is never a rule; save the rule as a memory of its own"));
        }
        let id = if rule && Who::from_number(who) != Who::User {
            self.put_instead(&t, id, None, Who::User, Some(RULE))?
        } else {
            mark(&t, &self.this, now(), id, shelf, if rule { RULE } else { NO_RULE })?;
            t.execute("DELETE FROM rule WHERE seq = ?", [seq])?;
            if rule {
                note_rules(&t, seq, &text, Some(true))?;
            }
            id
        };
        done(t)?;
        Ok(id)
    }

    /// The user says that something which is not in this store, but in that of a team, is no rule here.
    pub fn turn_down(&self, id: Id) -> Result<()> {
        self.same_file()?;
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let shelf = shelf(&t, "", "", Who::User)?;
        mark(&t, &self.this, now(), id, shelf, NO_RULE)?;
        done(t)
    }
    /// Whether the user did that.
    pub fn is_turned_down(&self, id: Id) -> Result<bool> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT EXISTS (SELECT 1 FROM log WHERE target = ? AND kind = 3 AND json_type(meta, '$.rule') = 'false')",
        )?;
        Ok(q.query_row([id], |r| r.get(0))?)
    }

    /// What others say that the user wants from now on, such as an agent that heard it, the newest first
    /// and no more than `most`. None of it is a rule until the user [says so](Self::set_rule).
    pub fn suggestions(&self, look: &Shelves, most: usize) -> Result<Vec<Entry>> {
        let r = self.reader();
        // The last word on each counts.
        let mut q = r.db.prepare_cached(&format!(
            "{ENTRY} WHERE id IN (
               SELECT m.target FROM log AS m WHERE m.kind = 3 AND m.meta ->> '$.suggested'
                 AND NOT EXISTS (SELECT 1 FROM log AS l WHERE l.target = m.target AND l.kind = 3 AND l.id > m.id))
             AND kind < 2 AND {CURRENT} AND NOT EXISTS (SELECT 1 FROM rule WHERE rule.seq = log.seq)
             ORDER BY at DESC, log.seq DESC"
        ))?;
        let mut all = Vec::new();
        for e in q.query_map([], entry)? {
            let e = e?;
            if all.len() < most && look.fits(&e.space, &e.thread, e.who) {
                all.push(e);
            }
        }
        Ok(all)
    }

    /// Looks for rules in some of what nobody has looked through yet, such as after an update of Wax.
    /// Returns whether there may be more.
    pub fn find_rules(&self) -> Result<bool> {
        if !unseen(&self.reader().db)? {
            return Ok(false);
        }
        self.same_file()?;
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let more = find_rules(&t)?;
        t.commit()?;
        Ok(more)
    }

    /// What the user asked for from now on, the newest first and no more than `most`.
    pub fn rules(&self, look: &Shelves, time: Range<i64>, most: usize) -> Result<Vec<Rule>> {
        if !look.who.is_empty() && !look.who.contains(&Who::User) {
            return Ok(Vec::new());
        }
        let mut found: Vec<(u64, Vec<Range<usize>>, bool)> = Vec::new();
        {
            let r = self.reader();
            // There are few rules. Without CROSS, SQLite goes through all of the log instead.
            let mut q = r.db.prepare_cached(&format!(
                "SELECT rule.seq, start, end, space, thread,
                        ifnull((SELECT m.meta ->> '$.rule' FROM log AS m WHERE m.target = log.id AND m.kind = 3
                                ORDER BY m.id DESC LIMIT 1), 0)
                 FROM rule CROSS JOIN log USING (seq) CROSS JOIN shelf USING (shelf)
                 WHERE {CURRENT} AND at >= ? AND at < ? ORDER BY at DESC, rule.seq DESC, start"
            ))?;
            let mut rows = q.query([time.start, time.end])?;
            while let Some(r) = rows.next()? {
                let (seq, part) = (r.get(0)?, r.get(1)?..r.get(2)?);
                let (space, thread): (String, String) = (r.get(3)?, r.get(4)?);
                if let Some(last) = found.last_mut().filter(|f| f.0 == seq) {
                    last.1.push(part);
                } else if found.len() == most {
                    break;
                } else if look.fits(&space, &thread, Who::User) {
                    found.push((seq, vec![part], r.get(5)?));
                }
            }
        }
        let mut entries: HashMap<u64, Entry> = HashMap::new();
        for e in self.entries(&found.iter().map(|f| f.0).collect::<Vec<_>>())? {
            entries.insert(e.seq, e);
        }
        // One of them may have been forgotten at this very moment.
        let rule = |(seq, parts, marked)| {
            entries.remove(&seq).filter(|e| e.current).map(|entry| Rule { entry, parts, marked })
        };
        Ok(found.into_iter().filter_map(rule).collect())
    }

    /// Erases memories, and every version of them, for good. All or nothing.
    pub fn forget(&self, ids: &[Id]) -> Result<Forgotten> {
        let (ids, notes) = self.forget_soon(ids)?;
        // The text is gone from the log. If cleaning up fails, it is tried again later.
        let complete = self.purge().unwrap_or(false);
        Ok(Forgotten { ids, complete, notes })
    }

    /// The same, but leaves it to [`tidy`](Self::tidy) to clean the files that had the text.
    fn forget_soon(&self, ids: &[Id]) -> Result<(Vec<Id>, usize)> {
        self.same_file()?;
        let mut erased = Vec::new();
        let notes;
        {
            let c = self.writer();
            let t = begin(&c, self.patience)?;
            let before = t.query_row("SELECT ifnull(max(seq), 0) FROM log", [], |r| r.get(0))?;
            for &id in ids {
                let all = versions(&t, id)?;
                // Forgetting something twice is fine, but forgetting what never was is a mistake.
                if !all.iter().any(|v| v.id == id && v.seq.is_some()) {
                    return Err(Error::NotFound(id));
                }
                erased.extend(forget_all(&t, &self.this, &all)?);
            }
            // A mark of its own, so that cleaning up after another forget does not remove it.
            if !erased.is_empty() {
                clean_later(&t)?;
            }
            // Not those that somebody asked for by themselves.
            let own =
                "SELECT count(*) FROM log WHERE seq > ? AND kind = 2 AND origin = ".to_owned() + notes::NOTES;
            let own: usize = t.query_row(&own, [before], |r| r.get(0))?;
            notes = notes::erased_since(&t, before)? - own;
            done(t)?;
        }
        Ok((erased, notes))
    }

    /// Forgets everything that is over by now. Returns whether there was any. Nobody asked for it just now,
    /// so nobody has to wait until it is gone from all files.
    pub fn expire(&self) -> Result<bool> {
        let over: Vec<Id> = {
            let r = self.reader();
            let mut q =
                r.db.prepare_cached("SELECT id FROM log WHERE until <= ? AND text IS NOT NULL LIMIT 1000")?;
            q.query_map([now()], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?
        };
        Ok(!over.is_empty() && !self.forget_soon(&over)?.0.is_empty())
    }

    /// Everything that was saved with a [`key`](New::key) that begins like this, whether it can
    /// still be found or not.
    pub fn with_key(&self, begins: &str) -> Result<Vec<Entry>> {
        let r = self.reader();
        let end = after_all(begins)?;
        let mut q = r.db.prepare_cached(&format!("{ENTRY} WHERE key >= ? AND key < ? ORDER BY log.seq"))?;
        Ok(q.query_map([begins, &end], entry)?.collect::<rusqlite::Result<_>>()?)
    }

    /// The same, but only their ids and keys.
    pub fn keys(&self, begins: &str) -> Result<Vec<(Id, String)>> {
        let r = self.reader();
        let end = after_all(begins)?;
        let mut q = r.db.prepare_cached("SELECT id, key FROM log WHERE key >= ? AND key < ? ORDER BY seq")?;
        let keys = q.query_map([begins, &end], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(keys.collect::<rusqlite::Result<_>>()?)
    }

    /// Whether something was here and is forgotten.
    pub fn is_forgotten(&self, id: Id) -> Result<bool> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT 1 FROM log WHERE id = ? AND kind < 2 AND text IS NULL")?;
        Ok(q.exists([id])?)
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
        let mut q = r.db.prepare_cached(&format!(
            "{ENTRY} WHERE log.seq = ? AND text IS NOT NULL
                AND ifnull(until > unixepoch('subsec') * 1000, true)"
        ))?;
        let found: rusqlite::Result<Vec<_>> =
            seqs.iter().map(|&s| q.query_row([s], entry).optional()).collect();
        Ok(found?.into_iter().flatten().collect())
    }

    /// Hands over the texts at these places in the log, one after another. `None` for one that was
    /// forgotten.
    pub fn each_text(&self, seqs: Vec<u64>, mut f: impl FnMut(Option<&str>)) -> Result<()> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT text FROM log WHERE seq = ?")?;
        for seq in seqs {
            let mut rows = q.query([seq])?;
            f(match rows.next()? {
                Some(row) => row.get_ref(0)?.as_str_or_null().map_err(rusqlite::Error::from)?,
                None => None,
            });
        }
        Ok(())
    }

    /// Every version of a memory, the oldest first.
    pub fn history(&self, id: Id) -> Result<Vec<Entry>> {
        let r = self.reader();
        let mut q =
            r.db.prepare_cached(&format!("{VERSIONS} {ENTRY} WHERE id IN version ORDER BY kind, id"))?;
        Ok(q.query_map([id], entry)?.collect::<rusqlite::Result<_>>()?)
    }

    /// The newest entries first.
    pub fn list(&self, p: Page) -> Result<Vec<Entry>> {
        let r = self.reader();
        let before = p.before.map_or(i64::MAX, |b| b.min(i64::MAX as u64) as i64);
        let most = i64::try_from(p.most).unwrap_or(i64::MAX);
        let get = |limit: &str, value: &dyn ToSql| -> Result<Vec<Entry>> {
            let mut q = r.db.prepare_cached(&format!(
                "{ENTRY} WHERE kind < 2 AND log.seq < ?1 AND (?2 OR {CURRENT}) AND {limit}
                 ORDER BY log.seq DESC LIMIT ?3"
            ))?;
            Ok(q.query_map(params![before, p.ended, most, value], entry)?.collect::<rusqlite::Result<_>>()?)
        };
        let Some(space) = p.space else { return get("?4 IS NULL", &None::<i64>) };
        let mut q = r.db.prepare_cached("SELECT shelf FROM shelf WHERE space = ?")?;
        let shelves = q.query_map([space], |r| r.get(0))?.collect::<rusqlite::Result<Vec<i64>>>()?;
        if shelves.len() > 64 {
            // A space with many conversations is likely to be found all along the log.
            return get("space = ?4", &space);
        }
        let mut all = Vec::new();
        for s in shelves {
            all.extend(get("log.shelf = ?4", &s)?);
        }
        all.sort_unstable_by_key(|e| Reverse(e.seq));
        all.truncate(p.most);
        Ok(all)
    }

    /// The thread of what was saved with this [`key`](New::key), even if it was forgotten since.
    pub fn thread_of(&self, key: &str) -> Result<Option<String>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT thread FROM log JOIN shelf USING (shelf) WHERE key = ?")?;
        Ok(q.query_row([key], |r| r.get(0)).optional()?)
    }

    /// When something was last saved with a [`key`](New::key) that begins like this. What other devices
    /// saved does not count.
    pub fn last_saved(&self, key: &str) -> Result<Option<i64>> {
        let r = self.reader();
        // Nearly always one of the newest entries, so do not look for all those keys.
        let mut q = r.db.prepare_cached(
            "SELECT saved FROM log WHERE substr(+key, 1, length(?1)) = ?1
             AND origin IN (SELECT origin FROM origin WHERE file IS NOT NULL) ORDER BY seq DESC LIMIT 1",
        )?;
        Ok(q.query_row([key], |r| r.get(0)).optional()?)
    }

    /// The notes of the newest entry in a space whose notes have a text by this name. Leaves out what
    /// other devices saved.
    pub fn latest_meta(&self, space: &str, name: &str) -> Result<Option<String>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT meta FROM log WHERE instr(meta, ?2) AND json_type(meta, '$.' || ?2) = 'text'
             AND shelf IN (SELECT shelf FROM shelf WHERE space = ?1)
             AND origin IN (SELECT origin FROM origin WHERE file IS NOT NULL) ORDER BY seq DESC LIMIT 1",
        )?;
        Ok(q.query_row(params![space, format!("\"{name}\"")], |r| r.get(0)).optional()?)
    }

    /// The conversations that something was said in last, the newest first: `most.0` of them, and
    /// the last `most.1` entries of each, the newest first as well. What was saved in a space
    /// without a thread counts as one conversation.
    ///
    /// This takes it that whatever was saved last in a conversation is also the last of what was
    /// said, but not that conversations were saved in the order in which they took place.
    pub fn latest(&self, look: &Shelves, time: Range<i64>, most: (usize, usize)) -> Result<Vec<Vec<Entry>>> {
        let r = self.reader();
        let found = match latest_by_time(&r.db, look, &time, most.0)? {
            Some(found) => found,
            None => latest_by_shelf(&r.db, look, &time, most.0)?,
        };
        let mut shelves =
            r.db.prepare_cached("SELECT shelf, who FROM shelf WHERE space = ? AND thread = ? AND who <> 5")?;
        let mut get = r.db.prepare_cached(&format!(
            "{ENTRY} WHERE log.shelf = ?1 AND kind < 2 AND {CURRENT} AND at >= ?2 AND at < ?3
             ORDER BY log.seq DESC LIMIT ?4"
        ))?;
        let limit = i64::try_from(most.1).unwrap_or(i64::MAX);
        let one = |(space, thread): Talk| {
            let mut all = Vec::new();
            let mut rows = shelves.query([&space, &thread])?;
            while let Some(row) = rows.next()? {
                if look.fits(&space, &thread, Who::from_number(row.get(1)?)) {
                    let shelf: i64 = row.get(0)?;
                    for e in get.query_map(params![shelf, time.start, time.end, limit], entry)? {
                        all.push(e?);
                    }
                }
            }
            all.sort_unstable_by_key(|e| Reverse(e.seq));
            all.truncate(most.1);
            Ok(all)
        };
        found.into_iter().map(one).collect()
    }

    /// The shelves that fit, one bit each, as a search wants them. `None` means all.
    pub fn shelves(&self, want: &Shelves) -> Result<Option<Vec<u64>>> {
        if *want == Shelves::default() {
            return Ok(None);
        }
        let r = self.reader();
        let mut bits = Vec::new();
        let mut add = |rows: &mut rusqlite::Rows| -> Result<()> {
            while let Some(r) = rows.next()? {
                let (shelf, who): (usize, _) = (r.get(0)?, Who::from_number(r.get(1)?));
                if want.who.is_empty() || want.who.contains(&who) {
                    if bits.len() <= shelf / 64 {
                        bits.resize(shelf / 64 + 1, 0);
                    }
                    bits[shelf / 64] |= 1 << (shelf % 64);
                }
            }
            Ok(())
        };
        const THREAD: &str = "(?1 IS NULL OR thread = ?1) AND (?2 IS NULL OR thread <> ?2)";
        if want.spaces.is_empty() {
            let mut q = r.db.prepare_cached(&format!("SELECT shelf, who FROM shelf WHERE {THREAD}"))?;
            add(&mut q.query(params![want.thread, want.not_thread])?)?;
        }
        // There may be very many of them, but only few in one space.
        let mut q =
            r.db.prepare_cached(&format!("SELECT shelf, who FROM shelf WHERE space = ?3 AND {THREAD}"))?;
        for space in &want.spaces {
            add(&mut q.query(params![want.thread, want.not_thread, space])?)?;
        }
        Ok(Some(bits))
    }

    /// A number for the conversation that is on a shelf, if there is one. It is the same for every
    /// shelf that the conversation is on. Notes about it were not said in it, so they are in none.
    pub fn talk(&self, shelf: u32) -> Result<Option<u64>> {
        let r = &mut *self.reader();
        if let Some(talk) = r.talks.get(&shelf) {
            return Ok(*talk);
        }
        let mut q = r.db.prepare_cached(
            "SELECT other.shelf FROM shelf JOIN shelf other USING (space, thread)
             WHERE shelf.shelf = ? AND thread <> '' AND shelf.who <> 5 AND other.who <> 5 ORDER BY other.shelf",
        )?;
        let same: Vec<u32> = q.query_map([shelf], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
        // The others are most likely wanted next.
        let talk = same.first().map(|&first| first as u64);
        same.iter().chain([&shelf]).for_each(|&s| _ = r.talks.insert(s, talk));
        Ok(talk)
    }

    /// The space and the thread of each of these shelves, and who said what is on it.
    pub fn threads(&self, shelves: impl Iterator<Item = u32>) -> Result<Vec<(String, String, Who)>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT space, thread, who FROM shelf WHERE shelf = ?")?;
        let row = |r: &Row| Ok((r.get(0)?, r.get(1)?, Who::from_number(r.get(2)?)));
        let all: rusqlite::Result<_> = shelves.map(|s| q.query_row([s], row)).collect();
        Ok(all?)
    }

    /// What a clock and a calendar show at these times: here, or this many minutes ahead of UTC.
    /// `None` for times before the year 0 or after the year 9999.
    ///
    /// Here, the rules for the time zone are only right from 1970 to 2037. Outside of that a
    /// moment close to midnight can get the day before or after it.
    pub fn calendar(&self, at: &[i64], ahead: Option<i32>) -> Result<Vec<Option<Moment>>> {
        let r = self.reader();
        let mut here =
            r.db.prepare_cached("SELECT strftime('%Y %m %d %w %H %M', ?, 'unixepoch', 'localtime')")?;
        let mut there = r.db.prepare_cached("SELECT strftime('%Y %m %d %w %H %M', ?, 'unixepoch')")?;
        let one = |&at: &i64| {
            let seconds = at.div_euclid(1000);
            let text: Option<String> = match ahead {
                None => here.query_row([seconds], |r| r.get(0))?,
                Some(m) => there.query_row([seconds.saturating_add(m as i64 * 60)], |r| r.get(0))?,
            };
            let n: Option<Vec<u32>> = text.and_then(|t| t.split(' ').map(|n| n.parse().ok()).collect());
            Ok(n.and_then(|n| {
                let &[year, month, day, weekday, hour, minute] = n.as_slice() else { return None };
                Some(Moment { year, month, day, weekday, hour, minute })
            }))
        };
        at.iter().map(one).collect()
    }

    /// The first moment of a day here, written as `2026-12-28`, and the first after it.
    pub fn day(&self, day: &str) -> Result<Range<i64>> {
        let b = day.as_bytes();
        let numbers = [0, 1, 2, 3, 5, 6, 8, 9].iter().all(|&i| b.get(i).is_some_and(u8::is_ascii_digit));
        let r = self.reader();
        // SQLite lets a 30th of February through as the 1st or 2nd of March.
        let next: Option<String> =
            r.db.query_row(
                "SELECT date(?1, '+1 day') WHERE ?2 AND date(?1, '+0 days') = ?1",
                params![day, numbers && b.len() == 10],
                |r| r.get(0),
            )
            .optional()?
            .flatten();
        let next = next.ok_or(Error::Invalid("a day has to be written like 2026-12-28"))?;
        // Where clocks change at midnight, SQLite can be off, so look for the first quarter of an
        // hour that is on that day.
        let mut start = r.db.prepare_cached(
            "WITH RECURSIVE at(t) AS (SELECT strftime('%s', ?1, 'utc') - 10800 UNION ALL SELECT t + 900 FROM at LIMIT 25)
             SELECT min(t) * 1000 FROM at WHERE date(t, 'unixepoch', 'localtime') = ?1",
        )?;
        let mut start = |day: &str| start.query_row([day], |r| r.get::<_, Option<i64>>(0));
        // Samoa went from the 29th to the 31st of December 2011.
        let first = start(day)?.ok_or(Error::Invalid("there was no such day here"))?;
        Ok(first..start(&next)?.unwrap_or(first + 86_400_000))
    }

    /// Every space that something was ever saved in, in no particular order.
    pub fn all_spaces(&self) -> Result<Vec<String>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            // Goes from one to the next in the index, as there may be very many conversations in each.
            "WITH RECURSIVE s(space) AS (
               SELECT min(space) FROM shelf
               UNION ALL SELECT (SELECT min(space) FROM shelf WHERE space > s.space) FROM s WHERE s.space IS NOT NULL)
             SELECT space FROM s WHERE space IS NOT NULL",
        )?;
        Ok(q.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?)
    }

    /// The spaces in use and how many memories each holds, the largest first.
    pub fn spaces(&self) -> Result<Vec<(String, u64)>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT space, sum(current) FROM shelf WHERE who <> 5 GROUP BY space HAVING sum(current) > 0 ORDER BY 2 DESC, 1",
        )?;
        let rows = q.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn stats(&self) -> Result<Stats> {
        // If an index file is gone, what was in it is to be read again, and this notices.
        self.view()?;
        let r = self.reader();
        let s = r.db.query_row(
            "SELECT (SELECT ifnull(sum(current), 0) FROM shelf WHERE who <> 5),
                    (SELECT ifnull(sum(ever), 0) FROM shelf WHERE who <> 5),
                    (SELECT count(DISTINCT space) FROM shelf WHERE current > 0),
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
