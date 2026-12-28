//! One immutable piece of the index, laid out so that it can be used straight from a file.
//!
//! A segment holds everything needed to find a passage and nothing that is not in the log, so a
//! damaged one is thrown away and built again. Passages stay in the order they were saved.

use crate::{
    checksum,
    code::{BITS, Code},
};
use std::{fmt, fs::File, io::Read, ops::Range, sync::Arc};

/// Passages per block of the word list. Whole blocks that cannot win are skipped.
pub(crate) const BLOCK: usize = 64;
const MAGIC: &[u8; 8] = b"WAXSEG02";
const ALIGN: usize = 64;
const SECTIONS: usize = 16;
/// The marker, the number of passages, the size of the vocabulary and the model; then where each
/// section starts, where the last one ends, and the checksum of each; then the checksum of all that.
const HEADER: usize = 24 + 8 * (2 * SECTIONS + 1) + 8;

/// The parts of BM25 that do not depend on the question, worked out when a segment is built. The
/// typical length is a constant, not this store's average, so that a passage's numbers do not
/// change when its neighbours do.
const K1: f32 = 1.2;
const B: f32 = 0.75;
const TYPICAL: f32 = 64.0;

/// A passage on its way into a segment, or read back out of one.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Passage<'a> {
    /// The log entry this is part of.
    pub entry: u64,
    /// Where it sits in the entry's text, in bytes.
    pub start: u32,
    pub end: u32,
    /// The kind of thing it is, such as what the user said in one project. Searches can be limited
    /// to some shelves.
    pub shelf: u32,
    /// When the entry was said, in milliseconds since 1970.
    pub at: i64,
    pub vector: Code,
    pub pieces: &'a [u16],
    /// Which of the pieces have a code, and the codes. Others say nothing that these do not.
    pub coded: &'a [u16],
    pub codes: &'a [Code],
}

impl Passage<'_> {
    /// Whether each code belongs to a piece.
    pub fn is_sound(&self) -> bool {
        self.coded.len() == self.codes.len()
            && self.coded.is_sorted_by(|a, b| a < b)
            && self.coded.last().is_none_or(|&last| (last as usize) < self.pieces.len())
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct Damaged(pub &'static str);
impl fmt::Display for Damaged {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "an index file is damaged: {}", self.0)
    }
}
impl std::error::Error for Damaged {}

/// Bytes that start on an 8-byte boundary: a mapped file, or [`Aligned`].
pub type Bytes = Arc<dyn AsRef<[u8]> + Send + Sync>;

/// Bytes held in memory on a 64-byte boundary.
pub struct Aligned {
    chunks: Vec<Chunk>,
    len: usize,
}
#[repr(C, align(64))]
#[derive(Clone, Copy)]
struct Chunk([u8; ALIGN]);
impl Aligned {
    pub fn new(b: &[u8]) -> Self {
        let mut chunks = vec![Chunk([0; ALIGN]); b.len().div_ceil(ALIGN)];
        for (c, b) in chunks.iter_mut().zip(b.chunks(ALIGN)) {
            c.0[..b.len()].copy_from_slice(b);
        }
        Self { chunks, len: b.len() }
    }

    /// Everything in a file that was just opened.
    pub fn read(mut file: File) -> std::io::Result<Self> {
        let len = usize::try_from(file.metadata()?.len()).map_err(|_| std::io::ErrorKind::OutOfMemory)?;
        let mut chunks: Vec<Chunk> = Vec::new();
        chunks.try_reserve_exact(len.div_ceil(ALIGN))?;
        chunks.resize(len.div_ceil(ALIGN), Chunk([0; ALIGN]));
        // SAFETY: as in `as_ref`, and any bytes are a valid `Chunk`.
        file.read_exact(unsafe { std::slice::from_raw_parts_mut(chunks.as_mut_ptr().cast(), len) })?;
        Ok(Self { chunks, len })
    }
}
impl AsRef<[u8]> for Aligned {
    fn as_ref(&self) -> &[u8] {
        // SAFETY: `Chunk` is plain bytes with no padding, and `len` never exceeds what was filled.
        unsafe { std::slice::from_raw_parts(self.chunks.as_ptr().cast(), self.len) }
    }
}

