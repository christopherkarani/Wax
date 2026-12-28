//! What a search looks at: the open segments, and what is not in one yet.

use crate::{
    Error, Result, Store,
    merge::Held,
    segments::{Broken, ROW, Row},
};
use rusqlite::{Connection, Transaction};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    fs::File,
    path::Path,
    sync::Arc,
};
use wax_core::{
    index::{Gone, Part},
    segment::{Aligned, Bytes, Damaged, Segment},
};

#[derive(Clone)]
pub(crate) struct Loaded {
    pub file: String,
    pub first: u64,
    pub last: u64,
    pub segment: Segment,
    pub gone: Gone,
}

/// The index at one moment. It does not change while it is held, whatever is saved meanwhile.
#[derive(Clone, Default)]
pub struct View {
    pub(crate) segments: Vec<Arc<Loaded>>,
    /// Entries that are not in a segment file yet, and how many of the files come before them.
    /// Nearly always these are the newest, but one from a damaged file may be older.
    fresh: Vec<(usize, Segment)>,
    none_gone: Gone,
}

impl View {
    /// All that can be searched, in log order.
    pub fn parts(&self) -> Vec<Part<'_>> {
        let mut parts: Vec<_> =
            self.segments.iter().map(|s| Part { segment: &s.segment, gone: &s.gone }).collect();
        for (at, segment) in self.fresh.iter().rev() {
            parts.insert(*at, Part { segment, gone: &self.none_gone });
        }
        parts
    }
    /// The number of passages, with those that are gone.
    pub fn passages(&self) -> usize {
        self.parts().iter().map(|p| p.segment.len()).sum()
    }
}

/// The connection for reading, and what it has read so far.
pub(crate) struct Reader {
    pub db: Connection,
    known: Known,
    /// Which conversation is on a shelf. That never changes.
    pub talks: HashMap<u32, Option<u64>>,
    /// Which lines are here, as far as that is known.
    pub held: Held,
}

/// What is known of the store. Asking again only costs something when something changed.
#[derive(Default)]
struct Known {
    /// SQLite's own count of the changes made through other connections.
    version: Option<i64>,
    view: Arc<View>,
    /// Entries that were replaced or forgotten, and how far into the log that is known.
    ended: BTreeSet<u64>,
    ended_to: u64,
    /// The rows not in a segment yet, by entry and number, and how far they were read.
    rows: BTreeMap<(u64, i64), Row>,
    rows_to: i64,
}

impl Reader {
    pub fn new(db: Connection) -> Self {
        Self { db, known: Known::default(), talks: HashMap::new(), held: Held::default() }
    }
}

pub(crate) fn open_segment(path: &Path) -> Result<std::result::Result<Segment, Damaged>> {
    let file = match File::open(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Err(Damaged("it is missing"))),
        file => file?,
    };
    if file.metadata()?.len() == 0 {
        return Ok(Err(Damaged("it is empty")));
    }
    Ok(Segment::open(bytes_of(file)?))
}

#[cfg(not(target_family = "wasm"))]
fn bytes_of(file: File) -> Result<Bytes> {
    // SAFETY: a segment file is written under another name, moved into place, and never changed
    // after that. It may be deleted, which leaves the map as it is.
    Ok(Arc::new(unsafe { memmap2::Mmap::map(&file)? }))
}
/// In a browser a file cannot be a part of memory, only be copied there.
#[cfg(target_family = "wasm")]
fn bytes_of(file: File) -> Result<Bytes> {
    Ok(Arc::new(Aligned::read(file)?))
}

impl Store {
    /// The index as it is now, with everything the model has read, by any process.
    pub fn view(&self) -> Result<Arc<View>> {
        self.same_file()?;
        // What cannot be used is taken out, and its entries are read again.
        for _ in 0..100 {
            match self.look()? {
                Ok(view) => return Ok(view),
                Err(broken) => self.rebuild(&broken)?,
            }
        }
        Err(Error::Invalid("the index files cannot be read, even new ones"))
    }

