//! The file of a Wax 1 store, in any of its formats (1.0 to 3.1).
//!
//! It begins with two header pages, of which the newer one counts, and a log of what was written
//! since the last commit, which goes around in a ring. A commit adds a table of contents at the end,
//! which lists every frame (one text with its metadata) and says where its bytes are.

use crate::{Error, bytes::Bytes};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs::File,
    io::{Read, Seek, SeekFrom},
};

const PAGE: usize = 4096;
/// The formats of the versions that were released.
const KNOWN: [u16; 4] = [0x0100, 0x0200, 0x0300, 0x0301];
const FOOTER: usize = 64;
/// How far from the end a commit is looked for that no header page knows of.
const TAIL: u64 = 32 << 20;
/// What comes before each record in the log.
const RECORD: u64 = 48;

pub type Hash = [u8; 32];

pub fn sha256(bytes: &[u8]) -> Hash {
    Sha256::digest(bytes).into()
}

/// Bytes of the file, and what they should hash to.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Place {
    pub at: u64,
    pub len: u64,
    pub hash: Hash,
}

/// One text that Wax 1 wrote down, or part of one, or a note to itself.
#[derive(Clone, Debug, PartialEq)]
pub struct Frame {
    pub time: i64,
    pub kind: Option<String>,
    pub place: Place,
    /// Whether the bytes are kept as they are, and not made smaller.
    pub plain: bool,
    /// Of the bytes before they were made smaller. The same as in `place` for all others.
    pub hash: Hash,
    pub uri: Option<String>,
    pub title: Option<String>,
    pub meta: BTreeMap<String, String>,
    pub role: Role,
    pub part_of: Option<u64>,
    pub deleted: bool,
    pub replaced: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Document,
    Part,
    Blob,
    System,
}
impl Role {
    fn of(n: u8) -> Option<Self> {
        Some(match n {
            0 => Self::Document,
            1 => Self::Part,
            2 => Self::Blob,
            3 => Self::System,
            _ => return None,
        })
    }
}

/// A part of the index of words, which is an SQLite database.
#[derive(Clone, Debug, PartialEq)]
pub struct Run {
    pub place: Place,
    /// How long the database is once this one is applied.
    pub whole: u64,
    /// If the hash is one of the hashes of pieces, how long those are.
    pub pieces: Option<u32>,
}

/// What a store held when it was opened.
pub struct Stored {
    pub file: File,
    pub frames: Vec<Frame>,
    /// The first one is the whole database, and each of the others changes some of its pages.
    pub words: Vec<Run>,
}

struct Page {
    newer: u64,
    commit: u64,
    footer: u64,
    /// Where the log is, and how long it is.
    log: u64,
    ring: u64,
    /// Where in the log the records begin that may not be part of a commit.
    since: u64,
    contents: Hash,
    /// A footer that this page names besides its own.
    other: Option<u64>,
    /// Commits up to this one may have been left behind by a crash, so they do not count unless a
    /// page names them.
    fence: u64,
}

struct Footer {
    at: u64,
    commit: u64,
    /// The last record of the log that is part of the commit.
    applied: u64,
    contents: Vec<u8>,
}

/// Reads what a store holds now, without changing the file or locking it.
pub fn open(mut file: File) -> Result<Stored, Error> {
    // Wax 1 may be writing to it. A page or a commit that is read halfway does not have the right
    // hash, so then try again.
    for _ in 0..20 {
        let before = slice(&mut file, 0, 2 * PAGE as u64)?;
        match pages(&mut file).and_then(|p| read(&mut file, &p)) {
            Ok((frames, words)) => return Ok(Stored { file, frames, words }),
            Err(Error::Damaged(why)) if slice(&mut file, 0, 2 * PAGE as u64)? == before => {
                return Err(Error::Damaged(why));
            }
            Err(Error::Damaged(_)) => std::thread::sleep(std::time::Duration::from_millis(20)),
            Err(e) => return Err(e),
        }
    }
    Err(Error::Busy)
}