/// Types stored in a segment. Any bits are a valid value of each, and none has padding.
trait Plain: Copy {}
impl Plain for u8 {}
impl Plain for u16 {}
impl Plain for u32 {}
impl Plain for u64 {}
impl Plain for i64 {}
impl Plain for [u8; 2] {}
impl Plain for [u32; 2] {}
impl Plain for Code {}

#[derive(Clone)]
pub struct Segment {
    bytes: Bytes,
    passages: usize,
    model: u64,
    at: [usize; SECTIONS + 1],
}

// The order of the sections in the file.
const ENTRY: usize = 0;
const SPAN: usize = 1;
const SHELF: usize = 2;
const WHEN: usize = 3;
const VECTOR: usize = 4;
const FIRST: usize = 5;
const PIECE: usize = 6;
const FIRST_CODE: usize = 7;
const CODED: usize = 8;
const CODE: usize = 9;
const TERM: usize = 10;
const COUNT: usize = 11;
const BLOCKS: usize = 12;
const START: usize = 13;
const POST: usize = 14;
const ONES: usize = 15;

/// Item `i` of a list that says where each thing starts and, one further on, where it ends.
fn range(starts: &[u32], i: usize) -> Range<usize> {
    starts[i] as usize..starts[i + 1] as usize
}

/// The blocks that hold one word piece.
#[derive(Clone, Copy)]
pub(crate) struct Postings<'a> {
    /// Block numbers, ascending, each with the best impact inside it.
    blocks: &'a [[u32; 2]],
    starts: &'a [u32],
    posts: &'a [[u8; 2]],
}
impl<'a> Postings<'a> {
    pub fn blocks(&self) -> impl Iterator<Item = (u32, u32)> + 'a {
        // An impact is at most 255. Anything else is damage, and must not overflow a sum.
        self.blocks.iter().map(|b| (b[0], b[1] & 255))
    }
    /// The best impact in the block at `i` of this list, and the passages there that hold the piece:
    /// position in the block, and impact.
    pub fn at(&self, i: usize) -> (u32, &'a [[u8; 2]]) {
        (self.blocks[i][1] & 255, self.posts.get(range(self.starts, i)).unwrap_or(&[]))
    }
}

