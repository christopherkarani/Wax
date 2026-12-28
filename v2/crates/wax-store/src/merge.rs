//! Making copies of a store the same again.
//!
//! Every entry of a log is a line that can go to another copy. All copies come to the same result once
//! they have the same lines, in whichever order they came:
//!
//! - What is forgotten is forgotten in every version, also in those that come later or from a copy
//!   that did not know yet.
//! - If copies have corrected a memory in different ways, the last correction counts. The others are
//!   older versions of it.
//! - If copies have saved something under the same key, it is one memory: the first of them, unless one
//!   was corrected.
//! - Of what the user said about whether something is a rule, the last word counts.

use crate::{
    Id, LONGEST, Result, Store, Who,
    log::{Version, clean_later, erase, marked, note_rules, now, origin, shelf, versions},
    ranges::Ranges,
};
use rusqlite::{OptionalExtension, Row, Transaction, params};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de::Error as _};
use std::{collections::BTreeMap, ops::RangeInclusive};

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
    /// Takes that out.
    pub fn strip(&mut self) {
        (self.text, self.meta) = (None, None);
    }
    /// Whether this version of Wax can have written it. If not, nothing must be made of it.
    pub fn is_sound(&self) -> bool {
        let text = |t: &String| !t.trim().is_empty() && t.len() <= LONGEST;
        (0..=3).contains(&self.kind)
            && (0..=3).contains(&self.who)
            && self.n > 0
            && self.n <= i64::MAX as u64
            && self.target.is_some() == (self.kind > 0)
            && self.text.as_ref().is_none_or(|t| self.is_memory() && text(t))
            && self.meta.as_ref().is_none_or(|m| serde_json::from_str::<serde::de::IgnoredAny>(m).is_ok())
    }
}

/// What came of merging.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Merged {
    /// Memories that were not here, and can be found now.
    pub new: usize,
    /// Memories that were here and are erased now.
    pub erased: usize,
    /// Lines that were not here, about memories or not.
    pub new_lines: usize,
    /// Lines that could not be put in, because another one has their number.
    pub left_out: usize,
}

