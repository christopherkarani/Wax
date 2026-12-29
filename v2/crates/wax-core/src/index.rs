//! Finding passages: a shortlist by words and by meaning, then a careful comparison word by word.
//!
//! The answer depends only on what is saved, not on how it is cut into segments or on what was
//! there before, so it does not change when segments are merged.

pub use crate::company::in_company;
use crate::{
    code::{self, BITS, Code, Probe},
    segment::{BLOCK, Segment, count_ones},
};
use std::{
    cmp::Reverse,
    collections::{BinaryHeap, HashMap},
    sync::{
        OnceLock,
        atomic::{AtomicU32, AtomicUsize, Ordering},
    },
};

/// Passages compared by one thread before it takes more.
const JOB: usize = if cfg!(test) { 2 * BLOCK } else { 1 << 15 };
/// Below this many passages, starting threads costs more than it saves.
const WORTH_THREADS: usize = if cfg!(test) { 2 * BLOCK } else { 1 << 16 };

/// Passages to compare carefully that are worth a thread of their own: a little less than a
/// millisecond of work.
const CAREFUL_JOB: usize = if cfg!(test) { 16 } else { 128 };

/// The passages of one segment that must no longer be found, with what they add to its totals.
/// Taking that off makes the results the same as if they had never been saved.
#[derive(Clone, Debug, Default)]
pub struct Gone {
    /// One bit per passage, 64 to a word. Missing words count as zero.
    bits: Vec<u64>,
    passages: usize,
    /// How many codes of word pieces they have.
    codes: usize,
    /// How many of them hold each word piece.
    counts: HashMap<u16, u32>,
    ones: Option<Box<[[u64; BITS]; 2]>>,
}

impl Gone {
    pub fn add(&mut self, segment: &Segment, passage: usize) {
        if bit(&self.bits, passage) {
            return;
        }
        if self.bits.len() <= passage / 64 {
            self.bits.resize(passage / 64 + 1, 0);
        }
        self.bits[passage / 64] |= 1 << (passage % 64);
        let p = segment.passage(passage);
        self.passages += 1;
        self.codes += p.codes.len();
        let mut pieces = p.pieces.to_vec();
        pieces.sort_unstable();
        pieces.dedup();
        pieces.into_iter().for_each(|t| *self.counts.entry(t).or_default() += 1);
        let ones = self.ones.get_or_insert_with(|| Box::new([[0; BITS]; 2]));
        count_ones(p.codes, &mut ones[0]);
        count_ones(&[p.vector], &mut ones[1]);
    }
    pub fn contains(&self, passage: usize) -> bool {
        bit(&self.bits, passage)
    }
    /// How many passages are gone.
    pub fn len(&self) -> usize {
        self.passages
    }
    pub fn is_empty(&self) -> bool {
        self.passages == 0
    }
}

/// A segment, and which of its passages must no longer be found.
#[derive(Clone, Copy)]
pub struct Part<'a> {
    pub segment: &'a Segment,
    pub gone: &'a Gone,
}

/// Limits a search. The default finds everything.
#[derive(Clone, Copy, Debug, Default)]
pub struct Filter<'a> {
    /// The shelves to look on, one bit each. `None` means all of them.
    pub shelves: Option<&'a [u64]>,
    /// The earliest moment, in milliseconds since 1970, and the first moment that is too late.
    pub since: Option<i64>,
    pub until: Option<i64>,
}

pub(crate) fn bit(words: &[u64], i: usize) -> bool {
    words.get(i / 64).is_some_and(|w| w >> (i % 64) & 1 == 1)
}

impl Part<'_> {
    fn passages(&self) -> usize {
        self.segment.len() - self.gone.passages
    }
    fn codes(&self) -> usize {
        self.segment.codes_total() - self.gone.codes
    }
    /// How many passages hold `piece`.
    fn count(&self, piece: u16) -> usize {
        (self.segment.count(piece) - self.gone.counts.get(&piece).copied().unwrap_or(0)) as usize
    }
    /// How many codes have bit `i` set: of words, or of passages as a whole.
    fn ones(&self, whole: bool, i: usize) -> u64 {
        self.segment.ones(whole)[i] - self.gone.ones.as_ref().map_or(0, |o| o[whole as usize][i])
    }
    /// Whether a passage may be found.
    pub(crate) fn may_find(&self, f: &Filter, i: usize) -> bool {
        let at = self.segment.times()[i];
        !self.gone.contains(i)
            && f.shelves.is_none_or(|s| bit(s, self.segment.shelves()[i] as usize))
            && f.since.is_none_or(|a| at >= a)
            && f.until.is_none_or(|b| at < b)
    }
    /// The same for a whole block, one bit each.
    fn open(&self, f: &Filter, block: usize) -> u64 {
        let first = block * BLOCK;
        let n = (self.segment.len() - first).min(BLOCK);
        let mut open = (u64::MAX >> (BLOCK - n)) & !self.gone.bits.get(block).copied().unwrap_or(0);
        let mut keep = |ok: &dyn Fn(usize) -> bool| {
            for i in 0..n {
                open &= !((!ok(first + i) as u64) << i);
            }
        };
        if let Some(s) = f.shelves {
            let on = self.segment.shelves();
            keep(&|i| bit(s, on[i] as usize));
        }
        if f.since.is_some() || f.until.is_some() {
            let at = self.segment.times();
            let (a, b) = (f.since.unwrap_or(i64::MIN), f.until);
            keep(&|i| at[i] >= a && b.is_none_or(|b| at[i] < b));
        }
        open
    }
}