impl Segment {
    /// Lays out `passages`, which must be in log order. `vocabulary` is the number of word pieces
    /// the model knows, and `model` identifies the model that made the codes.
    ///
    /// # Panics
    /// If the passages are out of order, one has codes that belong to no piece, or there are more
    /// than 2^32 pieces in all, which is about 17 million long passages. A segment made from such
    /// passages would look sound and give wrong answers.
    pub fn build(passages: &[Passage], vocabulary: usize, model: u64) -> Vec<u8> {
        let total: usize = passages.iter().map(|p| p.pieces.len()).sum();
        assert!(u32::try_from(total).is_ok(), "too many word pieces for one segment");
        assert!(passages.is_sorted_by_key(|p| p.entry), "passages are out of order");
        assert!(passages.iter().all(Passage::is_sound), "a code belongs to no piece");
        let mut found: Vec<u64> = Vec::with_capacity(total);
        let mut sorted = Vec::new();
        for (i, p) in passages.iter().enumerate() {
            sorted.clear();
            sorted.extend_from_slice(p.pieces);
            sorted.sort_unstable();
            let long = K1 * (1.0 - B + B * p.pieces.len() as f32 / TYPICAL);
            for same in sorted.chunk_by(|a, b| a == b) {
                let times = same.len() as f32;
                let impact = (times / (times + long) * 255.0 + 0.5) as u64;
                found.push((same[0] as u64) << 48 | (i as u64) << 8 | impact.clamp(1, 255));
            }
        }
        found.sort_unstable();

        let mut terms = Vec::with_capacity(vocabulary + 1);
        let mut counts = vec![0u32; vocabulary];
        let mut blocks: Vec<[u32; 2]> = Vec::new();
        let mut starts: Vec<u32> = Vec::new();
        let mut posts: Vec<[u8; 2]> = Vec::with_capacity(found.len());
        let mut last = (usize::MAX, u32::MAX);
        for f in found {
            let (term, i, impact) = ((f >> 48) as usize, (f >> 8 & 0xFF_FFFF_FFFF) as usize, f as u8);
            if term >= vocabulary {
                break; // Not a piece this model knows. The rest are larger still.
            }
            let block = (i / BLOCK) as u32;
            while terms.len() <= term {
                terms.push(blocks.len() as u32);
            }
            if last != (term, block) {
                last = (term, block);
                blocks.push([block, 0]);
                starts.push(posts.len() as u32);
            }
            let top = blocks.last_mut().unwrap();
            top[1] = top[1].max(impact as u32);
            posts.push([(i % BLOCK) as u8, impact]);
            counts[term] += 1;
        }
        terms.resize(vocabulary + 1, blocks.len() as u32);
        starts.push(posts.len() as u32);

        let starts_of = |long: fn(&Passage) -> usize| {
            let mut n = 0;
            let ends = passages.iter().map(move |p| {
                n += long(p) as u32;
                n
            });
            std::iter::once(0).chain(ends).map(u32::to_le_bytes)
        };

        let mut w = Writer::new(passages.len(), vocabulary, model);
        w.section(passages.iter().map(|p| p.entry.to_le_bytes()));
        w.section(passages.iter().flat_map(|p| [p.start.to_le_bytes(), p.end.to_le_bytes()]));
        w.section(passages.iter().map(|p| p.shelf.to_le_bytes()));
        w.section(passages.iter().map(|p| p.at.to_le_bytes()));
        w.section(passages.iter().flat_map(|p| p.vector.map(u64::to_le_bytes)));
        w.section(starts_of(|p| p.pieces.len()));
        w.section(passages.iter().flat_map(|p| p.pieces.iter().map(|x| x.to_le_bytes())));
        w.section(starts_of(|p| p.codes.len()));
        w.section(passages.iter().flat_map(|p| p.coded.iter().map(|x| x.to_le_bytes())));
        w.section(passages.iter().flat_map(|p| p.codes.iter().flat_map(|c| c.map(u64::to_le_bytes))));
        w.section(terms.iter().map(|x| x.to_le_bytes()));
        w.section(counts.iter().map(|x| x.to_le_bytes()));
        w.section(blocks.iter().flat_map(|b| b.map(u32::to_le_bytes)));
        w.section(starts.iter().map(|x| x.to_le_bytes()));
        w.section(posts.into_iter());
        let mut ones = [[0; BITS]; 2];
        for p in passages {
            count_ones(p.codes, &mut ones[0]);
            count_ones(&[p.vector], &mut ones[1]);
        }
        w.section(ones.iter().flatten().map(|x| x.to_le_bytes()));
        w.finish()
    }

