//! Notes about conversations: what a language model says in few words that took many to say.
//!
//! A question about a whole project has its answer in dozens of messages, and there is never room for all of
//! them. So whoever has a language model can be [asked](Store::next_stretch) for notes about a stretch of a
//! conversation, and gives [back](Store::save_note) what it wrote. They are entries of the log by
//! [`Who::Note`], but what follows holds only for them:
//!
//! - A note rests on every message that its writer was shown, whether it says so or not. As soon as one of
//!   them is forgotten, or replaced by other words, the note is erased. The database itself sees to that,
//!   so it does not matter which way the message ended. The messages that are left are then written about again.
//! - Nobody writes twice about a message that a note rests on, not even once the user has forgotten the note
//!   itself.
//! - They stay in this copy of the store. They have an origin that others never hear of, so no other
//!   copy can have one that rests on something it does not know, or that is forgotten.
//! - Only an answer to what Wax asked for becomes a note, and nobody can correct one. It is never a rule.

use crate::{
    Entry, Error, Id, Result, Store, Who, begin,
    log::{Record, done, now, shelf, sound, write},
    ranges::Ranges,
};
use rusqlite::{Connection, OptionalExtension, Row, Transaction, params};
use std::{collections::HashMap, ops::Range, time::Duration};

/// In place of the file that other origins have.
pub(crate) const FILE: &str = "notes";
/// Which entries are notes, for whatever goes to other copies.
pub(crate) const NOTES: &str = "ifnull((SELECT origin FROM origin WHERE file = 'notes'), -1)";

pub(crate) const SCHEMA: &str = "
-- What a note was made from, both as their seq. Where there was nothing worth a note, it is below 0. Nothing here is
-- of any use to another copy.
CREATE TABLE rests (source INTEGER NOT NULL, note INTEGER NOT NULL, PRIMARY KEY (source, note)) WITHOUT ROWID;
CREATE INDEX rests_note ON rests (note);
-- The stretches of conversations that somebody was asked to write about, as the seqs of their messages in JSON.
CREATE TABLE asked (
  ticket  BLOB PRIMARY KEY,
  stretch TEXT NOT NULL UNIQUE,
  tries   INTEGER NOT NULL,
  at      INTEGER NOT NULL
) WITHOUT ROWID;
CREATE TRIGGER source_ended AFTER UPDATE OF ended ON log
WHEN old.ended IS NULL AND new.ended IS NOT NULL AND EXISTS (SELECT 1 FROM rests WHERE source = new.seq) BEGIN
  -- The same words in its place, such as from another copy that had saved them too.
  UPDATE OR IGNORE rests SET source = new.ended WHERE source = new.seq AND new.ended <> new.seq
    AND new.text = (SELECT text FROM log WHERE seq = new.ended AND kind < 2 AND ended IS NULL);
  INSERT OR IGNORE INTO purge
    SELECT note FROM rests JOIN log ON log.seq = note WHERE source = new.seq AND text IS NOT NULL;
  -- As clean_later does, or the note would stay in the journal of the database.
  INSERT OR IGNORE INTO purge
    SELECT -max(seq) FROM log WHERE EXISTS (SELECT 1 FROM rests WHERE source = new.seq);
  DELETE FROM todo WHERE seq IN (SELECT note FROM rests WHERE source = new.seq);
  DELETE FROM pending WHERE seq IN (SELECT note FROM rests WHERE source = new.seq);
  UPDATE log SET text = NULL, ended = new.ended
    WHERE seq IN (SELECT note FROM rests WHERE source = new.seq) AND text IS NOT NULL;
  DELETE FROM rests WHERE note IN (SELECT note FROM rests WHERE source = new.seq);
END;
";

/// How a conversation is cut into stretches, all in bytes of text.
#[derive(Clone, Copy, Debug)]
pub struct Cut {
    /// About how long a stretch is.
    pub full: usize,
    /// What is left at the end of a conversation is a stretch too if it is at least this long.
    pub least: usize,
    /// No message counts for more than this, because the writer does not get to see more of it.
    pub longest: usize,
    /// But only once nobody has said anything for so long.
    pub quiet: Duration,
}

/// Something to write a note about.
#[derive(Clone, Debug, PartialEq)]
pub struct Stretch {
    /// Goes with the answer.
    pub ticket: Id,
    /// What was said, in order, all in one conversation.
    pub entries: Vec<Entry>,
}