/// A question as the model read it. Each group of [`BITS`] numbers has length 1.
#[derive(Clone, Debug, Default)]
pub struct Question {
    pub pieces: Vec<u16>,
    /// One group for each piece.
    pub words: Vec<f32>,
    /// One group for the question as a whole.
    pub whole: Vec<f32>,
}

/// A question, ready to be compared with what is saved in one store.
#[derive(Clone, Debug)]
pub struct Asked {
    pieces: Vec<u16>,
    /// One for each piece.
    pub(crate) probes: Vec<Probe>,
    whole: Probe,
    /// How much each piece says about what is wanted: a rare one says a lot, a common one little.
    pub(crate) weights: Vec<f32>,
}

impl Asked {
    /// `None` if the question has no words in it.
    ///
    /// # Panics
    /// If the parts were not all made with the same model. Their codes cannot be compared.
    pub fn new(parts: &[Part], q: &Question) -> Option<Self> {
        assert!(
            parts.windows(2).all(|p| p[0].segment.model() == p[1].segment.model()),
            "two models in one search"
        );
        assert_eq!(q.words.len(), q.pieces.len() * BITS);
        if q.pieces.is_empty() {
            return None;
        }
        let sum = |f: &dyn Fn(&Part) -> usize| parts.iter().map(f).sum::<usize>() as f64;
        let passages = sum(&|p| p.passages());
        let words = lean(parts, false, sum(&|p| p.codes()), 2000.0);
        let whole = lean(parts, true, passages, 200.0);
        let weight = |&t: &u16| {
            let holds = sum(&|p| p.count(t));
            ln(1.0 + (passages - holds + 0.5) / (holds + 0.5)) as f32
        };
        Some(Self {
            weights: q.pieces.iter().map(weight).collect(),
            probes: q.words.chunks_exact(BITS).map(|w| without(w, &words)).collect(),
            whole: without(&q.whole, &whole),
            pieces: q.pieces.clone(),
        })
    }

    /// How much all of its words say about what is wanted.
    pub fn weight(&self) -> f32 {
        self.weights.iter().sum()
    }

    /// How well a passage fits, given the distance from each probe to the word nearest to it.
    fn score(&self, near: impl Iterator<Item = u32>) -> f32 {
        let sum: f32 =
            self.probes.iter().zip(near).zip(&self.weights).map(|((p, d), w)| p.similarity(d) * w).sum();
        sum / self.weight()
    }