    /// Reads the header and checks that every section is where it says and the right size. Does not
    /// read the contents: [`Segment::check`] does.
    pub fn open(bytes: Bytes) -> Result<Self, Damaged> {
        let b = (*bytes).as_ref();
        let head = b.get(..HEADER).ok_or(Damaged("it is cut short"))?;
        if head[..8] != *MAGIC {
            return Err(Damaged("it is not an index file, or is from another version"));
        }
        if !b.as_ptr().cast::<u64>().is_aligned() {
            return Err(Damaged("it was loaded at an odd address"));
        }
        let long = |i: usize| u64::from_le_bytes(head[i..i + 8].try_into().unwrap());
        if checksum(&head[..HEADER - 8]) != long(HEADER - 8) {
            return Err(Damaged("its header does not add up"));
        }
        let passages = u32::from_le_bytes(head[8..12].try_into().unwrap()) as usize;
        let vocabulary = u32::from_le_bytes(head[12..16].try_into().unwrap()) as usize;
        let at: [u64; SECTIONS + 1] = std::array::from_fn(|i| long(24 + 8 * i));
        if at[SECTIONS] != b.len() as u64
            || at.windows(2).any(|w| w[0] > w[1])
            || at.iter().any(|a| !a.is_multiple_of(ALIGN as u64))
        {
            return Err(Damaged("its parts are misplaced"));
        }
        // In 64 bits, so that a damaged count cannot wrap around on a 32-bit system.
        let sized = |i: usize, each: u64, n: usize| at[i + 1] - at[i] >= each * n as u64;
        let s = Self { passages, model: long(16), at: at.map(|a| a as usize), bytes: bytes.clone() };
        if !(sized(ENTRY, 8, passages)
            && sized(SPAN, 8, passages)
            && sized(SHELF, 4, passages)
            && sized(WHEN, 8, passages)
            && sized(VECTOR, 48, passages)
            && sized(FIRST, 4, passages + 1)
            && sized(TERM, 4, vocabulary + 1)
            && sized(COUNT, 4, vocabulary)
            && sized(PIECE, 2, s.all::<u32>(FIRST)[passages] as usize)
            && sized(FIRST_CODE, 4, passages + 1)
            && sized(CODED, 2, s.codes_total())
            && sized(CODE, 48, s.codes_total())
            && sized(ONES, 8, 2 * BITS))
        {
            return Err(Damaged("a part is too short"));
        }
        Ok(s)
    }

    /// Reads the whole segment and compares it with the checksums made when it was built.
    pub fn check(&self) -> Result<(), Damaged> {
        let b = (*self.bytes).as_ref();
        let sums = b[24 + 8 * (SECTIONS + 1)..].as_chunks::<8>().0;
        for (at, sum) in self.at.windows(2).zip(sums) {
            if checksum(&b[at[0]..at[1]]) != u64::from_le_bytes(*sum) {
                return Err(Damaged("its contents have changed"));
            }
        }
        Ok(())
    }

    fn all<T: Plain>(&self, section: usize) -> &[T] {
        let b = &(*self.bytes).as_ref()[self.at[section]..self.at[section + 1]];
        assert!(b.as_ptr().cast::<u64>().is_aligned(), "the bytes of an open segment have moved");
        // SAFETY: an 8-byte boundary suits every `Plain` type, and any bits are a valid value of one.
        unsafe { std::slice::from_raw_parts(b.as_ptr().cast(), b.len() / size_of::<T>()) }
    }
    /// How many codes have each bit set: of word pieces, or of passages as a whole.
    pub(crate) fn ones(&self, whole: bool) -> &[u64] {
        &self.all(ONES)[whole as usize * BITS..][..BITS]
    }
    /// The number of codes of word pieces in all passages together.
    pub fn codes_total(&self) -> usize {
        self.all::<u32>(FIRST_CODE)[self.passages] as usize
    }

