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
    path::Path,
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

/// A part of the index of words, which is an SQLite database, or of the other index.
#[derive(Clone, Debug, PartialEq)]
pub struct Run {
    pub place: Place,
    /// If the hash is one of the hashes of pieces, how long those are.
    pub pieces: Option<u32>,
    /// The commit that wrote it.
    pub commit: u64,
    /// How long the database is once this one is applied.
    pub whole: u64,
}
impl Run {
    /// Its bytes, if they are what was written.
    pub fn read(&self, file: &mut File) -> Result<Option<Vec<u8>>, Error> {
        let bytes = slice(file, self.place.at, self.place.len)?;
        Ok(bytes.filter(|b| self.sum(b) == Some(self.place.hash)))
    }

    fn sum(&self, bytes: &[u8]) -> Option<Hash> {
        let Some(size) = self.pieces else { return Some(sha256(bytes)) };
        if size < 64 << 10 {
            return None;
        }
        if bytes.is_empty() {
            return Some(sha256(&sha256(bytes)));
        }
        let all: Vec<u8> = bytes.chunks(size as usize).flat_map(sha256).collect();
        Some(sha256(&all))
    }
}

/// Whether these fit in the file side by side, as all that Wax 1 wrote do. If not, somebody made
/// this file to keep its reader busy.
pub fn fit<'a>(places: impl IntoIterator<Item = &'a Place>, end: u64) -> bool {
    places.into_iter().try_fold(0_u64, |sum, p| sum.checked_add(p.len)).is_some_and(|sum| sum <= end)
}

