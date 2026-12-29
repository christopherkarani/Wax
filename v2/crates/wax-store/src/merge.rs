//! Making copies of a store the same again.
//!
//! Every entry of a log is a line that can go to another copy. All copies come to the same result once
//! they have the same lines, in whichever order they came:
//!
//! - What is forgotten is forgotten in every version, also in those that come later or from a copy
//!   that did not know yet. A memory that comes without its text says so as well: the copy that forgot it may be lost
//!   by now, and what it said about that with it.
//! - If copies have corrected a memory in different ways, the last correction counts. The others are
//!   older versions of it.
//! - If copies have saved something under the same key, it is one memory: the first of them, unless one
//!   was corrected.
//! - Of what the user said about whether something is a rule, the last word counts.
//!
//! The origin of a line and its number there say how far a copy has come. A store that was set back to an
//! earlier state, such as with a snapshot of the whole computer, or a cloned disk, gives a number a second
//! time. Then the same one of the two lines keeps it everywhere, and the other gets a [place of its
//! own](place). What a line *is* goes by its id alone.

use crate::{
    Id, LONGEST, Result, Store, Who,
    log::{
        Version, clean_later, erase, forget_all, marked, new_origin, note_rules, now, origin, say_forgotten,
        shelf, versions,
    },
    notes::NOTES,
    ranges::Ranges,
};
use rusqlite::{OptionalExtension, Row, Transaction, params};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de::Error as _};
use std::{
    collections::{BTreeMap, HashMap},
    ops::RangeInclusive,
};

/// Which lines were in the log at some moment, by their origin.
#[derive(Default)]
pub(crate) struct Held {
    all: BTreeMap<Id, Ranges>,
    /// How far the log went, and the number of the last origin.
    last: u64,
    origins: i64,
}

/// An entry of the log, as another copy of the store has to know it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Line {
    /// The copy that it was first saved in, and its number there.
    pub origin: Id,
    pub n: u64,
    pub id: Id,
    /// As in the log.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub kind: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<Id>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub space: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub thread: String,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub who: i64,
    pub at: i64,
    pub saved: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub meta: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until: Option<i64>,
}
fn is_zero(n: &i64) -> bool {
    *n == 0
}

impl Serialize for Id {
    fn serialize<S: Serializer>(&self, s: S) -> std::result::Result<S::Ok, S::Error> {
        s.collect_str(self)
    }
}
impl<'de> Deserialize<'de> for Id {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        String::deserialize(d)?.parse().map_err(D::Error::custom)
    }
}

impl Line {
    /// Whether it is about a memory. Others say something about one.
    pub fn is_memory(&self) -> bool {
        self.kind < 2
    }
    /// Whether it holds what has to go once it is forgotten.
    pub fn has_text(&self) -> bool {
        self.is_memory() && (self.text.is_some() || self.meta.is_some())
    }
    /// About how many bytes it takes in a file.
    pub fn bytes(&self) -> usize {
        300 + [&self.key, &self.meta, &self.text].into_iter().flatten().map(String::len).sum::<usize>()
    }
    /// Takes that out.
    pub fn strip(&mut self) {
        (self.text, self.meta) = (None, None);
    }
    /// Whether this version of Wax can have written it. If not, nothing must be made of it.
    pub fn is_sound(&self) -> bool {
        let text = |t: &String| !t.trim().is_empty() && t.len() <= LONGEST;
        let ids = [Some(self.origin), Some(self.id), self.target];
        (0..=3).contains(&self.kind)
            && (0..=3).contains(&self.who)
            && self.n > 0
            && self.n < 1 << 53
            && ids.iter().flatten().all(Id::is_sound)
            && self.target.is_some() == (self.kind > 0)
            && self.text.as_ref().is_none_or(|t| self.is_memory() && text(t))
            && self.meta.as_ref().is_none_or(|m| serde_json::from_str::<serde_json::Value>(m).is_ok())
    }
}

/// What came of merging.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Merged {
    /// Memories that were not here, and can be found now.
    pub new: usize,
    /// Memories that were here and are erased now.
    pub erased: usize,
    /// Lines that were not here, about memories or not.
    pub new_lines: usize,
    /// Where all of the lines are in the log now.
    pub seqs: Ranges,
}