    /// The number of passages.
    pub fn len(&self) -> usize {
        self.passages
    }
    pub fn is_empty(&self) -> bool {
        self.passages == 0
    }
    pub fn model(&self) -> u64 {
        self.model
    }
    pub fn size(&self) -> usize {
        (*self.bytes).as_ref().len()
    }
    pub fn entries(&self) -> &[u64] {
        &self.all(ENTRY)[..self.passages]
    }
    pub fn shelves(&self) -> &[u32] {
        &self.all(SHELF)[..self.passages]
    }
    pub fn times(&self) -> &[i64] {
        &self.all(WHEN)[..self.passages]
    }
    pub fn vectors(&self) -> &[Code] {
        &self.all(VECTOR)[..self.passages]
    }
    pub fn codes(&self, i: usize) -> &[Code] {
        self.all(CODE).get(range(self.all(FIRST_CODE), i)).unwrap_or(&[])
    }
    /// Which pieces of a passage those codes are for.
    pub fn coded(&self, i: usize) -> &[u16] {
        self.all(CODED).get(range(self.all(FIRST_CODE), i)).unwrap_or(&[])
    }
    pub fn passage(&self, i: usize) -> Passage<'_> {
        let span = self.all::<[u32; 2]>(SPAN)[i];
        Passage {
            entry: self.entries()[i],
            start: span[0],
            end: span[1],
            shelf: self.shelves()[i],
            at: self.times()[i],
            vector: self.vectors()[i],
            pieces: self.all(PIECE).get(range(self.all(FIRST), i)).unwrap_or(&[]),
            coded: self.coded(i),
            codes: self.codes(i),
        }
    }
    /// The passages that belong to `entry`.
    pub fn find(&self, entry: u64) -> Range<usize> {
        let e = self.entries();
        e.partition_point(|&x| x < entry)..e.partition_point(|&x| x <= entry)
    }
    /// How many passages hold `piece`.
    pub fn count(&self, piece: u16) -> u32 {
        self.all::<u32>(COUNT).get(piece as usize).copied().unwrap_or(0)
    }
    pub(crate) fn postings(&self, piece: u16) -> Postings<'_> {
        let terms = self.all::<u32>(TERM);
        let (a, b) = match terms.get(piece as usize..piece as usize + 2) {
            Some(t) => (t[0] as usize, t[1] as usize),
            None => (0, 0),
        };
        let (blocks, starts) = (self.all::<[u32; 2]>(BLOCKS), self.all::<u32>(START));
        match (blocks.get(a..b), starts.get(a..b.saturating_add(1))) {
            (Some(blocks), Some(starts)) => Postings { blocks, starts, posts: self.all(POST) },
            _ => Postings { blocks: &[], starts: &[], posts: &[] },
        }
    }
}

/// Adds to `n` how many of `codes` have each bit set.
pub(crate) fn count_ones(codes: &[Code], n: &mut [u64; BITS]) {
    for c in codes {
        for (i, n) in n.iter_mut().enumerate() {
            *n += c[i / 64] >> (i % 64) & 1;
        }
    }
}

struct Writer {
    out: Vec<u8>,
    at: Vec<u64>,
}
impl Writer {
    fn new(passages: usize, vocabulary: usize, model: u64) -> Self {
        let mut out = Vec::from(MAGIC);
        out.extend((passages as u32).to_le_bytes());
        out.extend((vocabulary as u32).to_le_bytes());
        out.extend(model.to_le_bytes());
        out.resize(HEADER.next_multiple_of(ALIGN), 0);
        Self { out, at: Vec::new() }
    }
    fn section<const N: usize>(&mut self, values: impl Iterator<Item = [u8; N]>) {
        self.at.push(self.out.len() as u64);
        values.for_each(|v| self.out.extend(v));
        self.out.resize(self.out.len().next_multiple_of(ALIGN), 0);
    }
    fn finish(mut self) -> Vec<u8> {
        self.at.push(self.out.len() as u64);
        let sums: Vec<u64> =
            self.at.windows(2).map(|w| checksum(&self.out[w[0] as usize..w[1] as usize])).collect();
        for (i, x) in self.at.iter().chain(&sums).enumerate() {
            self.out[24 + 8 * i..][..8].copy_from_slice(&x.to_le_bytes());
        }
        let head = checksum(&self.out[..HEADER - 8]);
        self.out[HEADER - 8..HEADER].copy_from_slice(&head.to_le_bytes());
        self.out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::Rng;

    /// The pieces, which of them have a code, and the codes.
    type Sample = (Vec<u16>, Vec<u16>, Vec<Code>);
    fn sample(n: usize) -> Vec<Sample> {
        let mut r = Rng::new(3);
        (0..n)
            .map(|_| {
                let len = 1 + r.below(30) as usize;
                let ids = (0..len).map(|_| (r.below(40) * r.below(40)) as u16).collect();
                let coded: Vec<u16> = (0..len as u16).filter(|&i| i == 0 || r.below(3) > 0).collect();
                let codes = coded.iter().map(|_| std::array::from_fn(|_| r.next())).collect();
                (ids, coded, codes)
            })
            .collect()
    }
    fn passages(s: &[Sample]) -> Vec<Passage<'_>> {
        s.iter()
            .enumerate()
            .map(|(i, (pieces, coded, codes))| Passage {
                entry: i as u64 / 2 * 3,
                start: i as u32,
                end: i as u32 + 9,
                shelf: i as u32 % 3,
                at: -(i as i64),
                vector: codes[0],
                pieces,
                coded,
                codes,
            })
            .collect()
    }