    fn look(&self) -> Result<std::result::Result<Arc<View>, Broken>> {
        let mut r = self.reader();
        let version = r.db.pragma_query_value(None, "data_version", |x| x.get(0))?;
        if r.known.version == Some(version) {
            return Ok(Ok(r.known.view.clone()));
        }
        // If this stops halfway, start from nothing the next time.
        let mut known = std::mem::take(&mut r.known);
        // One transaction, so that everything is from the same moment.
        let t = r.db.transaction()?;
        self.same_codes(&t)?;
        if let Err(broken) = self.learn(&mut known, &t)? {
            return Ok(Err(broken));
        }
        t.commit()?;
        known.version = Some(version);
        let view = known.view.clone();
        r.known = known;
        Ok(Ok(view))
    }

    fn learn(&self, k: &mut Known, t: &Transaction) -> Result<std::result::Result<(), Broken>> {
        let mut news = Vec::new();
        let mut q = t.prepare_cached("SELECT ended, seq FROM log WHERE ended > ? ORDER BY ended")?;
        let mut rows = q.query([k.ended_to])?;
        while let Some(row) = rows.next()? {
            k.ended_to = row.get(0)?;
            news.push(row.get::<_, u64>(1)?);
        }
        news.sort_unstable();
        k.ended.extend(&news);

        let mut segments: Vec<Arc<Loaded>> = Vec::new();
        let mut q = t.prepare_cached("SELECT file, first, last FROM segment ORDER BY first")?;
        let mut rows = q.query([])?;
        while let Some(row) = rows.next()? {
            let (file, first, last): (String, u64, u64) = (row.get(0)?, row.get(1)?, row.get(2)?);
            if segments.last().is_some_and(|s| s.last >= first) {
                return Ok(Err(Broken::Segment(file)));
            }
            let (mut loaded, gone): (Arc<Loaded>, Vec<u64>) =
                match k.view.segments.iter().find(|s| s.file == file) {
                    Some(s) => {
                        let within =
                            news.partition_point(|&e| e < first)..news.partition_point(|&e| e <= last);
                        (s.clone(), news[within].to_vec())
                    }
                    None => match open_segment(&self.folder.join("index").join(&file))? {
                        Ok(segment) if segment.model() == self.codes.model => {
                            let l = Loaded { file, first, last, segment, gone: Gone::default() };
                            (Arc::new(l), k.ended.range(first..=last).copied().collect())
                        }
                        _ => return Ok(Err(Broken::Segment(file))),
                    },
                };
            if !gone.is_empty() {
                let l = Arc::make_mut(&mut loaded);
                for e in gone {
                    l.segment.find(e).for_each(|i| l.gone.add(&l.segment, i));
                }
            }
            segments.push(loaded);
        }

        let mut q = t.prepare_cached(&format!("{ROW} WHERE row > ? ORDER BY row"))?;
        let mut rows = q.query([k.rows_to])?;
        while let Some(row) = rows.next()? {
            k.rows_to = row.get(0)?;
            let row = match Row::read(row)? {
                Ok(row) => row,
                Err(broken) => return Ok(Err(broken)),
            };
            k.rows.insert((row.seq, k.rows_to), row);
        }
        // Rows known from before may have gone into a segment, and even come out of it again as new
        // rows, all since the last look.
        let mut q = t.prepare_cached("SELECT seq, row FROM pending ORDER BY seq")?;
        let there =
            q.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<rusqlite::Result<BTreeSet<_>>>()?;
        let before = |seq: u64| segments.partition_point(|s| s.first <= seq);
        k.rows.retain(|at, _| there.contains(at) && !k.ended.contains(&at.0));
        let rows: Vec<&Row> = k.rows.values().collect();
        let fresh = rows
            .chunk_by(|a, b| before(a.seq) == before(b.seq))
            .map(|rows| {
                let passages: Vec<_> = rows.iter().map(|r| r.passage()).collect();
                let data = Segment::build(&passages, self.codes.vocabulary, self.codes.model);
                let made = Segment::open(Arc::new(Aligned::new(&data)));
                (before(rows[0].seq), made.expect("a segment that was just made is sound"))
            })
            .collect();
        k.view = Arc::new(View { segments, fresh, none_gone: Gone::default() });
        Ok(Ok(()))
    }
}
