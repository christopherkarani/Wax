//! One immutable piece of the index, laid out so that it can be used straight from a file.
//!
//! A segment holds everything needed to find a passage and nothing that is not in the log, so a
//! damaged one is thrown away and built again. Passages stay in the order they were saved.

use crate::code::{BITS, Code};
use std::{fmt, ops::Range, sync::Arc};

/// Passages per block of the word list. Whole blocks that cannot win are skipped.
pub const BLOCK: usize = 64;
const MAGIC: &[u8; 8] = b"WAXSEG01";
const ALIGN: usize = 64;
const SECTIONS: usize = 14;
const HEADER: usize = 8 + 4 * 2 + 8 * 3 + 8 * (SECTIONS + 1) + 8;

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
    /// The word pieces, and a code for each.
    pub pieces: &'a [u16],
    pub codes: &'a [Code],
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
const CODE: usize = 7;
const TERM: usize = 8;
const COUNT: usize = 9;
const BLOCKS: usize = 10;
const START: usize = 11;
const POST: usize = 12;
const ONES: usize = 13;

/// The blocks that hold one word piece.
#[derive(Clone, Copy)]
pub struct Postings<'a> {
    /// Block numbers, ascending, each with the best impact inside it.
    blocks: &'a [[u32; 2]],
    starts: &'a [u32],
    posts: &'a [[u8; 2]],
}
impl<'a> Postings<'a> {
    pub fn blocks(&self) -> impl Iterator<Item = (u32, u32)> + 'a {
        self.blocks.iter().map(|b| (b[0], b[1]))
    }
    /// The passages of `block` that hold the piece: position in the block, and impact.
    pub fn in_block(&self, block: u32) -> &'a [[u8; 2]] {
        match self.blocks.binary_search_by_key(&block, |b| b[0]) {
            Ok(i) => self.posts.get(self.starts[i] as usize..self.starts[i + 1] as usize).unwrap_or(&[]),
            Err(_) => &[],
        }
    }
}