/// Puts lines of other copies into the log. They have to be [sound](Line::is_sound).
pub(crate) fn merge(t: &Transaction, this: &str, lines: &[&Line]) -> Result<Merged> {
    let mut done = Merged::default();
    for l in lines {
        let from = origin_of(t, l.origin)?;
        let taken = "SELECT seq FROM log WHERE origin = ? AND n = ?";
        let taken: Option<u64> =
            t.prepare_cached(taken)?.query_row(params![from, l.n], |r| r.get(0)).optional()?;
        let find = "SELECT seq, kind < 2 AND text IS NULL, origin.id FROM log JOIN origin USING (origin)
                    WHERE log.id = ?";
        let row = |r: &Row| Ok((r.get(0)?, r.get(1)?, r.get(2)?));
        let known: Option<(u64, bool, Id)> = t.prepare_cached(find)?.query_row([l.id], row).optional()?;
        if let Some((seq, erased, before)) = known {
            if erased && l.has_text() {
                // The other copy did not know, and has shared the text.
                note_text(t, seq)?;
            }
            // It was given another number since. The later one counts.
            if taken.is_none() && l.origin > before {
                t.prepare_cached("UPDATE log SET origin = ?, n = ? WHERE seq = ?")?
                    .execute(params![from, l.n, seq])?;
            }
            continue;
        }
        if let Some(seq) = taken {
            // This store was set back to how it was some time ago, such as with a snapshot of the whole
            // computer, and has given the same numbers again since.
            let ours = "SELECT 1 FROM origin WHERE origin = ? AND file = ?";
            if !t.prepare_cached(ours)?.exists(params![from, this])? {
                // Another one was. It gives its new entries other numbers once it notices.
                done.left_out += 1;
                continue;
            }
            let to = match origin(t, this)? {
                Some(o) if o != from => o,
                _ => crate::log::new_origin(t, this)?,
            };
            t.prepare_cached(
                "UPDATE log SET origin = ?1, n = (SELECT ifnull(max(n), 0) + 1 FROM log WHERE origin = ?1)
                 WHERE seq = ?2",
            )?
            .execute(params![to, seq])?;
        }
        let shelf = shelf(t, &l.space, &l.thread, Who::from_number(l.who))?;
        // Without the text, until it is clear that nobody has forgotten it.
        t.prepare_cached(
            "INSERT INTO log (id, origin, n, kind, target, shelf, at, saved, key, meta, until)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        )?
        .execute(params![
            l.id,
            from,
            l.n,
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
        match (l.kind, l.target) {
            (2, Some(target)) => {
                for v in versions(t, target)?.iter().filter(|v| v.text) {
                    erase(t, v, seq)?;
                    done.erased += 1;
                }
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

/// Finds the place of a memory that has just come among the versions of it that are here.
fn merge_memory(t: &Transaction, l: &Line, seq: u64, done: &mut Merged) -> Result<()> {
    let end = |v: Option<u64>| -> Result<()> {
        t.prepare_cached("UPDATE log SET ended = ? WHERE seq = ?")?.execute([Some(seq), v])?;
        t.prepare_cached("DELETE FROM todo WHERE seq = ?")?.execute([v])?;
        Ok(())
    };
    let all = versions(t, l.id)?;
    let forgotten = all.iter().any(|v| v.forgotten);
    if forgotten || l.text.is_none() {
        end(Some(seq))?;
        if l.has_text() {
            note_text(t, seq)?;
        }
        for v in all.iter().filter(|v| forgotten && v.text) {
            erase(t, v, seq)?;
            done.erased += 1;
        }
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
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT id, first, last FROM origin JOIN
               (SELECT origin, min(n) AS first, max(n) AS last FROM
                 (SELECT origin, n, n - row_number() OVER (PARTITION BY origin ORDER BY n) AS gap FROM log)
                GROUP BY origin, gap) USING (origin)",
        )?;
        let mut held: BTreeMap<Id, Ranges> = BTreeMap::new();
        let mut rows = q.query([])?;
        while let Some(r) = rows.next()? {
            held.entry(r.get(0)?).or_default().add(r.get(1)?..=r.get(2)?);
        }
        Ok(held)
    }

    /// Lines of one origin, in order, until they have about this many bytes.
    pub(crate) fn lines(&self, origin: Id, range: RangeInclusive<u64>, bytes: usize) -> Result<Vec<Line>> {
        let r = self.reader();
        // What is over is not to go anywhere, even if nobody has erased it yet.
        let mut q = r.db.prepare_cached(
            "SELECT n, log.id, kind, target, space, thread, who, at, saved, key, meta, text, until,
                    kind < 2 AND ifnull(until <= ?4, false)
             FROM log JOIN shelf USING (shelf)
             WHERE origin = (SELECT origin FROM origin WHERE id = ?1) AND n BETWEEN ?2 AND ?3 ORDER BY n",
        )?;
        let mut rows = q.query(params![origin, range.start(), range.end(), now()])?;
        let (mut all, mut size) = (Vec::new(), 0);
        while size < bytes
            && let Some(r) = rows.next()?
        {
            let mut l = Line {
                origin,
                n: r.get(0)?,
                id: r.get(1)?,
                kind: r.get(2)?,
                target: r.get(3)?,
                space: r.get(4)?,
                thread: r.get(5)?,
                who: r.get(6)?,
                at: r.get(7)?,
                saved: r.get(8)?,
                key: r.get(9)?,
                meta: r.get(10)?,
                text: r.get(11)?,
                until: r.get(12)?,
            };
            if r.get(13)? {
                l.strip();
            }
            size += 300 + [&l.key, &l.meta, &l.text].into_iter().flatten().map(String::len).sum::<usize>();
            all.push(l);
        }
        Ok(all)
    }

    /// How many of these lines are memories, and how many say to forget one.
    pub(crate) fn count(&self, lines: &BTreeMap<Id, Ranges>) -> Result<(u64, u64)> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT count(*) FILTER (WHERE kind < 2 AND text IS NOT NULL), count(*) FILTER (WHERE kind = 2) FROM log
             WHERE origin = (SELECT origin FROM origin WHERE id = ?) AND n BETWEEN ? AND ?",
        )?;
        let (mut memories, mut forgets) = (0, 0);
        for (origin, ranges) in lines {
            for r in ranges.iter() {
                let row = |r: &Row| Ok((r.get::<_, u64>(0)?, r.get::<_, u64>(1)?));
                let (m, f) = q.query_row(params![origin, r.start(), r.end()], row)?;
                (memories, forgets) = (memories + m, forgets + f);
            }
        }
        Ok((memories, forgets))
    }
}
