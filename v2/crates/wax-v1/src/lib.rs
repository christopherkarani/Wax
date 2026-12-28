//! Reads the stores of Wax 1, to bring what is in them into Wax 2. It never changes them.
//!
//! What counts is what Wax 1 itself would still show: not what was deleted, replaced or forgotten,
//! nor its notes to itself. Every text is checked against the hash that was saved with it, so
//! nothing that is damaged gets through. What is left out is named, as it may have been brought in
//! earlier.

mod bytes;
mod facts;
mod file;

use file::{Frame, Role, sha256, slice};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fmt,
    path::Path,
};

#[derive(Debug)]
pub enum Error {
    /// This is not a store of Wax 1.
    Other,
    /// It is from a newer version of Wax 1 than those that were released when this was written.
    Newer(u16),
    /// A part of the file that everything else depends on cannot be read.
    Damaged(&'static str),
    /// It was written to all the time.
    Busy,
    Io(std::io::Error),
}
impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Other => write!(f, "this is not a store of Wax 1"),
            Self::Newer(v) => {
                write!(f, "this store has the format {}.{}, which is not known here", v >> 8, v & 255)
            }
            Self::Damaged(what) => write!(f, "this store is damaged: {what} cannot be read"),
            Self::Busy => write!(f, "this store is being written to; try again later"),
            Self::Io(e) => e.fmt(f),
        }
    }
}
impl std::error::Error for Error {}
impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}

/// Who a memory is from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum From1 {
    User,
    Agent,
    File,
}

/// Something that Wax 1 remembers.
#[derive(Clone, Debug, PartialEq)]
pub struct Memory {
    /// Its own name, which stays the same as long as it exists, in every copy of the store.
    pub key: String,
    /// If words were cut out of it, this tells what is left from what it was before.
    pub cut: Option<String>,
    pub text: String,
    pub from: From1,
    /// When it was said, in milliseconds since 1970.
    pub at: i64,
    /// When it is over, if it is only meant to be kept until then.
    pub until: Option<i64>,
    /// The person it is about, in a store that several people share.
    pub user: Option<String>,
    /// The name of a project, or the folder that it is in.
    pub project: Option<String>,
    pub session: Option<String>,
    /// Everything else that Wax 1 noted down about it.
    pub notes: BTreeMap<String, String>,
}

/// Why something is left out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Why {
    /// It was deleted or forgotten.
    Forgotten,
    /// It was corrected since, or is not true any more, or was only meant to be kept until some day
    /// that is over.
    Over,
    /// It is damaged, or not a text.
    Unreadable,
}

/// What there is in a store.
#[derive(Clone, Debug, PartialEq)]
pub enum Found {
    Memory(Memory),
    /// Something that Wax 1 would not show, with the [`key`](Memory::key) that it had when it still
    /// did, if that is known.
    Gone(Option<String>, Why),
}