impl Segment {
    /// Lays out `passages`, which must be in log order. `vocabulary` is the number of word pieces
    /// the model knows, and `model` identifies the model that made the codes.
    pub fn build(passages: &[Passage], vocabulary: usize, model: u64) -> Vec<u8> {
        let total: usize = passages.iter().map(|p| p.pieces.len()).sum();
        let mut found: Vec<u64> = Vec::with_capacity(total);
        let mut sorted = Vec::new();
        for (i, p) in passages.iter().enumerate() {
            debug_assert_eq!(p.pieces.len(), p.codes.len());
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

        let mut first = Vec::with_capacity(passages.len() + 1);
        let mut n = 0u32;
        for p in passages {
            first.push(n);
            n += p.pieces.len() as u32;
        }
        first.push(n);

        let mut w = Writer::new(passages.len(), vocabulary, model);
        w.section(passages.iter().map(|p| p.entry.to_le_bytes()));
        w.section(passages.iter().flat_map(|p| [p.start.to_le_bytes(), p.end.to_le_bytes()]));
        w.section(passages.iter().map(|p| p.shelf.to_le_bytes()));
        w.section(passages.iter().map(|p| p.at.to_le_bytes()));
        w.section(passages.iter().flat_map(|p| p.vector.map(u64::to_le_bytes)));
        w.section(first.iter().map(|x| x.to_le_bytes()));
        w.section(passages.iter().flat_map(|p| p.pieces.iter().map(|x| x.to_le_bytes())));
        w.section(passages.iter().flat_map(|p| p.codes.iter().flat_map(|c| c.map(u64::to_le_bytes))));
        w.section(terms.iter().map(|x| x.to_le_bytes()));
        w.section(counts.iter().map(|x| x.to_le_bytes()));
        w.section(blocks.iter().flat_map(|b| b.map(u32::to_le_bytes)));
        w.section(starts.iter().map(|x| x.to_le_bytes()));
        w.section(posts.into_iter());
        let words = ones(passages.iter().flat_map(|p| p.codes));
        let whole = ones(passages.iter().map(|p| &p.vector));
        w.section(words.iter().chain(&whole).map(|x| x.to_le_bytes()));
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
        if hash(&head[..HEADER - 8]) != long(HEADER - 8) {
            return Err(Damaged("its header does not add up"));
        }
        let passages = u32::from_le_bytes(head[8..12].try_into().unwrap()) as usize;
        let vocabulary = u32::from_le_bytes(head[12..16].try_into().unwrap()) as usize;
        let at: [usize; SECTIONS + 1] = std::array::from_fn(|i| long(40 + 8 * i) as usize);
        if at[SECTIONS] != b.len() || at.windows(2).any(|w| w[0] > w[1]) || at.iter().any(|a| a % 8 != 0) {
            return Err(Damaged("its parts are misplaced"));
        }
        let s = Self { passages, model: long(16), at, bytes: bytes.clone() };
        let sized = |i: usize, each: usize, n: usize| at[i + 1] - at[i] >= each * n;
        if !(sized(ENTRY, 8, passages)
            && sized(SPAN, 8, passages)
            && sized(SHELF, 4, passages)
            && sized(WHEN, 8, passages)
            && sized(VECTOR, 48, passages)
            && sized(FIRST, 4, passages + 1)
            && sized(TERM, 4, vocabulary + 1)
            && sized(COUNT, 4, vocabulary)
            && sized(PIECE, 2, s.pieces_total())
            && sized(CODE, 48, s.pieces_total())
            && sized(ONES, 8, 2 * BITS)
            && long(24) as usize == vocabulary)
        {
            return Err(Damaged("a part is too short"));
        }
        Ok(s)
    }

    /// Reads the whole segment and compares it with the checksum made when it was built.
    pub fn check(&self) -> Result<(), Damaged> {
        let b = (*self.bytes).as_ref();
        let want = u64::from_le_bytes(b[32..40].try_into().unwrap());
        if hash(&b[self.at[0]..]) == want { Ok(()) } else { Err(Damaged("its contents have changed")) }
    }

    fn all<T: Plain>(&self, section: usize) -> &[T] {
        let b = &(*self.bytes).as_ref()[self.at[section]..self.at[section + 1]];
        // SAFETY: `open` checked that sections start on 8-byte boundaries, which suits every `Plain`
        // type, and any bits are a valid value of one.
        unsafe { std::slice::from_raw_parts(b.as_ptr().cast(), b.len() / size_of::<T>()) }
    }
    /// How many of the word codes have each bit set, then the same for the passages as a whole.
    pub fn ones(&self) -> (&[u64], &[u64]) {
        self.all(ONES)[..2 * BITS].split_at(BITS)
    }
    /// The number of word pieces in all passages together.
    pub fn pieces_total(&self) -> usize {
        self.all::<u32>(FIRST)[self.passages] as usize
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
        self.all(CODE).get(self.pieces_of(i)).unwrap_or(&[])
    }
    fn pieces_of(&self, i: usize) -> Range<usize> {
        let first = self.all::<u32>(FIRST);
        first[i] as usize..first[i + 1] as usize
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
            pieces: self.all(PIECE).get(self.pieces_of(i)).unwrap_or(&[]),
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
    pub fn postings(&self, piece: u16) -> Postings<'_> {
        let terms = self.all::<u32>(TERM);
        let (a, b) = match terms.get(piece as usize..piece as usize + 2) {
            Some(t) => (t[0] as usize, t[1] as usize),
            None => (0, 0),
        };
        let (blocks, starts) = (self.all::<[u32; 2]>(BLOCKS), self.all::<u32>(START));
        match (blocks.get(a..b), starts.get(a..b + 1)) {
            (Some(blocks), Some(starts)) => Postings { blocks, starts, posts: self.all(POST) },
            _ => Postings { blocks: &[], starts: &[], posts: &[] },
        }
    }
}

fn ones<'a>(codes: impl Iterator<Item = &'a Code>) -> [u64; BITS] {
    let mut n = [0; BITS];
    for c in codes {
        for (i, n) in n.iter_mut().enumerate() {
            *n += c[i / 64] >> (i % 64) & 1;
        }
    }
    n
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
        out.extend((vocabulary as u64).to_le_bytes());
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
        let body = hash(&self.out[self.at[0] as usize..]);
        self.out[32..40].copy_from_slice(&body.to_le_bytes());
        for (i, a) in self.at.iter().enumerate() {
            self.out[40 + 8 * i..][..8].copy_from_slice(&a.to_le_bytes());
        }
        let head = hash(&self.out[..HEADER - 8]);
        self.out[HEADER - 8..HEADER].copy_from_slice(&head.to_le_bytes());
        self.out
    }
}