/// So long nobody else is asked for the same.
const BUSY: i64 = 10 * 60_000;
/// Who has failed so often will fail again, at least until so long after.
const TRIES: i64 = 2;
const AGAIN: i64 = 7 * 86_400_000;

/// A message that can be written about.
struct Said {
    seq: u64,
    at: i64,
    bytes: usize,
    user: bool,
    /// A note rests on it.
    noted: bool,
}

const SOURCE: &str =
    "kind < 2 AND ended IS NULL AND text IS NOT NULL AND until IS NULL AND who < 2 AND thread <> ''";

impl Store {
    /// The stretches that nobody has written about yet, those of the latest conversations first.
    fn stretches(&self, cut: &Cut) -> Result<Vec<Vec<u64>>> {
        let mut talks: HashMap<(String, String), Vec<Said>> = HashMap::new();
        {
            let r = self.reader();
            // What was corrected keeps its place in the conversation.
            let mut q = r.db.prepare_cached(&format!(
                "SELECT space, thread, seq, who = 0, octet_length(text), EXISTS (SELECT 1 FROM rests WHERE source = seq),
                   iif(kind = 0, at, (WITH RECURSIVE old(id) AS (
                       SELECT log.target UNION SELECT target FROM log AS l JOIN old USING (id) WHERE kind = 1)
                     SELECT ifnull(min(l.at), log.at) FROM log AS l JOIN old USING (id)))
                 FROM log JOIN shelf USING (shelf) WHERE {SOURCE}"
            ))?;
            let mut rows = q.query([])?;
            while let Some(r) = rows.next()? {
                let (seq, user, bytes) = (r.get(2)?, r.get(3)?, r.get::<_, usize>(4)?.min(cut.longest));
                let said = Said { seq, user, bytes, noted: r.get(5)?, at: r.get(6)? };
                talks.entry((r.get(0)?, r.get(1)?)).or_default().push(said);
            }
        }
        let now = now();
        let mut found: Vec<(i64, Vec<u64>)> = Vec::new();
        for mut said in talks.into_values() {
            said.sort_unstable_by_key(|s| (s.at, s.seq));
            let last = said.last().map_or(0, |s| s.at);
            let quiet = now.saturating_sub(last) >= cut.quiet.as_millis() as i64;
            for part in parts(&said, cut, quiet) {
                found.push((last, said[part].iter().map(|s| s.seq).collect()));
            }
        }
        // Of one conversation, the earliest stretch comes first.
        found.sort_by_key(|f| (std::cmp::Reverse(f.0), f.1.first().copied()));
        Ok(found.into_iter().map(|f| f.1).collect())
    }

    /// How many stretches there are to write about.
    pub fn stretches_left(&self, cut: &Cut) -> Result<usize> {
        let all = self.stretches(cut)?;
        let r = self.reader();
        let mut given_up =
            r.db.prepare_cached("SELECT 1 FROM asked WHERE stretch = ? AND tries >= ? AND at > ?")?;
        let mut left = 0;
        for s in &all {
            left += !given_up.exists(params![name(s), TRIES, now() - AGAIN])? as usize;
        }
        Ok(left)
    }

    /// Something to write a note about, if there is anything. The same is not given out again for ten minutes, and
    /// not at all for a week if nothing came of it twice.
    pub fn next_stretch(&self, cut: &Cut) -> Result<Option<Stretch>> {
        for seqs in self.stretches(cut)? {
            let Some(ticket) = self.ask_for(&seqs)? else { continue };
            let entries = self.entries(&seqs)?;
            // Something may have been forgotten just now. The rest is then cut in another way.
            if entries.len() == seqs.len() && entries.iter().all(|e| e.current) {
                return Ok(Some(Stretch { ticket, entries }));
            }
        }
        Ok(None)
    }