/// So many bytes from there, or `None` if the file ends before.
pub fn slice(file: &mut File, at: u64, len: u64) -> Result<Option<Vec<u8>>, Error> {
    let end = file.metadata()?.len();
    if at.checked_add(len).is_none_or(|e| e > end) {
        return Ok(None);
    }
    let mut bytes = vec![0; len as usize];
    file.seek(SeekFrom::Start(at))?;
    match file.read_exact(&mut bytes) {
        Ok(()) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => Ok(None),
        Err(e) => Err(e.into()),
    }
}

/// The header pages that are whole, the newer one first.
fn pages(file: &mut File) -> Result<Vec<Page>, Error> {
    let mut pages = Vec::new();
    let mut other = None;
    for n in 0..2 {
        let Some(bytes) = slice(file, n * PAGE as u64, PAGE as u64)? else { continue };
        if !bytes.starts_with(b"WAX1") {
            continue;
        }
        let mut blank = bytes.clone();
        blank[104..136].fill(0);
        if sha256(&blank) != bytes[104..136] {
            other.get_or_insert(Error::Damaged("its beginning"));
            continue;
        }
        let version = u16::from_le_bytes([bytes[4], bytes[5]]);
        if !KNOWN.contains(&version) {
            return Err(Error::Newer(version));
        }
        pages.extend(page(&bytes));
    }
    pages.sort_by_key(|p| std::cmp::Reverse(p.newer));
    if pages.is_empty() {
        return Err(other.unwrap_or(Error::Other));
    }
    Ok(pages)
}

fn page(bytes: &[u8]) -> Option<Page> {
    let at = |n: usize| Bytes(&bytes[n..]).u64();
    let known = &bytes[136..144] == b"WALSNAP1" && at(200)? & 1 == 1;
    let fenced = &bytes[208..216] == b"WAXFENC1";
    Some(Page {
        newer: at(8)?,
        commit: at(16)?,
        footer: at(24)?,
        log: at(32)?,
        ring: at(40)?,
        since: at(56)?,
        contents: Bytes(&bytes[72..]).hash()?,
        other: if known { at(160) } else { None },
        fence: if fenced { at(216)? } else { 0 },
    })
}

fn read(file: &mut File, pages: &[Page]) -> Result<(Vec<Frame>, Vec<Run>), Error> {
    let page = &pages[0];
    let end = file.metadata()?.len();
    let mut found = Vec::new();
    let named = footer(file, page.footer)?;
    // Every commit is written after the one before, so nothing is newer than one that ends the file.
    let newest = named.as_ref().is_some_and(|f| {
        f.commit == page.commit && f.contents.ends_with(&page.contents) && f.at + FOOTER as u64 == end
    });
    found.extend(named);
    if !newest {
        if let Some(at) = page.other.filter(|&at| at != page.footer) {
            found.extend(footer(file, at)?.filter(|f| f.commit > page.fence));
        }
        found.extend(last_footer(file, end, page)?);
        if found.is_empty()
            && let Some(older) = pages.get(1)
        {
            found.extend(footer(file, older.footer)?);
        }
    }
    found.sort_by_key(|f| std::cmp::Reverse(f.commit));
    for f in found {
        if let Some((mut frames, words)) = contents(&f.contents) {
            unfinished(file, page, f.applied, &mut frames)?;
            return Ok((frames, words));
        }
    }
    Err(Error::Damaged("its table of contents"))
}

/// The commit that ends there, if its table of contents is whole.
fn footer(file: &mut File, at: u64) -> Result<Option<Footer>, Error> {
    let Some(bytes) = slice(file, at, FOOTER as u64)? else { return Ok(None) };
    let mut b = Bytes(&bytes);
    let parts = (|| Some((b.take(8)?, b.u64()?, b.hash()?, b.u64()?, b.u64()?)))();
    let Some((b"WAX1FOOT", len, hash, commit, applied)) = parts else { return Ok(None) };
    let Some(start) = at.checked_sub(len).filter(|_| len >= 32) else { return Ok(None) };
    // The hash is written there too, so most of what is no commit needs no hashing.
    if slice(file, at - 32, 32)?.as_deref() != Some(&hash) {
        return Ok(None);
    }
    let Some(contents) = slice(file, start, len)? else { return Ok(None) };
    let mut sum = Sha256::new();
    sum.update(&contents[..contents.len() - 32]);
    sum.update([0; 32]);
    let whole = hash == *sum.finalize();
    Ok(whole.then_some(Footer { at, commit, applied, contents }))
}

