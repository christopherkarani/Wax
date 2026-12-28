//! The facts that Wax 1 kept as "this one, that relation, that value". They are in a few tables of
//! its index of words.

use crate::{
    Error,
    file::{Run, fit, sha256},
    hex,
};
use rusqlite::{Connection, MAIN_DB, types::Value};
use std::{
    fs::File,
    time::{Duration, Instant},
};

/// Reading the facts of an honest store takes a moment, but one can be made that takes forever.
const LONGEST: Duration = Duration::from_secs(60);

pub struct Fact {
    pub key: String,
    /// `None` if the value is not a text or a number.
    pub text: Option<String>,
    pub at: i64,
    /// When it stops being true, if that is known.
    pub until: Option<i64>,
    /// Whether Wax 1 does not say so any more.
    pub over: bool,
}

/// All facts there ever were, or `None` if they cannot be read.
pub fn facts(file: &mut File, runs: &[Run]) -> Result<Option<Vec<Fact>>, Error> {
    if runs.is_empty() {
        return Ok(Some(Vec::new()));
    }
    let Some(mut whole) = database(file, runs)? else { return Ok(None) };
    // It says that its newest pages may be in a file next to it. They never are, and SQLite cannot
    // look for one here.
    if let Some(mode) = whole.get_mut(18..20) {
        mode.fill(1);
    }
    Ok(query(&whole).ok())
}

fn database(file: &mut File, runs: &[Run]) -> Result<Option<Vec<u8>>, Error> {
    let mut whole = Vec::new();
    if !fit(runs.iter().map(|r| &r.place), file.metadata()?.len()) {
        return Ok(None);
    }
    for (n, run) in runs.iter().enumerate() {
        let Some(bytes) = run.read(file)? else { return Ok(None) };
        if n == 0 {
            whole = bytes;
        } else if change(&mut whole, &bytes, run.whole).is_none() {
            return Ok(None);
        }
    }
    Ok(Some(whole))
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

fn query(whole: &[u8]) -> rusqlite::Result<Vec<Fact>> {
    let mut db = Connection::open_in_memory()?;
    db.deserialize_read_exact(MAIN_DB, whole, whole.len(), true)?;
    // Nothing in the file gets to say what else is run, or for how long.
    db.execute_batch("PRAGMA trusted_schema = OFF; PRAGMA query_only = ON;")?;
    let end = Instant::now() + LONGEST;
    db.progress_handler(10_000, Some(move || Instant::now() > end))?;
    let tables = "SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND rootpage > 0
                  AND name IN ('sm_fact_span', 'sm_fact', 'sm_entity', 'sm_predicate')";
    match db.query_row(tables, [], |r| r.get(0))? {
        // Stores from before there were facts.
        0 => return Ok(Vec::new()),
        4 => {}
        _ => return Err(rusqlite::Error::InvalidQuery),
    }
    let has = |table: &str| {
        let column = "SELECT count(*) > 0 FROM pragma_table_info(?) WHERE name = 'version_relation'";
        db.query_row(column, [table], |r| r.get::<_, bool>(0))
    };
    // Says of what kind it is. One is that something is not so any more, which is no fact by itself.
    let kind = match (has("sm_fact_span")?, has("sm_fact")?) {
        (true, _) => "t.version_relation",
        (_, true) => "f.version_relation",
        _ => "0",
    };
    let mut q = db.prepare(&format!(
        "SELECT s.key, p.key,
                CASE f.object_kind
                    WHEN 1 THEN f.object_text
                    WHEN 2 THEN f.object_int
                    WHEN 3 THEN f.object_real
                    WHEN 4 THEN iif(f.object_bool, 'yes', 'no')
                    WHEN 6 THEN strftime('%Y-%m-%d %H:%M', f.object_time_ms / 1000, 'unixepoch')
                    WHEN 7 THEN o.key
                END,
                t.system_from_ms, t.valid_to_ms, t.system_to_ms IS NOT NULL
         FROM sm_fact_span t
         JOIN sm_fact f USING (fact_id)
         JOIN sm_entity s ON s.entity_id = f.subject_entity_id
         JOIN sm_predicate p USING (predicate_id)
         LEFT JOIN sm_entity o ON o.entity_id = f.object_entity_id
         WHERE {kind} != 3
         ORDER BY t.span_id"
    ))?;
    let found = q.query_map([], |r| {
        let (subject, relation, value): (String, String, Value) = (r.get(0)?, r.get(1)?, r.get(2)?);
        let (at, until, over): (i64, _, _) = (r.get(3)?, r.get(4)?, r.get(5)?);
        let value = match value {
            Value::Text(t) => Some(t),
            Value::Integer(n) => Some(n.to_string()),
            Value::Real(n) => Some(n.to_string()),
            _ => None,
        };
        let hash = sha256(format!("{subject}\0{relation}\0{value:?}").as_bytes());
        let key = format!("fact:{at}:{}", hex(&hash[..16]));
        let relation = relation.replace('_', " ");
        // This is what Wax 1 called whoever it belonged to.
        let owner = subject == "wax.owner";
        let text = value.map(|v| match owner {
            true => format!("The user's {relation} is {v}"),
            false => format!("{subject} {relation} {v}"),
        });
        Ok(Fact { key, text, at, until, over })
    })?;
    found.collect()
}