    /// For each piece of the question, the piece of a passage closest to it, how close it is from 0
    /// to 1, and its share of the score.
    pub fn explain(&self, segment: &Segment, passage: usize) -> Vec<Match> {
        let (codes, coded) = (segment.codes(passage), segment.coded(passage));
        let whole = self.weight();
        let one = |(p, w): (&Probe, &f32)| {
            let (d, piece) = codes.iter().zip(coded).map(|(c, &i)| (p.distance(c), i)).min()?;
            let piece = piece as usize;
            Some(Match { piece, similarity: p.similarity(d), share: w / whole })
        };
        self.probes.iter().zip(&self.weights).filter_map(one).collect()
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Match {
    pub piece: usize,
    pub similarity: f32,
    pub share: f32,
}

/// What everything in this store has in common, as numbers to take off a question so that it is
/// compared on what sets things apart. In a store about one person, that person says nothing.
///
/// The codes hold only signs, but how often each sign is positive gives the average back. Half of
/// it is taken off, and less while there are few codes to go by (`some` is where it is half of
/// that): this found the most on the LoCoMo benchmark, against none and against all of it.
fn lean(parts: &[Part], whole: bool, total: f64, some: f64) -> Vec<f32> {
    // The average of a number spread like a bell curve around it, from the average of its signs.
    const FROM_SIGNS: f64 = 1.253_314_137_315_5;
    let size = 0.5 * total / (total + some) * FROM_SIGNS / (BITS as f64).sqrt();
    (0..BITS)
        .map(|i| {
            let ones: u64 = parts.iter().map(|p| p.ones(whole, i)).sum();
            if total > 0.0 { ((2.0 * ones as f64 / total - 1.0) * size) as f32 } else { 0.0 }
        })
        .collect()
}

fn without(v: &[f32], lean: &[f32]) -> Probe {
    let mut v: Vec<f32> = v.iter().zip(lean).map(|(x, l)| x - l).collect();
    let n = v.iter().map(|x| x * x).sum::<f32>().sqrt();
    if n > 0.0 {
        v.iter_mut().for_each(|x| *x /= n);
    }
    Probe::new(&v)
}

/// How many passages each half of the shortlist holds.
#[derive(Clone, Copy, Debug)]
pub struct Limits {
    pub by_words: usize,
    pub by_meaning: usize,
    /// 1 never starts a thread.
    pub threads: usize,
}
impl Default for Limits {
    fn default() -> Self {
        Self { by_words: 300, by_meaning: 300, threads: 1 }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Found {
    pub entry: u64,
    /// The passage that fits: which part, and which passage in it. A search gives the best of each
    /// entry.
    pub part: u32,
    pub passage: u32,
    /// 1 would be every word of the question found with exactly its meaning. Below about 0.2 there
    /// is nothing in common.
    pub score: f32,
    /// How much it counts besides that it was said at a time that the question names, or soon after. No search knows
    /// of times, so this is for whoever does.
    pub timely: f32,
    /// Whether it fits by itself, and is not only there because something next to it does.
    pub by_itself: bool,
}
impl Found {
    /// What goes first has more of this.
    pub fn rank(&self) -> f32 {
        self.score + self.timely
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Results {
    /// The best first.
    pub found: Vec<Found>,
    /// Some passages were left out because the limits are too low for them.
    pub more: bool,
}

/// Where a passage is: its part, then its number there. Later in the log is larger.
pub(crate) type Place = u64;
pub(crate) fn place(part: usize, i: usize) -> Place {
    (part as u64) << 32 | i as u64
}

/// The entries that fit the question best, best first, newest first when equal.
///
/// `parts` must be in log order.
pub fn search(parts: &[Part], q: &Asked, f: &Filter, limits: Limits) -> Results {
    let mut all = passages(parts, q, f, limits);
    // One passage for each entry, then the best entries first.
    all.found.sort_unstable_by(|a, b| a.entry.cmp(&b.entry).then(best_first(a, b)));
    all.found.dedup_by_key(|f| f.entry);
    all.found.sort_unstable_by(best_first);
    all
}

/// Like [`search`], but with every passage that fits, so that one entry can be there many times.
pub fn passages(parts: &[Part], q: &Asked, f: &Filter, limits: Limits) -> Results {
    let (places, more) = worth_comparing(parts, q, f, limits);
    let near = compare(parts, q, &places, limits.threads);
    Results { found: ranked(parts, q, &places, &near), more }
}

/// The best first, given how far each probe is from each of these passages.
pub(crate) fn ranked(parts: &[Part], q: &Asked, places: &[Place], near: &[u16]) -> Vec<Found> {
    let one = |(&at, near): (&Place, &[u16])| {
        let (part, passage) = ((at >> 32) as u32, at as u32);
        let score = q.score(near.iter().map(|&d| d as u32));
        let entry = parts[part as usize].segment.entries()[passage as usize];
        Found { entry, part, passage, score, timely: 0.0, by_itself: true }
    };
    let mut found: Vec<Found> = places.iter().zip(near.chunks_exact(q.probes.len())).map(one).collect();
    found.sort_unstable_by(best_first);
    found
}

/// The passages that fit best at a first look, in the order of the log, and whether there may be more.
pub(crate) fn worth_comparing(parts: &[Part], q: &Asked, f: &Filter, limits: Limits) -> (Vec<Place>, bool) {
    let total: usize = parts.iter().map(|p| p.segment.len()).sum();
    // "Everything" is a fair thing to ask for, but not a size to set memory aside for.
    let (by_words, by_meaning) = (limits.by_words.min(total), limits.by_meaning.min(total));
    let open: Vec<Open> = parts.iter().map(|&part| Open::new(part, f)).collect();
    let (words, meaning) = (ByWords::new(q, by_words), ByMeaning::new(&q.whole, by_meaning));
    // The newest part first, because what is asked about is often recent.
    let mut jobs: Vec<(usize, Option<usize>)> = Vec::new();
    if by_words > 0 {
        jobs.extend((0..parts.len()).rev().map(|part| (part, None)));
    }
    if by_meaning > 0 {
        let in_part = |part: usize| (0..parts[part].segment.len()).step_by(JOB).map(move |i| (part, Some(i)));
        jobs.extend((0..parts.len()).flat_map(in_part));
    }
    let next = AtomicUsize::new(0);
    let work = || {
        let (mut by_words, mut by_meaning) = (words.start(), meaning.start());
        while let Some(&(part, job)) = jobs.get(next.fetch_add(1, Ordering::Relaxed)) {
            match job {
                None => by_words.look(part, &open[part]),
                Some(from) => by_meaning.look(part, &open[part], from),
            }
        }
        (by_words.best.heap.into_vec(), by_meaning.best)
    };
    let threads = if total < WORTH_THREADS { 1 } else { limits.threads.clamp(1, jobs.len().max(1)) };
    let (mut by_words_best, mut by_meaning_best) = std::thread::scope(|s| {
        let others: Vec<_> = (1..threads).map(|_| s.spawn(work)).collect();
        let mut all = work();
        for other in others {
            let (words, meaning) = other.join().expect("a search does not panic");
            all.0.extend(words);
            all.1.extend(meaning);
        }
        all
    });
    // Those that came out on top on one thread, or on several together.
    keep_first(&mut by_words_best, by_words);
    keep_first(&mut by_meaning_best, by_meaning);
    // Everything that may be found has some meaning, so if there is room left, this was all.
    let more = by_meaning_best.len() == by_meaning && by_meaning < total;
    let mut places: Vec<Place> = by_words_best.into_iter().map(|x| x.0.1).collect();
    places.extend(by_meaning_best.into_iter().map(|x| x.1.0));
    places.sort_unstable();
    places.dedup();
    (places, more)
}

/// For each of these passages, how far each probe is from the word nearest to it.
pub(crate) fn compare(parts: &[Part], q: &Asked, places: &[Place], threads: usize) -> Vec<u16> {
    let n = q.probes.len();
    let mut near = vec![0; places.len() * n];
    let work = |places: &[Place], near: &mut [u16]| {
        for (&at, near) in places.iter().zip(near.chunks_exact_mut(n)) {
            let segment = parts[(at >> 32) as usize].segment;
            code::nearest(&q.probes, segment.codes(at as u32 as usize), near);
        }
    };
    let share = places.len().div_ceil((places.len() / CAREFUL_JOB).clamp(1, threads.max(1))).max(1);
    std::thread::scope(|s| {
        let mut shares = places.chunks(share).zip(near.chunks_mut(share * n));
        let mine = shares.next();
        shares.for_each(|(places, near)| _ = s.spawn(move || work(places, near)));
        if let Some((places, near)) = mine {
            work(places, near);
        }
    });
    near
}

/// The best first, and of two that are equal, the newest entry and its first passage.
pub(crate) fn best_first(a: &Found, b: &Found) -> std::cmp::Ordering {
    // A long entry can be in several parts.
    let first = (a.part, a.passage).cmp(&(b.part, b.passage));
    b.score.total_cmp(&a.score).then(b.entry.cmp(&a.entry)).then(first)
}

/// The natural logarithm of an ordinary number above 0, the same to the last digit everywhere, which
/// the system's own is not.
pub(crate) fn ln(x: f64) -> f64 {
    let bits = x.to_bits();
    let mut power = (bits >> 52) as i32 - 1023;
    let mut m = f64::from_bits((bits & ((1 << 52) - 1)) | 1023 << 52);
    if m > std::f64::consts::SQRT_2 {
        m /= 2.0;
        power += 1;
    }
    let s = (m - 1.0) / (m + 1.0);
    let (mut sum, mut term) = (0.0, s);
    for i in 0..12 {
        sum += term / (2 * i + 1) as f64;
        term *= s * s;
    }
    power as f64 * std::f64::consts::LN_2 + 2.0 * sum
}

/// Which passages of a part may be found, one bit each. Worked out only once somebody needs it.
struct Open<'a> {
    part: Part<'a>,
    filter: &'a Filter<'a>,
    bits: OnceLock<Vec<u64>>,
}
impl<'a> Open<'a> {
    fn new(part: Part<'a>, filter: &'a Filter<'a>) -> Self {
        Self { part, filter, bits: OnceLock::new() }
    }
    fn bits(&self) -> &[u64] {
        let blocks = self.part.segment.len().div_ceil(BLOCK);
        self.bits.get_or_init(|| (0..blocks).map(|b| self.part.open(self.filter, b)).collect())
    }
}

/// Keeps the `k` largest.
struct Best<T: Ord> {
    k: usize,
    heap: BinaryHeap<Reverse<T>>,
}
impl<T: Ord + Copy> Best<T> {
    fn new(k: usize) -> Self {
        Self { k, heap: BinaryHeap::with_capacity(k + 1) }
    }
    /// What a new one has to beat, once there are enough.
    fn bar(&self) -> Option<T> {
        if self.heap.len() < self.k { None } else { self.heap.peek().map(|x| x.0) }
    }
    fn offer(&mut self, x: T) {
        if self.bar().is_none_or(|b| x > b) {
            if self.heap.len() == self.k {
                self.heap.pop();
            }
            self.heap.push(Reverse(x));
        }
    }
}

/// The passages that share the most telling words with the question, by BM25. This is exact: a
/// block is skipped only when nothing in it can be good enough.
struct ByWords {
    /// The pieces of the question, and what each counts.
    terms: Vec<(u16, u32)>,
    k: usize,
    /// Some thread has found enough that are at least this good.
    bar: AtomicU32,
}

impl ByWords {
    fn new(q: &Asked, k: usize) -> Self {
        let mut terms: Vec<(u16, u32)> =
            q.pieces.iter().zip(&q.weights).map(|(&t, w)| (t, (w * 16.0) as u32 + 1)).collect();
        terms.sort_unstable();
        terms.dedup_by(|a, b| {
            a.0 == b.0 && {
                b.1 += a.1;
                true
            }
        });
        // The most telling ones first, because after these it is often clear that the others cannot
        // make up for what is missing.
        terms.sort_unstable_by_key(|t| Reverse(t.1));
        Self { terms, k, bar: AtomicU32::new(0) }
    }

    fn start(&self) -> LookByWords<'_> {
        LookByWords {
            all: self,
            best: Best::new(self.k),
            most: Vec::new(),
            at: Vec::new(),
            order: vec![Vec::new(); 257],
        }
    }
}

struct LookByWords<'a> {
    all: &'a ByWords,
    best: Best<(u32, Place)>,
    /// The most that a passage of each block can get.
    most: Vec<u32>,
    /// Where in the list of each term each block is, plus one. Zero if it is not in there.
    at: Vec<u32>,
    order: Vec<Vec<u32>>,
}

impl LookByWords<'_> {
    fn look(&mut self, part: usize, open: &Open) {
        let open_bits = open.bits();
        if open_bits.iter().all(|&b| b == 0) {
            return;
        }
        let blocks = open_bits.len();
        let segment = open.part.segment;
        let lists: Vec<_> = self.all.terms.iter().map(|&(t, w)| (segment.postings(t), w)).collect();
        self.most.clear();
        self.most.resize(blocks, 0);
        self.at.clear();
        self.at.resize(blocks * lists.len(), 0);
        for (n, (list, w)) in lists.iter().enumerate() {
            for (i, (block, impact)) in list.blocks().enumerate() {
                // Anything else is damage.
                if let Some(most) = self.most.get_mut(block as usize) {
                    *most = most.saturating_add(w * impact);
                    self.at[block as usize * lists.len() + n] = i as u32 + 1;
                }
            }
        }
        // Most promising blocks first, sorted only roughly, because that is quicker.
        let step = self.most.iter().max().map_or(0, |m| m / 256) + 1;
        self.order.iter_mut().for_each(Vec::clear);
        for (b, (&most, &open)) in self.most.iter().zip(open_bits).enumerate() {
            if most > 0 && open != 0 {
                self.order[(most / step) as usize].push(b as u32);
            }
        }
        for (level, blocks) in self.order.iter().enumerate().rev() {
            for &b in blocks {
                // What another thread has found counts as well. A passage that is just as good may
                // still be in the end result, because of two that are equal the newer one wins.
                let bar = self.all.bar.load(Ordering::Relaxed);
                if (level as u32 + 1).saturating_mul(step) <= bar {
                    return;
                }
                let mut left = self.most[b as usize];
                if left < bar {
                    continue;
                }
                let mut score = [0u32; BLOCK];
                let at = &self.at[b as usize * lists.len()..][..lists.len()];
                let mut hopeless = false;
                for ((list, w), &at) in lists.iter().zip(at) {
                    let Some(at) = at.checked_sub(1) else { continue };
                    let (most, posts) = list.at(at as usize);
                    for &[i, impact] in posts {
                        let s = &mut score[i as usize % BLOCK];
                        *s = s.saturating_add(w * impact as u32);
                    }
                    left -= w * most;
                    // The best of them, if it had the most of all that is left.
                    if left < bar && score.iter().fold(0, |a, &b| a.max(b)) + left < bar {
                        hopeless = true;
                        break;
                    }
                }
                if hopeless {
                    continue;
                }
                let mut open = open_bits[b as usize];
                while open != 0 {
                    let i = open.trailing_zeros() as usize;
                    open &= open - 1;
                    if score[i] > 0 && score[i] >= bar {
                        self.best.offer((score[i], place(part, b as usize * BLOCK + i)));
                    }
                }
                if let Some((bar, _)) = self.best.bar() {
                    self.all.bar.fetch_max(bar, Ordering::Relaxed);
                }
            }
        }
    }
}

/// The passages whose meaning as a whole is closest to the question's. Every one is compared.
struct ByMeaning<'a> {
    whole: &'a Probe,
    k: usize,
}

impl<'a> ByMeaning<'a> {
    fn new(whole: &'a Probe, k: usize) -> Self {
        Self { whole, k }
    }
    fn start(&self) -> LookByMeaning<'_> {
        LookByMeaning { all: self, best: Vec::new(), far: vec![0; JOB], few: Vec::new() }
    }
}