/// Hands everything in a store to `each`: the memories, the oldest first, then the facts, and then
/// what is gone.
pub fn read<E: From<Error>>(
    path: &Path,
    now: i64,
    mut each: impl FnMut(Found) -> Result<(), E>,
) -> Result<(), E> {
    let mut shown = HashSet::new();
    let mut gone = Vec::new();
    let mut hand = |memory: Memory| {
        shown.insert(memory.key.clone());
        each(Found::Memory(memory))
    };
    // While Wax 1 writes to the store, something may move just before it is read. Then the hash is
    // wrong, so look where it is now.
    let mut again: Option<HashSet<Id>> = None;
    let mut facts = true;
    for more in (0..3).rev() {
        let mut stored = file::open(path)?;
        let changes = Changes::of(&stored.frames);
        let latest = latest(&stored.frames);
        let mut wrong = HashSet::new();
        // Nothing that Wax 1 wrote has more in it than there is in the file.
        let mut budget = stored.file.metadata().map_err(Error::Io)?.len().saturating_mul(4);
        for (n, frame) in stored.frames.iter().enumerate().filter(|(_, f)| is_memory(f)) {
            let id = id(frame);
            // If words were cut out of a memory, it was saved again without them.
            if latest.get(&id).is_some_and(|l| l.1 != n) || again.as_ref().is_some_and(|a| !a.contains(&id)) {
                continue;
            }
            if frame.deleted || changes.forgotten.contains(&id) {
                gone.push((Some(hex(&id)), Why::Forgotten));
                continue;
            }
            let ends = [
                number(frame, "wax.expires_at_ms"),
                number(frame, "wax.fact.valid_to_ms"),
                changes.ended.get(&id).copied(),
            ];
            let until = ends.into_iter().flatten().min();
            if frame.replaced || until.is_some_and(|t| t <= now) {
                gone.push((Some(hex(&id)), Why::Over));
                continue;
            }
            budget = budget.checked_sub(frame.place.len).ok_or(Error::Damaged("its table of contents"))?;
            let bytes = slice(&mut stored.file, frame.place.at, frame.place.len)?;
            let Some(bytes) = bytes.filter(|b| frame.plain && sha256(b) == frame.place.hash) else {
                wrong.insert(id);
                continue;
            };
            let cuts = changes.cuts.get(&id).map_or(&[][..], Vec::as_slice);
            let text = text(bytes, &frame.meta, cuts);
            if !text.trim().is_empty() {
                let cut = !cuts.is_empty() || frame.meta.contains_key("wax.redact.applied");
                let cut = cut.then(|| hex(&sha256(text.as_bytes())[..16]));
                hand(memory(frame, hex(&id), cut, text, until))?;
            }
        }
        if facts {
            let found = match &stored.words {
                Some(words) => facts::facts(&mut stored.file, words)?,
                None => None,
            };
            facts = found.is_none();
            for f in found.into_iter().flatten() {
                if f.over || f.until.is_some_and(|t| t <= now) {
                    gone.push((Some(f.key), Why::Over));
                    continue;
                }
                let Some(text) = f.text else {
                    gone.push((Some(f.key), Why::Unreadable));
                    continue;
                };
                let notes = BTreeMap::from([("kind".into(), "fact".into())]);
                let (cut, user, project, session) = (None, None, None, None);
                let (key, from, at, until) = (f.key, From1::Agent, f.at, f.until);
                hand(Memory { key, cut, text, from, at, until, user, project, session, notes })?;
            }
        }
        if wrong.is_empty() && !facts {
            break;
        }
        if more == 0 || !stored.changed(path) {
            gone.extend(wrong.iter().map(|id| (Some(hex(id)), Why::Unreadable)));
            gone.extend(facts.then_some((None, Why::Unreadable)));
            break;
        }
        again = Some(wrong);
    }
    for (key, why) in gone {
        // A fact may have ended and begun again at once, and what Wax 1 shows is not gone.
        if key.as_ref().is_none_or(|k| !shown.contains(k)) {
            each(Found::Gone(key, why))?;
        }
    }
    Ok(())
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Whether this is something that was saved, and not a part of it or a note of Wax 1 to itself.
fn is_memory(f: &Frame) -> bool {
    // A summary that was made of another one, or something about a picture or a film.
    let other = ["wax.", "system.", "photo.", "video."];
    let kind = f.kind.as_deref().unwrap_or("");
    f.role == Role::Document
        && f.part_of.is_none()
        && kind != "surrogate"
        && !other.iter().any(|o| kind.starts_with(o))
}

/// Every memory has one, which is the same in all copies of it.
type Id = [u8; 16];

fn parse(id: &str) -> Option<Id> {
    let hex: Vec<u8> = id.bytes().filter(|&b| b != b'-').collect();
    if hex.len() != 32 || !hex.iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    u128::from_str_radix(std::str::from_utf8(&hex).ok()?, 16).ok().map(u128::to_be_bytes)
}

fn own_id(f: &Frame) -> Option<Id> {
    parse(f.meta.get("wax.id")?)
}

/// Before memories had ids of their own, theirs came from what never changes about them.
fn id(f: &Frame) -> Id {
    if let Some(id) = own_id(f) {
        return id;
    }
    fn add(all: &mut Vec<u8>, b: &[u8]) {
        all.extend((b.len() as u64).to_le_bytes());
        all.extend(b);
    }
    let mut all = b"wax.memory-id.v1".to_vec();
    all.extend(f.time.to_le_bytes());
    add(&mut all, f.meta.get("wax.content.hash").map_or(&f.hash[..], |h| h.as_bytes()));
    all.extend((f.meta.len() as u64).to_le_bytes());
    for (key, value) in &f.meta {
        add(&mut all, key.as_bytes());
        add(&mut all, value.as_bytes());
    }
    let hash = sha256(&all);
    let mut id: Id = std::array::from_fn(|i| hash[i]);
    id[6] = id[6] & 0x0F | 0x80;
    id[8] = id[8] & 0x3F | 0x80;
    id
}

/// What was written down later about memories, by their ids.
#[derive(Default)]
struct Changes {
    forgotten: HashSet<Id>,
    /// When it stopped being true.
    ended: HashMap<Id, i64>,
    /// Bytes that were taken out of the text.
    cuts: HashMap<Id, Vec<(usize, usize)>>,
}
impl Changes {
    fn of(frames: &[Frame]) -> Self {
        let mut all = Self::default();
        for f in frames.iter().filter(|f| f.role == Role::System) {
            let Some(id) = f.meta.get("wax.target").and_then(|t| parse(t)) else { continue };
            match f.kind.as_deref() {
                Some("wax.forget") => _ = all.forgotten.insert(id),
                Some("wax.close") => {
                    let end = number(f, "wax.fact.valid_to_ms").unwrap_or(i64::MIN);
                    all.ended.entry(id).and_modify(|e| *e = end.min(*e)).or_insert(end);
                }
                Some("wax.redact") => {
                    let cut = f.meta.get("wax.redact.range").and_then(|r| range(r));
                    all.cuts.entry(id).or_default().extend(cut);
                }
                _ => {}
            }
        }
        all
    }
}

/// Of memories that were saved again under the same id, with words blanked out, the one that
/// counts: how many bytes are blank, and its place.
fn latest(frames: &[Frame]) -> HashMap<Id, (usize, usize)> {
    let mut all = HashMap::new();
    for (n, f) in frames.iter().enumerate().filter(|(_, f)| is_memory(f)) {
        let Some(id) = own_id(f) else { continue };
        let cuts = f.meta.get("wax.redact.applied").map_or("", String::as_str);
        let found = (length(cuts.split(',').filter_map(range).collect()), n);
        all.entry(id).and_modify(|best| *best = found.max(*best)).or_insert(found);
    }
    all
}

fn number(f: &Frame, key: &str) -> Option<i64> {
    f.meta.get(key)?.parse().ok()
}

fn range(text: &str) -> Option<(usize, usize)> {
    let (a, b) = text.split_once('-')?;
    let (a, b) = (a.parse().ok()?, b.parse().ok()?);
    (a < b).then_some((a, b))
}

/// How much these are together. They may overlap.
fn length(mut ranges: Vec<(usize, usize)>) -> usize {
    ranges.sort_unstable();
    let (mut sum, mut done) = (0, 0);
    for (a, b) in ranges {
        sum += b.saturating_sub(a.max(done));
        done = done.max(b);
    }
    sum
}

/// The text as it was saved, but without what was cut out of it.
fn text(mut bytes: Vec<u8>, meta: &BTreeMap<String, String>, cuts: &[(usize, usize)]) -> String {
    for &(a, b) in cuts {
        let end = b.min(bytes.len());
        if let Some(cut) = bytes.get_mut(a..end) {
            cut.fill(b' ');
        }
    }
    if let Some(added) = meta.get("wax.relative_dates.insertions")
        && let Some(before) = without_dates(&bytes, added)
    {
        bytes = before;
    }
    // Wax 1 shows what is no text in this way too.
    let text = String::from_utf8_lossy(&bytes).into_owned();
    let gaps = !cuts.is_empty() || meta.contains_key("wax.redact.applied");
    let close = |line: &str| line.split(' ').filter(|w| !w.is_empty()).collect::<Vec<_>>().join(" ");
    if gaps { text.split('\n').map(close).collect::<Vec<_>>().join("\n") } else { text }
}

/// Wax 1 wrote the date after words such as "yesterday", as in "yesterday (2026-03-01)". `added`
/// says how long the text was before, and then where each date is and how long it is.
fn without_dates(bytes: &[u8], added: &str) -> Option<Vec<u8>> {
    let (len, dates) = added.split_once(':')?;
    let (mut before, mut done) = (Vec::with_capacity(bytes.len()), 0);
    for date in dates.split(',') {
        let (at, size) = date.split_once('+')?;
        let (at, size): (usize, usize) = (at.parse().ok()?, size.parse().ok()?);
        let end = at.checked_add(size)?;
        let date = bytes.get(at..end)?;
        if !(date.starts_with(b" (") && date.ends_with(b")")) {
            return None;
        }
        before.extend(bytes.get(done..at)?);
        done = end;
    }
    before.extend(&bytes[done..]);
    (len.parse() == Ok(before.len())).then_some(before)
}

fn memory(f: &Frame, key: String, cut: Option<String>, mut text: String, until: Option<i64>) -> Memory {
    let mut notes = f.meta.clone();
    let mut take = |keys: &[&str]| {
        let found: Vec<String> = keys.iter().filter_map(|&k| notes.remove(k)).collect();
        found.into_iter().find(|v| !v.trim().is_empty())
    };
    let created = take(&["wax.created_at_ms"]).and_then(|t| t.parse().ok()).filter(|&t| t > 0);
    let said = take(&["wax.corpus.source_timestamp_ms"]).and_then(|t| t.parse().ok()).filter(|&t| t > 0);
    let saved = created.unwrap_or(f.time);
    let said = said.or_else(|| said_at(f.meta.get("wax.observed_at")?, saved));
    let project = take(&["wax.project", "project", "wax.repo"]);
    // The conversation in the program that it was saved from, or else what Wax 1 called a session.
    let session = take(&["wax.host_session", "session_id"]);
    let user = take(&["wax.user"]);
    if let Some(tasks) = take(&["pending_tasks"]) {
        text.push_str("\n\nStill to do:");
        for task in tasks.lines().filter(|t| !t.trim().is_empty()) {
            text.push_str("\n- ");
            text.push_str(task.trim());
        }
    }
    // These are about the bytes in the old store, or are said in another way here.
    take(&["wax.content.hash", "wax.relative_dates.insertions", "wax.redact.applied"]);
    take(&["wax.expires_at_ms", "wax.fact.valid_to_ms"]);
    let is = |key: &str, value: &str| f.meta.get(key).is_some_and(|v| v == value);
    // An agent could say of anything that the user had said it, and kept that when it corrected
    // something. Whatever has one of these was saved by an agent.
    let agent = ["wax.memory_type", "wax.durability", "wax.host", "wax.replaces"];
    let agent = agent.iter().any(|&k| f.meta.contains_key(k));
    let from = if !agent && (is("wax.role", "user") || is("wax.fact.author", "person")) {
        From1::User
    } else if f.meta.contains_key("source_kind") {
        From1::File
    } else {
        From1::Agent
    };
    for (key, value) in [("kind", &f.kind), ("title", &f.title), ("uri", &f.uri)] {
        if let Some(v) = value {
            notes.entry(key.into()).or_insert_with(|| v.clone());
        }
    }
    Memory { key, cut, text, from, at: said.unwrap_or(saved), until, user, project, session, notes }
}

/// When something was said, from a day such as `2023-08-22` or a time such as
/// `2023-08-22T17:00:00-07:00`. If there is only a day, this is the middle of it, unless the memory
/// was saved on that day.
fn said_at(when: &str, saved: i64) -> Option<i64> {
    const DAY: i64 = 24 * 60 * 60 * 1000;
    let (day, time) = when.split_at_checked(10)?;
    let two =
        |s: &str| (s.len() == 2 && s.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse::<i64>().ok())?;
    let [y, m, d]: [&str; 3] = day.split('-').collect::<Vec<_>>().try_into().ok()?;
    let (y, m, d) = (two(y.get(..2)?)? * 100 + two(y.get(2..)?)?, two(m)?, two(d)?);
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) {
        return None;
    }
    // Years that begin in March, so that a leap day is the last one.
    let (y, m) = if m > 2 { (y, m - 3) } else { (y - 1, m + 9) };
    let days =
        y * 365 + y.div_euclid(4) - y.div_euclid(100) + y.div_euclid(400) + (m * 153 + 2) / 5 + d - 719_469;
    let start = days * DAY;
    if time.is_empty() {
        let near = (start - DAY / 2..start + DAY * 3 / 2).contains(&saved);
        return Some(if near { saved } else { start + DAY / 2 });
    }
    let time = time.strip_prefix(['T', 't', ' '])?;
    let minutes = |t: &str| Some((two(t.get(..2)?)? * 60 + two(t.get(t.len() - 2..)?)?) * 60_000);
    let at = start + minutes(time.get(..5)?)? + time.get(6..8).and_then(two).unwrap_or(0) * 1000;
    let zone = time.rfind(['+', '-']).map(|n| (time.as_bytes()[n] == b'+', &time[n + 1..]));
    Some(match zone {
        Some((true, z)) => at - minutes(z)?,
        Some((false, z)) => at + minutes(z)?,
        None => at,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// These are from the tests of Wax 1.
    #[test]
    fn ids() {
        let id = |time, hash, meta: &[(&str, &str)]| {
            let meta = meta.iter().map(|&(k, v)| (k.to_owned(), v.to_owned())).collect();
            let place = file::Place { at: 0, len: 0, hash };
            let (kind, uri, title, part_of) = (None, None, None, None);
            let (plain, role, deleted, replaced) = (true, Role::Document, false, false);
            super::id(&Frame {
                time,
                kind,
                place,
                plain,
                hash,
                uri,
                title,
                meta,
                role,
                part_of,
                deleted,
                replaced,
            })
        };
        let is = |id: Id, text: &str| assert_eq!(Some(id), parse(text));
        let hash = std::array::from_fn(|i| i as u8);
        let meta = [("source", "chat"), ("naïve", "é")];
        is(id(1_700_000_000_123, hash, &meta), "d4dc2f60-46ab-8914-a8d3-8042e69106c3");
        is(id(5, hash, &[("wax.content.hash", "abc123")]), "b41d54f3-020e-84a0-8bd4-fa22a0d7dfa8");
        is(
            id(5, hash, &[("wax.id", "D4DC2F60-46AB-8914-A8D3-8042E69106C3")]),
            "d4dc2f60-46ab-8914-a8d3-8042e69106c3",
        );
    }

    #[test]
    fn times() {
        let noon = 1_692_705_600_000;
        assert_eq!(said_at("2023-08-22", 0), Some(noon));
        assert_eq!(said_at("2023-08-22", noon + 5), Some(noon + 5));
        assert_eq!(said_at("1970-01-01T00:00:00Z", 0), Some(0));
        assert_eq!(said_at("2024-02-29T00:00:00Z", 0), Some(1_709_164_800_000));
        assert_eq!(said_at("2023-08-22T05:00:00.250-07:00", 0), Some(noon));
        assert_eq!(said_at("2023-08-22T14:00:01+0200", 0), Some(noon + 1000));
        for no in ["", "2023-8-22", "2023-13-01", "2023-08-22Tsoon", "2023-08-22T1é", "yesterday, or so"] {
            assert_eq!(said_at(no, 0), None, "{no}");
        }
    }

    #[test]
    fn dates_and_cuts() {
        let meta = |s: &str| BTreeMap::from([("wax.relative_dates.insertions".to_owned(), s.to_owned())]);
        let dated = b"I went yesterday (21 Aug 2023) and today (22 Aug 2023).".to_vec();
        let whole = "I went yesterday and today.";
        assert_eq!(text(dated.clone(), &meta("27:16+14,40+14"), &[]), whole);
        // It says something that cannot be, so the text stays as it is.
        for no in ["26:16+14,40+14", "27:17+14", "27:40+14,16+14", "27:16+99", "27", ":", "27:1+0"] {
            assert!(text(dated.clone(), &meta(no), &[]).contains("(21 Aug 2023)"), "{no}");
        }
        assert_eq!(text(dated, &meta("27:16+14,40+14"), &[(2, 6), (90, 99)]), "I yesterday and today.");
        assert_eq!(text(b"Caf\xE9 au lait".to_vec(), &BTreeMap::new(), &[]), "Caf\u{FFFD} au lait");
        assert_eq!(length(vec![(5, 9), (0, 3), (1, 2), (8, usize::MAX), (0, 3)]), usize::MAX - 2);
    }
}