/// The last commit near the end of the file. A header page that was not written in time, or was
/// lost, may not know of it.
fn last_footer(file: &mut File, end: u64, page: &Page) -> Result<Option<Footer>, Error> {
    let start = end.saturating_sub(TAIL);
    let Some(bytes) = slice(file, start, end - start)? else { return Ok(None) };
    let places = bytes.windows(8).enumerate().rev().filter(|(_, w)| w == b"WAX1FOOT");
    for (n, _) in places {
        let at = start + n as u64;
        if let Some(f) = footer(file, at)?
            && (f.commit > page.fence || at == page.footer)
        {
            return Ok(Some(f));
        }
    }
    Ok(None)
}

fn contents(bytes: &[u8]) -> Option<(Vec<Frame>, Vec<Run>)> {
    let mut b = Bytes(bytes);
    if b.u64()? != 1 {
        return None;
    }
    let mut n = 0;
    let frames = b.list(|b| {
        let frame = (b.u64()? == n).then(|| frame(b))??;
        n += 1;
        Some(frame)
    })?;
    // What follows is only needed for the facts, which are not worth losing the rest for.
    Some((frames, words(&mut b).unwrap_or_default()))
}

fn frame(b: &mut Bytes) -> Option<Frame> {
    let time = b.i64()?;
    b.maybe(Bytes::i64)?;
    let kind = b.maybe(Bytes::text)?;
    b.maybe(Bytes::text)?;
    let (at, len, hash) = (b.u64()?, b.u64()?, b.hash()?);
    let (uri, title) = (b.maybe(Bytes::text)?, b.maybe(Bytes::text)?);
    let plain = b.u8()? == 0;
    b.maybe(Bytes::u64)?;
    let stored = b.maybe(Bytes::hash)?;
    let meta = b.maybe(Bytes::pairs)?.unwrap_or_default();
    // The text to search in, tags, labels and dates.
    b.maybe(Bytes::blob)?;
    b.pairs()?;
    b.list(Bytes::blob)?;
    b.list(Bytes::blob)?;
    let role = Role::of(b.u8()?)?;
    let part_of = b.maybe(Bytes::u64)?;
    b.maybe(Bytes::u32)?;
    b.maybe(Bytes::u32)?;
    b.maybe(Bytes::blob)?;
    let deleted = b.u8()? != 0;
    b.maybe(Bytes::u64)?;
    let replaced = b.maybe(Bytes::u64)?.is_some();
    let place = Place { at, len, hash: stored.unwrap_or(hash) };
    Some(Frame { time, kind, place, plain, hash, uri, title, meta, role, part_of, deleted, replaced })
}

fn words(b: &mut Bytes) -> Option<Vec<Run>> {
    let tag = b.u8()?;
    if tag == 0 {
        return Some(Vec::new());
    }
    b.u64()?;
    if tag == 1 {
        let (at, len, hash) = (b.u64()?, b.u64()?, b.hash()?);
        return Some(vec![Run { place: Place { at, len, hash }, whole: len, pieces: None }]);
    }
    if tag > 3 {
        return None;
    }
    b.u32()?;
    b.u32()?;
    b.list(|b| {
        let place = Place { at: b.u64()?, len: b.u64()?, hash: b.hash()? };
        b.u64()?;
        let whole = b.u64()?;
        let pieces = if tag == 3 { b.maybe(Bytes::u32)? } else { None };
        Some(Run { place, whole, pieces })
    })
}