struct LookByMeaning<'a> {
    all: &'a ByMeaning<'a>,
    best: Vec<(u16, Reverse<Place>)>,
    far: Vec<u16>,
    few: Vec<(u32, Code)>,
}

impl LookByMeaning<'_> {
    /// Looks at one job's worth of passages of a part, starting with `from`.
    fn look(&mut self, part: usize, open: &Open, from: usize) {
        let k = self.all.k;
        let codes = open.part.segment.vectors();
        let codes = &codes[from..codes.len().min(from + JOB)];
        let open = &open.bits()[from / BLOCK..][..codes.len().div_ceil(BLOCK)];
        let n: usize = open.iter().map(|b| b.count_ones() as usize).sum();
        if n * 8 < codes.len() {
            // It is quicker to look only at those.
            self.few.clear();
            for (b, &open) in open.iter().enumerate() {
                let mut open = open;
                while open != 0 {
                    let i = b * BLOCK + open.trailing_zeros() as usize;
                    open &= open - 1;
                    self.few.push((i as u32, codes[i]));
                }
            }
            let one = |(i, code): &(u32, Code)| {
                (self.all.whole.distance(code) as u16, Reverse(place(part, from + *i as usize)))
            };
            self.best.extend(self.few.iter().map(one));
            return keep_first(&mut self.best, k);
        }
        let far = &mut self.far[..codes.len()];
        code::distances(self.all.whole, codes, far);
        // How many are at each distance says where to cut.
        let mut at = [0u32; 15 * BITS + 1];
        for (i, &d) in far.iter().enumerate() {
            at[d as usize] += bit(open, i) as u32;
        }
        let mut n = 0;
        let cut = at
            .iter()
            .position(|&c| {
                n += c as usize;
                n >= k
            })
            .unwrap_or(at.len()) as u16;
        let near = far.iter().enumerate().filter(|&(i, &d)| d <= cut && bit(open, i));
        self.best.extend(near.map(|(i, &d)| (d, Reverse(place(part, from + i)))));
        keep_first(&mut self.best, k);
    }
}