/// A quick checksum for catching damage, not tampering. Reads 32 bytes a step.
pub fn hash(b: &[u8]) -> u64 {
    const M: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut lanes = [1u64, 2, 3, 4].map(|i| M.wrapping_mul(i) ^ b.len() as u64);
    let mix = |h: u64, w: u64| (h ^ w).wrapping_mul(M).rotate_left(29);
    let (chunks, rest) = b.as_chunks::<32>();
    for c in chunks {
        for (l, w) in lanes.iter_mut().zip(c.as_chunks::<8>().0) {
            *l = mix(*l, u64::from_le_bytes(*w));
        }
    }
    let mut h = lanes.into_iter().fold(M, mix);
    for &b in rest {
        h = mix(h, b as u64 + 1);
    }
    h ^ h >> 32
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::Rng;

    fn sample(n: usize) -> (Vec<Vec<u16>>, Vec<Vec<Code>>) {
        let mut r = Rng::new(3);
        (0..n)
            .map(|_| {
                let len = 1 + r.below(30) as usize;
                let ids = (0..len).map(|_| (r.below(40) * r.below(40)) as u16).collect();
                (ids, (0..len).map(|_| std::array::from_fn(|_| r.next())).collect())
            })
            .unzip()
    }
    fn passages<'a>(s: &'a (Vec<Vec<u16>>, Vec<Vec<Code>>)) -> Vec<Passage<'a>> {
        s.0.iter()
            .zip(&s.1)
            .enumerate()
            .map(|(i, (pieces, codes))| Passage {
                entry: i as u64 / 2 * 3,
                start: i as u32,
                end: i as u32 + 9,
                shelf: i as u32 % 3,
                at: -(i as i64),
                vector: codes[0],
                pieces,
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
            let holds: Vec<usize> = (0..300).filter(|&i| s.0[i].contains(&piece)).collect();
            assert_eq!(seg.count(piece) as usize, holds.len());
            let got: Vec<usize> = seg
                .postings(piece)
                .blocks()
                .flat_map(|(b, top)| {
                    let p = seg.postings(piece).in_block(b);
                    assert_eq!(p.iter().map(|p| p[1]).max().unwrap() as u32, top);
                    p.iter().map(move |p| b as usize * BLOCK + p[0] as usize)
                })
                .collect();
            assert_eq!(got, holds);
        }
        assert_eq!(seg.postings(2000).blocks().count() + seg.postings(u16::MAX).blocks().count(), 0);
        let empty = Segment::open(Arc::new(Aligned::new(&Segment::build(&[], 2000, 7)))).unwrap();
        assert!(empty.is_empty() && empty.postings(5).in_block(0).is_empty());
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
            let Ok(seg) = open(&bad) else { continue };
            assert!(
                seg.check().is_err() || (HEADER..HEADER.next_multiple_of(ALIGN)).contains(&at),
                "byte {at}"
            );
            // Reading a damaged segment may give nonsense, but must not crash.
            for i in 0..seg.len() {
                std::hint::black_box((seg.passage(i), seg.postings(i as u16).in_block(i as u32 / 64)));
            }
        }
    }
}