/// Puts lines of other copies into the log. They have to be [sound](Line::is_sound).
pub(crate) fn merge(t: &Transaction, this: &str, lines: &[&Line]) -> Result<Merged> {
    let mut done = Merged::default();
    let own = "SELECT id FROM origin WHERE origin = ?";
    let mut own: Option<Id> = match origin(t, this)? {
        Some(o) => t.prepare_cached(own)?.query_row([o], |r| r.get(0)).optional()?,
        None => None,
    };
    for l in lines {
        let find = "SELECT seq, kind < 2 AND text IS NULL FROM log WHERE id = ?";
        let row = |r: &Row| Ok((r.get(0)?, r.get(1)?));
        let known: Option<(u64, bool)> = t.prepare_cached(find)?.query_row([l.id], row).optional()?;
        if let Some((seq, erased)) = known {
            if erased && l.has_text() {
                // The other copy did not know, and has shared the text.
                note_text(t, seq)?;
            } else if !erased && l.is_memory() && l.text.is_none() {
                done.erased += forget_all(t, this, &versions(t, l.id)?)?.len();
            }
            done.seqs.add(seq..=seq);
            continue;
        }
        if own == Some(l.origin) {
            // It was saved here, and then this store was set back to how it was before. Or there is a
            // clone. What is saved from now on must not get the same numbers again.
            new_origin(t, this)?;
            own = None;
        }
        let (from, n) = place(t, l)?;
        let shelf = shelf(t, &l.space, &l.thread, Who::from_number(l.who))?;
        // Without the text, until it is clear that nobody has forgotten it.
        t.prepare_cached(
            "INSERT INTO log (id, origin, n, kind, target, shelf, at, saved, key, meta, until)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        )?
        .execute(params![
            l.id,
            from,
            n,
            l.kind,
            l.target,
            shelf,
            l.at,
            l.saved,
            l.key,
            l.meta.as_ref().filter(|_| !l.is_memory()),
            l.until
        ])?;
        done.new_lines += 1;
        let seq = t.last_insert_rowid() as u64;
        done.seqs.add(seq..=seq);
        match (l.kind, l.target) {
            (2, Some(target)) => {
                t.prepare_cached("DELETE FROM shared_doubt WHERE id = ?")?.execute([target])?;
                done.erased += erase_all(t, &versions(t, target)?, seq)?;
            }
            (3, Some(target)) => say_whether_rule(t, target)?,
            _ => merge_memory(t, l, seq, &mut done)?,
        }
    }
    if done.erased > 0 {
        clean_later(t)?;
    }
    Ok(done)
}

/// Says that memories are forgotten that came without their text, if nobody else has. Whoever did may be lost.
pub(crate) fn end_doubt(t: &Transaction, this: &str) -> Result<()> {
    let ids: Vec<Id> = t
        .prepare_cached("SELECT id FROM shared_doubt")?
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    for id in ids {
        for v in versions(t, id)?.iter().filter(|v| v.id == id) {
            say_forgotten(t, this, v)?;
        }
    }
    t.execute("DELETE FROM shared_doubt", [])?;
    Ok(())
}

/// Finds an origin and a number for a line that is not here yet: those that it comes with, or, if
/// another line keeps those, the number 1 of an origin that has the id of the line itself.
///
/// All copies have to agree on which of the two moves. It is one that forgets something, if there is one,
/// and else the later one. A copy that has not heard of it then seems to be behind, and never the other way
/// round.
fn place(t: &Transaction, l: &Line) -> Result<(i64, u64)> {
    let there = |origin: i64, n: u64| -> Result<Option<(u64, Id, i64)>> {
        let mut q = t.prepare_cached("SELECT seq, id, kind FROM log WHERE origin = ? AND n = ?")?;
        Ok(q.query_row(params![origin, n], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).optional()?)
    };
    let from = origin_of(t, l.origin)?;
    let Some((seq, id, kind)) = there(from, l.n)? else { return Ok((from, l.n)) };
    let rank = |id: Id, kind: i64| (l.n != 1 || id != l.origin, kind == 2, id);
    let (found, mut moves) = if rank(l.id, l.kind) < rank(id, kind) {
        ((from, l.n), Some((seq, id)))
    } else {
        let own = origin_of(t, l.id)?;
        ((own, 1), there(own, 1)?.map(|(seq, id, _)| (seq, id)))
    };
    let mut put = t.prepare_cached("UPDATE log SET origin = ?, n = ? WHERE seq = ?")?;
    while let Some((seq, id)) = moves {
        let own = origin_of(t, id)?;
        // Nobody but a forger puts another line there, but then that one has to move as well.
        moves = there(own, 1)?.map(|(seq, id, _)| (seq, id));
        if let Some((other, _)) = moves {
            put.execute(params![own, -(other as i64), other])?;
        }
        put.execute(params![own, 1, seq])?;
    }
    Ok(found)
}

/// Erases all versions that still have their text, because of what `by` says. Returns how many.
fn erase_all(t: &Transaction, all: &[Version], by: u64) -> Result<usize> {
    let left = || all.iter().filter(|v| v.text);
    left().try_for_each(|v| erase(t, v, by))?;
    Ok(left().count())
}

/// Finds the place of a memory that has just come among the versions of it that are here.
fn merge_memory(t: &Transaction, l: &Line, seq: u64, done: &mut Merged) -> Result<()> {
    let end = |v: Option<u64>| -> Result<()> {
        t.prepare_cached("UPDATE log SET ended = ? WHERE seq = ?")?.execute([Some(seq), v])?;
        t.prepare_cached("DELETE FROM todo WHERE seq = ?")?.execute([v])?;
        Ok(())
    };
    let all = versions(t, l.id)?;
    let is_erased = |v: &Version| v.seq.is_some_and(|s| s != seq) && !v.text;
    if l.text.is_none() || all.iter().any(|v| v.forgotten || is_erased(v)) {
        end(Some(seq))?;
        if l.has_text() {
            note_text(t, seq)?;
        } else if !all.iter().any(|v| v.id == l.id && v.forgotten) {
            t.prepare_cached("INSERT OR REPLACE INTO shared_doubt VALUES (?, ?)")?
                .execute(params![seq, l.id])?;
        }
        done.erased += erase_all(t, &all, seq)?;
        return Ok(());
    }
    t.prepare_cached("UPDATE log SET text = ?, meta = ? WHERE seq = ?")?
        .execute(params![l.text, l.meta, seq])?;
    let last = last_version(&all);
    all.iter().filter(|v| v.current && Some(v.id) != last).try_for_each(|v| end(v.seq))?;
    if last == Some(l.id) {
        t.prepare_cached("INSERT INTO todo (seq) VALUES (?)")?.execute([seq])?;
        done.new += 1;
    }
    Ok(())
}

/// Remembers that something forgotten may still have its text in a shared file.
fn note_text(t: &Transaction, seq: u64) -> Result<()> {
    t.prepare_cached("INSERT OR IGNORE INTO shared_text VALUES (?)")?.execute([seq])?;
    Ok(())
}

/// The version that counts, of those that are here.
fn last_version(all: &[Version]) -> Option<Id> {
    let here = || all.iter().filter(|v| v.seq.is_some());
    // Only what nobody has corrected. The first that was saved comes before others with the same key.
    let ends = || here().filter(|v| !all.iter().any(|w| w.target == Some(v.id)));
    ends().filter(|v| v.target.is_some()).map(|v| v.id).max().or_else(|| ends().map(|v| v.id).min())
}

/// Looks again at what the user said about whether something is a rule.
fn say_whether_rule(t: &Transaction, id: Id) -> Result<()> {
    let find = "SELECT seq, text FROM log JOIN shelf USING (shelf)
                WHERE id = ? AND who = 0 AND ended IS NULL AND text IS NOT NULL";
    let row = |r: &Row| Ok((r.get::<_, u64>(0)?, r.get::<_, String>(1)?));
    // If it is not here yet, this is looked at when it comes.
    if let Some((seq, text)) = t.prepare_cached(find)?.query_row([id], row).optional()? {
        t.prepare_cached("DELETE FROM rule WHERE seq = ?")?.execute([seq])?;
        note_rules(t, seq, &text, marked(t, id)?)?;
    }
    Ok(())
}

/// The number that an origin has here.
pub(crate) fn origin_of(t: &Transaction, id: Id) -> Result<i64> {
    let find = "SELECT origin FROM origin WHERE id = ?";
    if let Some(o) = t.prepare_cached(find)?.query_row([id], |r| r.get(0)).optional()? {
        return Ok(o);
    }
    t.execute("INSERT INTO origin (id) VALUES (?)", [id])?;
    Ok(t.last_insert_rowid())
}

impl Store {
    /// Which lines are here, by their origin.
    pub(crate) fn held(&self) -> Result<BTreeMap<Id, Ranges>> {
        let r = &mut *self.reader();
        let t = r.db.transaction()?;
        let of = |r: &Row| Ok((r.get::<_, u64>(0)?, r.get::<_, i64>(1)?));
        let now = t
            .prepare_cached(
                "SELECT (SELECT ifnull(max(seq), 0) FROM log), (SELECT ifnull(max(origin), 0) FROM origin)",
            )?
            .query_row([], of)?;
        // Lines are only added, and one that got another number is now the first of a new origin.
        if (now.0 < r.held.last) || (now.1 != r.held.origins) {
            r.held = Held::default();
        }
        let ids: HashMap<i64, Id> = t
            .prepare_cached("SELECT origin, id FROM origin")?
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        // Nobody else is to hear of notes.
        let mut q = t.prepare_cached(&if r.held.last == 0 {
            format!("SELECT origin, n FROM log WHERE ?1 = 0 AND origin <> {NOTES} ORDER BY origin, n")
        } else {
            format!("SELECT origin, n FROM log WHERE seq > ?1 AND +origin <> {NOTES} ORDER BY +origin, +n")
        })?;
        let mut rows = q.query([r.held.last])?;
        // Most follow one another.
        let mut run: Option<(i64, u64, u64)> = None;
        let mut add = |(origin, first, last): (i64, u64, u64)| {
            r.held.all.entry(ids[&origin]).or_default().add(first..=last);
        };
        while let Some(r) = rows.next()? {
            let (origin, n) = (r.get(0)?, r.get(1)?);
            match &mut run {
                Some((o, _, last)) if *o == origin && *last + 1 == n => *last = n,
                _ => run.replace((origin, n, n)).into_iter().for_each(&mut add),
            }
        }
        run.into_iter().for_each(&mut add);
        (r.held.last, r.held.origins) = now;
        Ok(r.held.all.clone())
    }

    /// Entries of the log as lines, in order and without notes, until they have about this many bytes, and the `seq` of the
    /// last one.
    pub(crate) fn lines(&self, seqs: RangeInclusive<u64>, bytes: usize) -> Result<(Vec<Line>, u64)> {
        let r = self.reader();
        // What is over is not to go anywhere, even if nobody has erased it yet.
        let mut q = r.db.prepare_cached(&format!(
            "SELECT seq, origin.id, n, log.id, kind, target, space, thread, who, at, saved, key, meta, text, until,
                    kind < 2 AND ifnull(until <= ?3, false)
             FROM log CROSS JOIN shelf USING (shelf) CROSS JOIN origin USING (origin)
             WHERE seq BETWEEN ?1 AND ?2 AND log.origin <> {NOTES} ORDER BY seq",
        ))?;
        let mut rows = q.query(params![seqs.start(), seqs.end(), now()])?;
        let (mut all, mut size, mut last) = (Vec::new(), 0, *seqs.end());
        while let Some(r) = rows.next()? {
            let mut l = Line {
                origin: r.get(1)?,
                n: r.get(2)?,
                id: r.get(3)?,
                kind: r.get(4)?,
                target: r.get(5)?,
                space: r.get(6)?,
                thread: r.get(7)?,
                who: r.get(8)?,
                at: r.get(9)?,
                saved: r.get(10)?,
                key: r.get(11)?,
                meta: r.get(12)?,
                text: r.get(13)?,
                until: r.get(14)?,
            };
            if r.get(15)? {
                l.strip();
            }
            size += l.bytes();
            all.push(l);
            if size >= bytes {
                last = r.get(0)?;
                break;
            }
        }
        Ok((all, last))
    }

    /// How many of these lines are memories, and how many have to do with forgetting one. That takes the
    /// line that says so, and those of what is forgotten, which tell what else is a version of it.
    pub(crate) fn count(&self, lines: &BTreeMap<Id, Ranges>) -> Result<(u64, u64)> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT count(*) FILTER (WHERE kind < 2 AND text IS NOT NULL), count(*) FILTER (WHERE kind = 2),
                    count(*) FILTER (WHERE kind < 2 AND text IS NULL)
             FROM log
             WHERE origin = (SELECT origin FROM origin WHERE id = ?) AND n BETWEEN ? AND ?",
        )?;
        let (mut memories, mut forgets, mut forgotten) = (0, 0, 0);
        for (origin, ranges) in lines {
            for r in ranges.iter() {
                let row = |r: &Row| Ok((r.get::<_, u64>(0)?, r.get::<_, u64>(1)?, r.get::<_, u64>(2)?));
                let (m, f, g) = q.query_row(params![origin, r.start(), r.end()], row)?;
                (memories, forgets, forgotten) = (memories + m, forgets + f, forgotten + g);
            }
        }
        Ok((memories, forgets.max(forgotten)))
    }
}