    fn ask_for(&self, seqs: &[u64]) -> Result<Option<Id>> {
        self.same_file()?;
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let (now, name) = (now(), name(seqs));
        t.execute("DELETE FROM asked WHERE at <= ?", [now - AGAIN])?;
        let find = "SELECT tries, at FROM asked WHERE stretch = ?";
        let row = |r: &Row| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?));
        let before = t.query_row(find, [&name], row).optional()?;
        if before.is_some_and(|(tries, at)| tries >= TRIES || (now - BUSY..=now).contains(&at)) {
            return Ok(None);
        }
        let ticket = Id::new(now);
        t.execute(
            "INSERT OR REPLACE INTO asked (ticket, stretch, tries, at) VALUES (?, ?, ?, ?)",
            params![ticket, name, before.map_or(0, |b| b.0) + 1, now],
        )?;
        t.commit()?;
        Ok(Some(ticket))
    }

    /// Nobody could write about a [stretch](Self::next_stretch), which says nothing about the stretch, so somebody else
    /// can be asked for it at once.
    pub fn give_back(&self, ticket: Id) -> Result<()> {
        self.same_file()?;
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let free = now() - BUSY - 1;
        t.execute("UPDATE asked SET tries = tries - 1, at = ? WHERE ticket = ?", params![free, ticket])?;
        Ok(t.commit()?)
    }

    /// Saves what somebody wrote about a [stretch](Self::next_stretch), or that there is nothing to write about it.
    /// `None` in that case, and if something in it was forgotten or corrected in the meantime, because then nothing that
    /// was made from it must stay.
    pub fn save_note(&self, ticket: Id, text: Option<&str>) -> Result<Option<Id>> {
        text.map_or(Ok(()), sound)?;
        self.same_file()?;
        let c = self.writer();
        let t = begin(&c, self.patience)?;
        let find = "SELECT stretch FROM asked WHERE ticket = ?";
        let stretch: Option<String> = t.query_row(find, [ticket], |r| r.get(0)).optional()?;
        let stretch =
            stretch.ok_or(Error::Invalid("nobody asked for this note, or somebody has written it"))?;
        t.execute("DELETE FROM asked WHERE ticket = ?", [ticket])?;
        let seqs: Vec<u64> = serde_json::from_str(&stretch).unwrap_or_default();
        let Some((space, thread, at)) = sources(&t, &seqs)? else {
            t.commit()?;
            return Ok(None);
        };
        let mut id = None;
        let mut note = -(seqs[0] as i64);
        if text.is_some() {
            let shelf = shelf(&t, &space, &thread, Who::Note)?;
            let (target, key, meta, until) = (None, None, None, None);
            let r = Record { kind: 0, target, shelf, at, key, meta, until, text, note: true };
            let (seq, new) = write(&t, &self.this, now(), r)?;
            (note, id) = (seq as i64, Some(new));
        }
        let mut rest = t.prepare_cached("INSERT INTO rests (source, note) VALUES (?, ?)")?;
        seqs.iter().try_for_each(|&s| rest.execute([s as i64, note]).map(|_| ()))?;
        drop(rest);
        done(t)?;
        Ok(id)
    }

    /// What a note was made from, as far as it is still there.
    pub fn sources_of(&self, note: Id) -> Result<Vec<Entry>> {
        let seqs: Vec<u64> = {
            let r = self.reader();
            let mut q = r.db.prepare_cached(
                "SELECT source FROM rests WHERE note = (SELECT seq FROM log WHERE id = ?) ORDER BY source",
            )?;
            q.query_map([note], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?
        };
        self.entries(&seqs)
    }

    /// The notes that were made from an entry, and go with it.
    pub fn notes_from(&self, source: Id) -> Result<Vec<Id>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(
            "SELECT id FROM rests JOIN log ON seq = note WHERE source = (SELECT seq FROM log WHERE id = ?)",
        )?;
        let ids: rusqlite::Result<_> = q.query_map([source], |r| r.get(0))?.collect();
        Ok(ids?)
    }

    /// Where notes are in the log, and what was said about them.
    pub(crate) fn seqs_of_notes(&self) -> Result<Ranges> {
        let r = self.reader();
        let mut q = r.db.prepare_cached(&format!("SELECT seq FROM log WHERE origin = {NOTES}"))?;
        let mut all = Ranges::default();
        for seq in q.query_map([], |r| r.get::<_, u64>(0))? {
            let seq = seq?;
            all.add(seq..=seq);
        }
        Ok(all)
    }

    /// How many notes there are.
    pub fn notes(&self) -> Result<u64> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT ifnull(sum(current), 0) FROM shelf WHERE who = 5")?;
        Ok(q.query_row([], |r| r.get(0))?)
    }
}

/// Names a stretch.
fn name(seqs: &[u64]) -> String {
    serde_json::to_string(seqs).expect("these are only numbers")
}