/// What a store held when it was opened.
pub struct Stored {
    pub file: File,
    pub frames: Vec<Frame>,
    /// The first one is the whole database, and each of the others changes some of its pages.
    /// `None` if it does not say what they are.
    pub words: Option<Vec<Run>>,
    /// The two pages that it began with.
    head: Option<Vec<u8>>,
}
impl Stored {
    /// Whether Wax 1 has written to it since, so that something may have moved.
    pub fn changed(&self, path: &Path) -> bool {
        let now = File::open(path).map_err(Error::Io).and_then(|mut f| head(&mut f));
        now.is_ok_and(|h| h != self.head)
    }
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

/// What a table of contents lists.
struct Contents {
    frames: Vec<Frame>,
    /// The indexes: of words, and of what texts mean.
    words: Option<Vec<Run>>,
    meaning: Option<Vec<Run>>,
}

fn head(file: &mut File) -> Result<Option<Vec<u8>>, Error> {
    slice(file, 0, 2 * PAGE as u64)
}

/// Reads what a store holds now, without changing the file or locking it.
pub fn open(path: &Path) -> Result<Stored, Error> {
    let mut file = File::open(path)?;
    // Wax 1 may be writing to it. A page or a commit that is read halfway does not have the right
    // hash, so then try again.
    for _ in 0..20 {
        let head = self::head(&mut file)?;
        match pages(&mut file).and_then(|p| read(&mut file, &p[0])) {
            Ok(Contents { frames, words, .. }) => return Ok(Stored { file, frames, words, head }),
            Err(Error::Damaged(why)) if self::head(&mut file)? == head => return Err(Error::Damaged(why)),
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

fn read(file: &mut File, page: &Page) -> Result<Contents, Error> {
    let end = file.metadata()?.len();
    // A file can be made so that hashing whatever looks like a commit would take forever.
    let mut budget = 2 * end + (64 << 20);
    let mut found = Vec::new();
    let named = footer(file, page.footer, &mut budget)?;
    // Every commit is written after the one before, so nothing is newer than one that ends the file.
    let newest = named.as_ref().is_some_and(|f| {
        f.commit == page.commit && f.contents.ends_with(&page.contents) && f.at + FOOTER as u64 == end
    });
    found.extend(named);
    if !newest {
        if let Some(at) = page.other.filter(|&at| at != page.footer) {
            found.extend(footer(file, at, &mut budget)?.filter(|f| f.commit > page.fence));
        }
        found.extend(last_footer(file, end, page, &mut budget)?);
    }
    found.sort_by_key(|f| std::cmp::Reverse((f.commit, f.at == page.footer, f.at)));
    found.dedup_by_key(|f| f.at);
    let sure = |f: &Footer| f.at == page.footer && f.commit == page.commit;
    // How many frames there are for sure.
    let known = found.iter().find(|f| sure(f)).and_then(|f| contents(&f.contents)).map(|c| c.frames.len());
    for f in found {
        let Some(mut contents) = contents(&f.contents) else { break };
        if sure(&f) || written(file, &contents, f.commit, known, end)? {
            unfinished(file, page, f.applied, &mut contents.frames)?;
            return Ok(contents);
        }
    }
    Err(Error::Damaged("its table of contents"))
}

/// Whether all of a commit reached the disk. That is certain only once a page names it, which is
/// the last thing that Wax 1 writes.
fn written(
    file: &mut File,
    contents: &Contents,
    commit: u64,
    known: Option<usize>,
    end: u64,
) -> Result<bool, Error> {
    let runs = contents.words.iter().chain(&contents.meaning).flatten().filter(|r| r.commit == commit);
    let frames = contents.frames.get(known.unwrap_or(usize::MAX)..).unwrap_or_default();
    if !fit(runs.clone().map(|r| &r.place).chain(frames.iter().map(|f| &f.place)), end) {
        return Ok(false);
    }
    for run in runs {
        if run.read(file)?.is_none() {
            return Ok(false);
        }
    }
    for Frame { place, .. } in frames.iter().filter(|f| f.place.len > 0) {
        if slice(file, place.at, place.len)?.is_none_or(|b| sha256(&b) != place.hash) {
            return Ok(false);
        }
    }
    Ok(true)
}

/// The commit that ends there, if its table of contents is whole.
fn footer(file: &mut File, at: u64, budget: &mut u64) -> Result<Option<Footer>, Error> {
    let Some(bytes) = slice(file, at, FOOTER as u64)? else { return Ok(None) };
    let mut b = Bytes(&bytes);
    let parts = (|| Some((b.take(8)?, b.u64()?, b.hash()?, b.u64()?, b.u64()?)))();
    let Some((b"WAX1FOOT", len, hash, commit, applied)) = parts else { return Ok(None) };
    let Some(start) = at.checked_sub(len).filter(|_| len >= 32) else { return Ok(None) };
    let Some(rest) = budget.checked_sub(PAGE as u64) else { return Ok(None) };
    *budget = rest;
    // The hash is written there too, so most of what is no commit needs no hashing.
    if slice(file, at - 32, 32)?.as_deref() != Some(&hash) {
        return Ok(None);
    }
    let Some(rest) = budget.checked_sub(len) else { return Ok(None) };
    *budget = rest;
    let Some(contents) = slice(file, start, len)? else { return Ok(None) };
    let mut sum = Sha256::new();
    sum.update(&contents[..contents.len() - 32]);
    sum.update([0; 32]);
    let whole = hash == *sum.finalize();
    Ok(whole.then_some(Footer { at, commit, applied, contents }))
}

/// The last commit near the end of the file. A header page that was not written in time, or was
/// lost, may not know of it.
fn last_footer(file: &mut File, end: u64, page: &Page, budget: &mut u64) -> Result<Option<Footer>, Error> {
    let start = end.saturating_sub(TAIL);
    let Some(bytes) = slice(file, start, end - start)? else { return Ok(None) };
    let places = bytes.windows(8).enumerate().rev().filter(|(_, w)| w == b"WAX1FOOT");
    for (n, _) in places {
        let at = start + n as u64;
        if let Some(f) = footer(file, at, budget)?
            && (f.commit > page.fence || at == page.footer)
        {
            return Ok(Some(f));
        }
        if *budget < PAGE as u64 {
            break;
        }
    }
    Ok(None)
}

fn contents(bytes: &[u8]) -> Option<Contents> {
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
    let words = words(&mut b);
    let meaning = words.as_ref().and_then(|_| meaning(&mut b));
    Some(Contents { frames, words, meaning })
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
        let place = place(b)?;
        b.u32()?;
        return Some(vec![Run { place, pieces: None, commit: 0, whole: place.len }]);
    }
    if tag > 3 {
        return None;
    }
    b.u32()?;
    b.u32()?;
    b.list(|b| {
        let (place, commit, whole) = (place(b)?, b.u64()?, b.u64()?);
        let pieces = if tag == 3 { b.maybe(Bytes::u32)? } else { None };
        Some(Run { place, pieces, commit, whole })
    })
}

fn meaning(b: &mut Bytes) -> Option<Vec<Run>> {
    let tag = b.u8()?;
    if tag == 0 {
        return Some(Vec::new());
    }
    b.u64()?;
    b.u32()?;
    if tag == 1 {
        let place = place(b)?;
        return Some(vec![Run { place, pieces: None, commit: 0, whole: place.len }]);
    }
    if tag > 3 {
        return None;
    }
    b.u8()?;
    b.list(|b| {
        let place = place(b)?;
        b.u64()?;
        b.u64()?;
        b.u8()?;
        let commit = b.u64()?;
        b.maybe(Bytes::hash)?;
        let pieces = if tag == 3 { b.maybe(Bytes::u32)? } else { None };
        Some(Run { place, pieces, commit, whole: place.len })
    })
}

fn place(b: &mut Bytes) -> Option<Place> {
    Some(Place { at: b.u64()?, len: b.u64()?, hash: b.hash()? })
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn store(bytes: &[u8]) -> File {
        // It has no name, so it goes when it is closed.
        let mut f = tempfile::tempfile().unwrap();
        f.write_all(bytes).unwrap();
        f
    }

    /// Wax 1 was stopped before a header page named its last commit. That one counts only if
    /// everything in it reached the disk.
    #[test]
    fn a_commit_without_a_header_page() {
        let zipped = include_bytes!("../tests/unfinished.wax.gz");
        let good = miniz_oxide::inflate::decompress_to_vec(&zipped[10..zipped.len() - 8]).unwrap();
        let look = |bytes: &[u8]| {
            let mut f = store(bytes);
            pages(&mut f).and_then(|p| read(&mut f, &p[0]))
        };
        let whole = look(&good).unwrap();
        let commit = |c: &Contents| c.words.as_ref().unwrap()[0].commit;
        let pages = pages(&mut store(&good)).unwrap();
        assert_eq!((pages[0].commit, pages[1].commit, commit(&whole)), (11, 10, 11));

        let mut torn = good.clone();
        let newer = if torn[8..16] == pages[0].newer.to_le_bytes() { 0 } else { PAGE };
        torn[newer..newer + PAGE].fill(0);
        let found = look(&torn).unwrap();
        assert!(commit(&found) == 11 && found.frames == whole.frames);
        // Without its index, it is the commit before that counts, and the log has the rest.
        let index = whole.words.as_ref().unwrap()[0].place.at as usize;
        torn[index] ^= 1;
        let found = look(&torn).unwrap();
        assert!(commit(&found) == 10 && found.frames == whole.frames);
        torn[index] ^= 1;
        // The same without one of its texts, but then the log ends there too.
        let text = whole.frames[14].place.at as usize;
        torn[text] ^= 1;
        let found = look(&torn).unwrap();
        assert!(commit(&found) == 10 && found.frames == whole.frames[..14]);
        // If a page does name it, it is not Wax 1 that was stopped.
        torn[newer..newer + PAGE].copy_from_slice(&good[newer..newer + PAGE]);
        assert!(look(&torn).unwrap().frames == whole.frames);
    }

    /// Files that somebody made to keep their reader busy.
    #[test]
    fn hostile_files_do_not_take_long() {
        let place = |len| Place { at: 0, len, hash: [0; 32] };
        assert!(fit(&[place(60), place(40)], 100) && !fit(&[place(60), place(41)], 100));
        assert!(!fit(&[place(u64::MAX), place(1)], u64::MAX));

        // Many commits that each seem to hold everything before them.
        let mut bytes = vec![0; 8 * PAGE];
        for n in 0..100_000_u64 {
            bytes.extend([7; 32]);
            let len = bytes.len() as u64;
            bytes.extend(b"WAX1FOOT");
            bytes.extend(len.to_le_bytes());
            bytes.extend([7; 32]);
            bytes.extend([n.to_le_bytes(); 2].as_flattened());
        }
        let (mut file, end) = (store(&bytes), bytes.len() as u64);
        let mut page = page(&[0; PAGE]).unwrap();
        page.newer = 1;
        let start = std::time::Instant::now();
        assert!(matches!(read(&mut file, &page), Err(Error::Damaged(_))));
        assert!(start.elapsed().as_secs() < 20, "{end} bytes took {:?}", start.elapsed());
    }
}