/// Adds what was written to the log since the commit. If Wax 1 was stopped at a bad moment, the
/// last of it may be damaged. Then Wax 1 would leave that out too.
fn unfinished(file: &mut File, page: &Page, applied: u64, frames: &mut Vec<Frame>) -> Result<(), Error> {
    let ring = page.ring;
    if ring < RECORD || page.since > ring {
        return Ok(());
    }
    let (mut at, mut walked, mut last) = (page.since % ring, 0, 0);
    while walked < ring {
        let left = ring - at;
        if left < RECORD {
            (at, walked) = (0, walked + left);
            continue;
        }
        let Some(start) = page.log.checked_add(at) else { break };
        let Some(head) = slice(file, start, RECORD)? else { break };
        let mut b = Bytes(&head);
        let (Some(n), Some(len), Some(flags), Some(hash)) = (b.u64(), b.u32(), b.u32(), b.hash()) else {
            break;
        };
        let size = RECORD + len as u64;
        let filler = flags & 1 == 1;
        if n <= last || size > left || filler && size != left {
            break;
        }
        if !filler {
            let Some(record) = slice(file, start + RECORD, len as u64)? else { break };
            if sha256(&record) != hash || n > applied && !apply(file, &record, frames)? {
                break;
            }
        }
        last = n;
        (at, walked) = ((at + size) % ring, walked + size);
    }
    Ok(())
}

/// Does what one record of the log says. `false` if that is not possible.
fn apply(file: &mut File, record: &[u8], frames: &mut Vec<Frame>) -> Result<bool, Error> {
    let mut b = Bytes(record);
    let known = |n: Option<u64>| n.map(|n| n as usize).filter(|&n| n < frames.len());
    match b.u8() {
        Some(1) if b.u64() == Some(frames.len() as u64) => {
            let Some(frame) = added(&mut b) else { return Ok(false) };
            // The bytes are written before the record, but may not have reached the disk.
            let bytes = slice(file, frame.place.at, frame.place.len)?;
            let whole = bytes.is_some_and(|b| sha256(&b) == frame.place.hash);
            if whole {
                frames.push(frame);
            }
            return Ok(whole);
        }
        Some(2) => {
            let Some(n) = known(b.u64()) else { return Ok(false) };
            frames[n].deleted = true;
        }
        Some(3) => {
            let (Some(old), Some(_)) = (known(b.u64()), known(b.u64())) else { return Ok(false) };
            frames[old].replaced = true;
        }
        // What a text means as numbers, which this version works out by itself.
        Some(4 | 5) => {}
        _ => return Ok(false),
    }
    Ok(true)
}

fn added(b: &mut Bytes) -> Option<Frame> {
    let time = b.i64()?;
    let (uri, title, kind) = (b.maybe(Bytes::text)?, b.maybe(Bytes::text)?, b.maybe(Bytes::text)?);
    b.maybe(Bytes::text)?;
    b.pairs()?;
    b.list(Bytes::blob)?;
    b.list(Bytes::blob)?;
    let role = Role::of(b.maybe(Bytes::u8)?.unwrap_or(0))?;
    let part_of = b.maybe(Bytes::u64)?;
    b.maybe(Bytes::u32)?;
    b.maybe(Bytes::u32)?;
    b.maybe(Bytes::blob)?;
    let deleted = b.maybe(Bytes::u8)?.unwrap_or(0) != 0;
    b.maybe(Bytes::u64)?;
    let replaced = b.maybe(Bytes::u64)?.is_some();
    b.maybe(Bytes::blob)?;
    let meta = b.maybe(Bytes::pairs)?.unwrap_or_default();
    let (at, len) = (b.u64()?, b.u64()?);
    let plain = b.u8()? == 0;
    b.u64()?;
    let (hash, stored) = (b.hash()?, b.hash()?);
    let place = Place { at, len, hash: stored };
    Some(Frame { time, kind, place, plain, hash, uri, title, meta, role, part_of, deleted, replaced })
}