fn keep_first<T: Ord>(v: &mut Vec<T>, k: usize) {
    if v.len() > k {
        v.select_nth_unstable(k - 1);
        v.truncate(k);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        code::signs,
        segment::{Aligned, Passage},
        testing::Rng,
    };
    use std::sync::Arc;

    #[derive(Clone)]
    struct Item {
        pieces: Vec<u16>,
        coded: Vec<u16>,
        codes: Vec<Code>,
        vector: Code,
        entry: u64,
        shelf: u32,
        at: i64,
    }
    fn number(r: &mut Rng) -> Vec<f32> {
        let v: Vec<f32> = (0..BITS).map(|_| r.unit() - 0.5).collect();
        let n = v.iter().map(|x| x * x).sum::<f32>().sqrt();
        v.iter().map(|x| x / n).collect()
    }
    fn items(r: &mut Rng, n: usize) -> Vec<Item> {
        (0..n)
            .map(|i| {
                let len = 1 + r.below(20) as usize;
                let coded: Vec<u16> = (0..len as u16).filter(|&i| i == 0 || r.below(3) > 0).collect();
                Item {
                    pieces: (0..len).map(|_| (r.below(60) * r.below(30)) as u16).collect(),
                    codes: coded.iter().map(|_| signs(&number(r))).collect(),
                    coded,
                    vector: signs(&number(r)),
                    entry: i as u64 * 2 / 3,
                    shelf: r.below(70) as u32,
                    at: r.below(1000) as i64,
                }
            })
            .collect()
    }
    fn bytes(items: &[Item]) -> Vec<u8> {
        let p: Vec<Passage> = items
            .iter()
            .map(|i| Passage {
                entry: i.entry,
                start: 0,
                end: 1,
                shelf: i.shelf,
                at: i.at,
                vector: i.vector,
                pieces: &i.pieces,
                coded: &i.coded,
                codes: &i.codes,
            })
            .collect();
        Segment::build(&p, 2000, 1)
    }
    fn segment(items: &[Item]) -> Segment {
        Segment::open(Arc::new(Aligned::new(&bytes(items)))).unwrap()
    }
    fn question(r: &mut Rng) -> Question {
        let n = 1 + r.below(6) as usize;
        Question {
            pieces: (0..n).map(|_| (r.below(60) * r.below(30)) as u16).collect(),
            words: (0..n).flat_map(|_| number(r)).collect(),
            whole: number(r),
        }
    }
    /// The same search, done the slow and obvious way.
    fn slow(items: &[Item], q: &Asked, f: &Filter, k: usize) -> Vec<(u64, f32)> {
        let n = items.len() as f64;
        let w: Vec<f32> = q
            .pieces
            .iter()
            .map(|t| {
                let d = items.iter().filter(|i| i.pieces.contains(t)).count() as f64;
                ln(1.0 + (n - d + 0.5) / (d + 0.5)) as f32
            })
            .collect();
        let ok = |i: usize| {
            let x = &items[i];
            f.shelves.is_none_or(|s| bit(s, x.shelf as usize))
                && f.since.is_none_or(|t| x.at >= t)
                && f.until.is_none_or(|t| x.at < t)
        };
        let mut words: Vec<(u32, usize)> = (0..items.len())
            .filter(|&i| ok(i))
            .map(|i| {
                let p = &items[i].pieces;
                let score = q.pieces.iter().zip(&w).map(|(t, w)| {
                    let times = p.iter().filter(|x| *x == t).count() as f32;
                    let long = 1.2 * (1.0 - 0.75 + 0.75 * p.len() as f32 / 64.0);
                    ((w * 16.0) as u32 + 1) * (times / (times + long) * 255.0 + 0.5) as u32
                });
                (score.sum(), i)
            })
            .filter(|x| x.0 > 0)
            .collect();
        words.sort_unstable_by(|a, b| b.cmp(a));
        assert_eq!(w, q.weights);
        let mut near: Vec<(u32, Reverse<usize>)> = (0..items.len())
            .filter(|&i| ok(i))
            .map(|i| (q.whole.distance(&items[i].vector), Reverse(i)))
            .collect();
        near.sort_unstable();
        let mut places: Vec<usize> =
            words.iter().take(k).map(|x| x.1).chain(near.iter().take(k).map(|x| x.1.0)).collect();
        places.sort_unstable();
        places.dedup();
        let mut best = std::collections::BTreeMap::<u64, (f32, usize)>::new();
        for i in places {
            let s: f32 = q
                .probes
                .iter()
                .zip(&w)
                .map(|(p, w)| p.similarity(items[i].codes.iter().map(|c| p.distance(c)).min().unwrap()) * w)
                .sum();
            let s = s / w.iter().sum::<f32>();
            let e = best.entry(items[i].entry).or_insert((s, i));
            if s > e.0 {
                *e = (s, i);
            }
        }
        let mut out: Vec<_> = best.into_iter().map(|(e, (s, i))| (e, s, i)).collect();
        out.sort_by(|a, b| b.1.total_cmp(&a.1).then(b.2.cmp(&a.2)));
        out.into_iter().map(|x| (x.0, x.1)).collect()
    }

    #[test]
    fn agrees_with_the_slow_way_however_the_log_is_cut() {
        let mut r = Rng::new(4);
        for round in 0..60 {
            let n = 1 + r.below(700) as usize;
            let all = items(&mut r, n);
            let dead: Vec<bool> = (0..n).map(|_| r.below(5) == 0).collect();
            let q = question(&mut r);
            // Many shelves, or only one or two of them.
            let shelves =
                if round % 2 == 0 { [r.next(), r.next()] } else { [1 << r.below(64), 1 << r.below(6)] };
            let f = Filter {
                shelves: (round % 3 == 1).then_some(&shelves),
                since: (round % 4 == 2).then_some(300),
                until: (round % 5 == 3).then_some(700),
            };
            let k = 1 + r.below(40) as usize;
            // As if the dead ones had never been there.
            let alive: Vec<Item> = all.iter().zip(&dead).filter(|x| !x.1).map(|x| x.0.clone()).collect();
            let one = Asked::new(&[Part { segment: &segment(&alive), gone: &Gone::default() }], &q).unwrap();
            let want = slow(&alive, &one, &f, k);
            for cuts in [0, 1, 4] {
                let mut at: Vec<usize> =
                    (0..cuts).map(|_| r.below(n as u64) as usize).chain([0, n]).collect();
                at.sort_unstable();
                let made: Vec<(Segment, Gone)> = at
                    .windows(2)
                    .map(|w| {
                        let (segment, mut gone) = (segment(&all[w[0]..w[1]]), Gone::default());
                        (w[0]..w[1]).filter(|&i| dead[i]).for_each(|i| gone.add(&segment, i - w[0]));
                        (segment, gone)
                    })
                    .collect();
                let parts: Vec<Part> = made.iter().map(|(segment, gone)| Part { segment, gone }).collect();
                let q = Asked::new(&parts, &q).unwrap();
                assert_eq!((&q.probes, &q.whole), (&one.probes, &one.whole));
                let limits = Limits { by_words: k, by_meaning: k, threads: 1 + cuts };
                let got = search(&parts, &q, &f, limits).found;
                assert_eq!(got.iter().map(|f| (f.entry, f.score)).collect::<Vec<_>>(), want, "round {round}");
                let near =
                    |threads| worth_comparing(&parts, &q, &f, Limits { by_words: k, by_meaning: k, threads });
                assert_eq!(near(1), near(3));
                for h in &got {
                    let s = parts[h.part as usize].segment;
                    let why = q.explain(s, h.passage as usize);
                    let sum: f32 = why.iter().map(|m| m.similarity * m.share).sum();
                    assert!((sum - h.score).abs() < 1e-6);
                }
            }
        }
    }

    #[test]
    fn damage_does_not_crash_a_search() {
        let mut r = Rng::new(12);
        let good = bytes(&items(&mut r, 300));
        for _ in 0..3000 {
            let mut bad = good.clone();
            for _ in 0..1 + r.below(3) {
                let at = r.below(bad.len() as u64) as usize;
                bad[at] = r.next() as u8;
            }
            let Ok(segment) = Segment::open(Arc::new(Aligned::new(&bad))) else { continue };
            let gone = Gone::default();
            let parts = [Part { segment: &segment, gone: &gone }];
            let q = Asked::new(&parts, &question(&mut r)).unwrap();
            let limits = Limits { by_words: 40, by_meaning: 40, threads: 2 };
            passages(&parts, &q, &Filter::default(), limits);
        }
    }

    #[test]
    fn passages_of_one_entry_stay_in_order_however_it_is_cut() {
        let mut r = Rng::new(6);
        let mut all = items(&mut r, 20);
        all.iter_mut().for_each(|i| i.entry = 1);
        all[13] = all[10].clone();
        let q = question(&mut r);
        let limits = Limits { by_words: 99, by_meaning: 99, threads: 2 };
        let order = |cut: usize| {
            let two = [segment(&all[..cut]), segment(&all[cut..])];
            let gone = Gone::default();
            let parts = [Part { segment: &two[0], gone: &gone }, Part { segment: &two[1], gone: &gone }];
            let found = passages(&parts, &Asked::new(&parts, &q).unwrap(), &Filter::default(), limits).found;
            found.iter().map(|f| f.part as usize * cut + f.passage as usize).collect::<Vec<_>>()
        };
        assert_eq!(order(5).len(), 20);
        assert_eq!(order(5), order(12));
    }

    #[test]
    fn nothing_saved_or_nothing_asked_finds_nothing() {
        let mut r = Rng::new(5);
        let q = question(&mut r);
        let find = |parts: &[Part]| {
            search(parts, &Asked::new(parts, &q).unwrap(), &Filter::default(), Limits::default()).found
        };
        assert!(find(&[]).is_empty());
        let s = segment(&items(&mut r, 9));
        assert!(Asked::new(&[Part { segment: &s, gone: &Gone::default() }], &Question::default()).is_none());
        let mut gone = Gone::default();
        (0..9).for_each(|i| gone.add(&s, i));
        assert!(find(&[Part { segment: &s, gone: &gone }]).is_empty());
        let all = Limits { by_words: usize::MAX, by_meaning: usize::MAX, threads: usize::MAX };
        let parts = [Part { segment: &s, gone: &Gone::default() }];
        let found = search(&parts, &Asked::new(&parts, &q).unwrap(), &Filter::default(), all).found;
        assert_eq!(found.len(), 6, "nine passages of six entries");
    }

    #[test]
    fn logarithm() {
        for i in 0..4000 {
            let x = 1.0 + i as f64 * i as f64 * 0.37;
            assert!((ln(x) - x.ln()).abs() < 1e-13 * (1.0 + x.ln()), "{x}");
            assert!((ln(1.0 / x) + x.ln()).abs() < 1e-13 * (1.0 + x.ln()), "1/{x}");
        }
    }
}
