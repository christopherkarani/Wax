//! The facts that Wax 1 kept as "this one, that relation, that value". They are in a few tables of
//! its index of words.

use crate::{
    Error,
    file::{Hash, Run, sha256, slice},
};
use rusqlite::{Connection, MAIN_DB};
use std::fs::File;

pub struct Fact {
    pub text: String,
    pub at: i64,
}

/// The facts that are still true at `now`. `None` if they cannot be read.
pub fn facts(file: &mut File, runs: &[Run], now: i64) -> Result<Option<Vec<Fact>>, Error> {
    if runs.is_empty() {
        return Ok(Some(Vec::new()));
    }
    let Some(mut whole) = database(file, runs)? else { return Ok(None) };
    // It says that its newest pages may be in a file next to it. They never are, and SQLite cannot
    // look for one here.
    if let Some(mode) = whole.get_mut(18..20) {
        mode.fill(1);
    }
    Ok(query(&whole, now).ok())
}

fn database(file: &mut File, runs: &[Run]) -> Result<Option<Vec<u8>>, Error> {
    let mut whole = Vec::new();
    for (n, run) in runs.iter().enumerate() {
        let Some(bytes) = slice(file, run.place.at, run.place.len)? else { return Ok(None) };
        if sum(&bytes, run.pieces) != Some(run.place.hash) {
            return Ok(None);
        }
        if n == 0 {
            whole = bytes;
        } else if change(&mut whole, &bytes, run.whole).is_none() {
            return Ok(None);
        }
    }
    Ok(Some(whole))
}

fn sum(bytes: &[u8], pieces: Option<u32>) -> Option<Hash> {
    let Some(size) = pieces else { return Some(sha256(bytes)) };
    if size < 64 << 10 {
        return None;
    }
    if bytes.is_empty() {
        return Some(sha256(&sha256(bytes)));
    }
    let all: Vec<u8> = bytes.chunks(size as usize).flat_map(sha256).collect();
    Some(sha256(&all))
}

/// Puts the pages of a run in their places.
fn change(whole: &mut Vec<u8>, run: &[u8], len: u64) -> Option<()> {
    let mut b = crate::bytes::Bytes(run);
    if b.take(4)? != b"WLXD" {
        return None;
    }
    b.take(4)?;
    let (page, count) = (b.u32()? as usize, b.u32()? as usize);
    if b.u64()? != len || len > whole.len() as u64 + run.len() as u64 {
        return None;
    }
    whole.resize(len as usize, 0);
    let mut places = crate::bytes::Bytes(b.take(count.checked_mul(4)?)?);
    for _ in 0..count {
        let at = (places.u32()? as usize).checked_mul(page)?;
        whole.get_mut(at..at.checked_add(page)?)?.copy_from_slice(b.take(page)?);
    }
    Some(())
}

fn query(whole: &[u8], now: i64) -> rusqlite::Result<Vec<Fact>> {
    let mut db = Connection::open_in_memory()?;
    db.deserialize_read_exact(MAIN_DB, whole, whole.len(), true)?;
    // Nothing in the file gets to say what else is run.
    db.execute_batch("PRAGMA trusted_schema = OFF; PRAGMA query_only = ON;")?;
    let table = "SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = 'sm_fact_span'";
    if db.query_row(table, [], |r| r.get::<_, i64>(0))? == 0 {
        return Ok(Vec::new());
    }
    let column = "SELECT count(*) FROM pragma_table_info('sm_fact_span') WHERE name = 'version_relation'";
    // The first versions had no facts that say that something is not so any more.
    let how = if db.query_row(column, [], |r| r.get::<_, i64>(0))? == 0 { "0" } else { "t.version_relation" };
    let mut q = db.prepare(&format!(
        "SELECT s.key, p.key,
                CASE f.object_kind
                    WHEN 1 THEN f.object_text
                    WHEN 2 THEN CAST(f.object_int AS TEXT)
                    WHEN 3 THEN CAST(f.object_real AS TEXT)
                    WHEN 4 THEN iif(f.object_bool, 'yes', 'no')
                    WHEN 6 THEN strftime('%Y-%m-%d %H:%M', f.object_time_ms / 1000, 'unixepoch')
                    WHEN 7 THEN o.key
                END,
                t.system_from_ms
         FROM sm_fact_span t
         JOIN sm_fact f USING (fact_id)
         JOIN sm_entity s ON s.entity_id = f.subject_entity_id
         JOIN sm_predicate p USING (predicate_id)
         LEFT JOIN sm_entity o ON o.entity_id = f.object_entity_id
         WHERE t.system_to_ms IS NULL AND (t.valid_to_ms IS NULL OR t.valid_to_ms > ?1) AND {how} != 3
         ORDER BY t.span_id"
    ))?;
    let found = q.query_map([now], |r| {
        let (subject, relation, value): (String, String, Option<String>) = (r.get(0)?, r.get(1)?, r.get(2)?);
        let (relation, at) = (relation.replace('_', " "), r.get(3)?);
        Ok(value.map(|v| {
            // This is what Wax 1 called whoever it belonged to.
            let owner = subject == "wax.owner";
            let text = if owner {
                format!("The user's {relation} is {v}")
            } else {
                format!("{subject} {relation} {v}")
            };
            Fact { text, at }
        }))
    })?;
    found.filter_map(Result::transpose).collect()
}