    #[test]
    fn everything_put_in_comes_back_out() {
        let s = sample(300);
        let want = passages(&s);
        let seg = Segment::open(Arc::new(Aligned::new(&Segment::build(&want, 2000, 7)))).unwrap();
        seg.check().unwrap();
        assert_eq!((seg.len(), seg.model()), (300, 7));
        assert!((0..300).all(|i| seg.passage(i) == want[i]));
        assert_eq!((seg.find(3), seg.find(4), seg.find(0)), (2..4, 4..4, 0..2));
        for piece in 0..2000u16 {
            let holds: Vec<usize> = (0..300).filter(|&i| s[i].0.contains(&piece)).collect();
            assert_eq!(seg.count(piece) as usize, holds.len());
            let got: Vec<usize> = seg
                .postings(piece)
                .blocks()
                .enumerate()
                .flat_map(|(i, (b, top))| {
                    let (most, p) = seg.postings(piece).at(i);
                    assert_eq!((p.iter().map(|p| p[1]).max().unwrap() as u32, most), (top, top));
                    p.iter().map(move |p| b as usize * BLOCK + p[0] as usize)
                })
                .collect();
            assert_eq!(got, holds);
        }
        assert_eq!(seg.postings(2000).blocks().count() + seg.postings(u16::MAX).blocks().count(), 0);
        let empty = Segment::open(Arc::new(Aligned::new(&Segment::build(&[], 2000, 7)))).unwrap();
        assert!(empty.is_empty() && empty.postings(5).blocks().count() == 0);
    }

    #[test]
    #[should_panic(expected = "a code belongs to no piece")]
    fn a_code_without_a_piece_is_refused() {
        let s = sample(3);
        let mut p = passages(&s);
        p[1].coded = &p[1].coded[1..];
        Segment::build(&p, 2000, 7);
    }

    #[test]
    fn damage_is_noticed_and_never_reads_out_of_bounds() {
        let s = sample(100);
        let good = Segment::build(&passages(&s), 2000, 7);
        let open = |b: &[u8]| Segment::open(Arc::new(Aligned::new(b)));
        for cut in [0, 7, HEADER - 1, HEADER, good.len() / 2, good.len() - 1] {
            assert!(open(&good[..cut]).is_err(), "cut at {cut}");
        }
        let mut r = Rng::new(9);
        for _ in 0..2000 {
            let mut bad = good.clone();
            let at = r.below(good.len() as u64) as usize;
            bad[at] ^= 1 << r.below(8);
            if at < HEADER && r.below(2) == 0 {
                // Damage that the header's own checksum does not show.
                let sum = checksum(&bad[..HEADER - 8]).to_le_bytes();
                bad[HEADER - 8..HEADER].copy_from_slice(&sum);
            }
            let Ok(seg) = open(&bad) else { continue };
            assert!(
                seg.check().is_err() || (HEADER..HEADER.next_multiple_of(ALIGN)).contains(&at),
                "byte {at}"
            );
            // Reading a damaged segment may give nonsense, but must not crash.
            for i in 0..seg.len() {
                let list = seg.postings(i as u16);
                std::hint::black_box((
                    seg.passage(i),
                    (0..list.blocks().count()).map(|b| list.at(b).1.len()).max(),
                ));
            }
        }
    }
}