/// Cuts what was said in a conversation into stretches. `quiet` says that nobody goes on with it.
fn parts(said: &[Said], cut: &Cut, quiet: bool) -> Vec<Range<usize>> {
    let (mut found, mut start, mut size) = (Vec::new(), 0, 0);
    for (i, s) in said.iter().enumerate() {
        let enough = size >= cut.full - cut.full / 4;
        // A stretch should end with an answer.
        let ends = (enough && s.user) || size + s.bytes > cut.full + cut.full / 4;
        if s.noted || (ends && size > 0) {
            // Nothing will be said any more between these and what there is a note about.
            if size >= cut.least {
                found.push(start..i);
            }
            (start, size) = (i + s.noted as usize, 0);
        }
        size += if s.noted { 0 } else { s.bytes };
    }
    if quiet && size >= cut.least {
        found.push(start..said.len());
    }
    found
}

/// Where these messages were said, and when the last of them was. `None` if one of them has ended or there is a note
/// about it.
fn sources(t: &Transaction, seqs: &[u64]) -> Result<Option<(String, String, i64)>> {
    let mut find = t.prepare_cached(&format!(
        "SELECT space, thread, at FROM log JOIN shelf USING (shelf)
         WHERE seq = ?1 AND {SOURCE} AND NOT EXISTS (SELECT 1 FROM rests WHERE source = ?1)"
    ))?;
    let mut all: Option<(String, String, i64)> = None;
    for seq in seqs {
        let one = find.query_row([seq], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).optional()?;
        let Some((space, thread, at)) = one else { return Ok(None) };
        let last = all.map_or(at, |a: (String, String, i64)| a.2.max(at));
        all = Some((space, thread, last));
    }
    Ok(all)
}

/// How many notes were erased since this place in the log.
pub(crate) fn erased_since(c: &Connection, seq: u64) -> Result<usize> {
    let mut q = c.prepare_cached(
        "SELECT count(*) FROM log JOIN shelf USING (shelf) WHERE ended > ? AND who = 5 AND text IS NULL",
    )?;
    Ok(q.query_row([seq], |r| r.get(0))?)
}

/// The origin of notes.
pub(crate) fn origin(t: &Transaction) -> Result<i64> {
    let find = "SELECT origin FROM origin WHERE file = ?";
    if let Some(o) = t.prepare_cached(find)?.query_row([FILE], |r| r.get(0)).optional()? {
        return Ok(o);
    }
    t.execute("INSERT INTO origin (id, file) VALUES (?, ?)", params![Id::new(now()), FILE])?;
    Ok(t.last_insert_rowid())
}

#[cfg(test)]
mod tests {
    use super::*;

    const CUT: Cut = Cut { full: 100, least: 30, longest: 80, quiet: Duration::ZERO };

    fn said(all: &[(char, usize)]) -> Vec<Said> {
        let one = |(i, &(who, bytes)): (usize, &(char, usize))| Said {
            seq: i as u64 + 1,
            at: i as i64,
            bytes,
            user: who == 'u',
            noted: who == 'n',
        };
        all.iter().enumerate().map(one).collect()
    }

    #[test]
    fn cuts_before_a_question() {
        let all = said(&[('u', 20), ('a', 60), ('a', 10), ('u', 20), ('a', 80), ('u', 20), ('a', 5)]);
        assert_eq!(parts(&all, &CUT, true), [0..3, 3..5]);
        assert_eq!(parts(&all, &Cut { least: 25, ..CUT }, true), [0..3, 3..5, 5..7]);
        assert_eq!(parts(&all, &Cut { least: 25, ..CUT }, false), [0..3, 3..5], "somebody may go on");
    }

    #[test]
    fn cuts_long_answers_too() {
        let all = said(&[('u', 20), ('a', 80), ('a', 80), ('a', 80), ('a', 40)]);
        assert_eq!(parts(&all, &CUT, true), [0..2, 2..3, 3..5]);
    }

    #[test]
    fn never_reaches_over_what_there_is_a_note_about() {
        let all = said(&[('u', 20), ('a', 20), ('n', 60), ('u', 10), ('n', 60), ('u', 40)]);
        assert_eq!(parts(&all, &CUT, false), [0..2]);
        assert_eq!(parts(&all, &CUT, true), [0..2, 5..6]);
        assert_eq!(parts(&said(&[]), &CUT, true), [0..0; 0]);
        assert_eq!(parts(&said(&[('n', 50), ('n', 50)]), &CUT, true), [0..0; 0]);
    }
}
