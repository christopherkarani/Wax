//! What is said around a passage: in the rest of its entry, and just before and after it in the same
//! conversation. The words of a question often stand there, because a conversation names its topic only
//! once, and the question for an answer is in another message.

use crate::index::{
    Asked, Filter, Found, Limits, Part, Place, Results, best_first, bit, compare, place, ranked,
    worth_comparing,
};
use std::collections::HashMap;

/// How many messages count on each side.
const MESSAGES: usize = 6;
/// If a word fits one of the question better there than any word of the passage does, so much of the
/// difference counts for the message next to it. On the LoCoMo benchmark a little more found the most,
/// and in someone's own conversations with agents a little less. Far more than this harms both.
const NEXT: f32 = 0.4;
/// With each further message it is so much of that.
const FARTHER: f32 = 0.7;
/// How many passages are looked at on each side. Those of other conversations and those that are not looked
/// for may stand in between, and one entry may be a whole book.
const LOOK: usize = 24;
/// What is around so many of the best is compared with the question, and may be found too, even if nothing
/// in it fits by itself. Around the others only what is among these counts. Comparing all of it takes
/// three times as long, and on LoCoMo and BEAM it finds the same.
const BEST: usize = 100;

/// Like [`passages`], but what is said around a passage counts as well, except for what `f` leaves out.
/// `talk` tells which conversation is on a shelf, if there is one. The same one may be on several shelves.
///
/// `wordings` are of one question. Each passage that is worth comparing with one of them is compared with all, and
/// has the average of its scores.
pub fn in_company<E>(
    parts: &[Part],
    wordings: &[Asked],
    f: &Filter,
    limits: Limits,
    mut talk: impl FnMut(u32) -> Result<Option<u64>, E>,
) -> Result<Results, E> {
    let (mut first, mut more) = (Vec::new(), false);
    for q in wordings {
        let (places, others) = worth_comparing(parts, q, f, limits);
        first.extend(places);
        more |= others;
    }
    first.sort_unstable();
    first.dedup();
    let one = |q| for_one(parts, q, f, limits, (first.clone(), more), &mut talk);
    let mut all = wordings.iter().map(one).collect::<Result<Vec<_>, E>>()?;
    Ok(if all.len() == 1 { all.remove(0) } else { together(all) })
}

/// The same for one wording, given what is worth comparing.
fn for_one<E>(
    parts: &[Part],
    q: &Asked,
    f: &Filter,
    limits: Limits,
    (first, more): (Vec<Place>, bool),
    talk: impl FnMut(u32) -> Result<Option<u64>, E>,
) -> Result<Results, E> {
    let first_far = compare(parts, q, &first, limits.threads);
    let mut all = Results { found: ranked(parts, q, &first, &first_far), more };
    let mut near = Near { parts, filter: f, talk, steps: Vec::new() };
    // What is around each passage that is found.
    let mut around = Vec::new();
    for f in all.found.iter().take(BEST) {
        around.push(near.around(at(f), None)?);
    }
    let mut compared = Marks::new(parts);
    first.iter().for_each(|&at| _ = compared.add(at));
    let mut others: Vec<Place> = Vec::new();
    for &(other, _) in around.iter().flatten() {
        if compared.add(other) {
            let (part, passage) = ((other >> 32) as u32, other as u32);
            let entry = near.entry(other);
            all.found.push(Found { entry, part, passage, score: 0.0, timely: 0.0, by_itself: false });
            others.push(other);
        }
    }
    for f in &all.found[around.len()..] {
        around.push(near.around(at(f), Some(&compared))?);
    }
    others.sort_unstable();

    let n = q.probes.len();
    let similar = |far: Vec<u16>| -> Vec<f32> {
        far.iter().zip(q.probes.iter().cycle()).map(|(&d, p)| p.similarity(d as u32)).collect()
    };
    let others_fit = similar(compare(parts, q, &others, limits.threads));
    let first_fit = similar(first_far);
    // How close a passage comes to each piece of the question.
    let fits = |at: Place| match first.binary_search(&at) {
        Ok(i) => &first_fit[i * n..][..n],
        Err(_) => {
            let i = others.binary_search(&at).expect("all of them were compared");
            &others_fit[i * n..][..n]
        }
    };
    let weights: f32 = q.weights.iter().sum();
    let mut more = vec![0f32; n];
    for (f, around) in all.found.iter_mut().zip(&around) {
        let own = fits(at(f));
        more.fill(0.0);
        for &(other, away) in around {
            // The rest of the same entry is as near as the message next to it.
            let part = (1..away).fold(NEXT, |part, _| part * FARTHER);
            for ((more, other), own) in more.iter_mut().zip(fits(other)).zip(own) {
                *more = more.max(part * (other - own));
            }
        }
        f.score = own.iter().zip(&more).zip(&q.weights).map(|((o, m), w)| (o + m) * w).sum::<f32>() / weights;
    }
    all.found.sort_unstable_by(best_first);
    Ok(all)
}

/// What several wordings of one question found, as one. What is only next to something else may be missing for some
/// wording, and then fits it no better than the last that is there.
fn together(all: Vec<Results>) -> Results {
    let n = all.len() as f32;
    let last = |r: &Results| r.found.last().map_or(0.0, |f| f.score);
    let least: f32 = all.iter().map(last).sum();
    let more = all.iter().any(|r| r.more);
    let mut one: HashMap<Place, Found> = HashMap::new();
    for r in all {
        let last = last(&r);
        for f in r.found {
            let sum = one.entry(at(&f)).or_insert(Found { score: least, by_itself: false, ..f });
            sum.score += f.score - last;
            sum.by_itself |= f.by_itself;
        }
    }
    let mut found: Vec<Found> = one.into_values().collect();
    found.iter_mut().for_each(|f| f.score /= n);
    found.sort_unstable_by(best_first);
    Results { found, more }
}

fn at(f: &Found) -> Place {
    place(f.part as usize, f.passage as usize)
}

/// Some of the passages.
struct Marks(Vec<Vec<u64>>);
impl Marks {
    fn new(parts: &[Part]) -> Self {
        Self(parts.iter().map(|p| vec![0; p.segment.len().div_ceil(64)]).collect())
    }
    /// Whether it was not there yet.
    fn add(&mut self, at: Place) -> bool {
        let word = &mut self.0[(at >> 32) as usize][at as u32 as usize / 64];
        let before = std::mem::replace(word, *word | 1 << (at % 64));
        before != *word
    }
    fn has(&self, at: Place) -> bool {
        bit(&self.0[(at >> 32) as usize], at as u32 as usize)
    }
}

/// Knows what is next to what.
struct Near<'a, F> {
    parts: &'a [Part<'a>],
    filter: &'a Filter<'a>,
    talk: F,
    steps: Vec<Place>,
}
impl<E, F: FnMut(u32) -> Result<Option<u64>, E>> Near<'_, F> {
    fn entry(&self, at: Place) -> u64 {
        self.parts[(at >> 32) as usize].segment.entries()[at as u32 as usize]
    }

    fn talk(&mut self, at: Place) -> Result<Option<u64>, E> {
        (self.talk)(self.parts[(at >> 32) as usize].segment.shelves()[at as u32 as usize])
    }

    /// The passages around one, or those of them that are in `among`, and how many messages each is away.
    fn around(&mut self, at: Place, among: Option<&Marks>) -> Result<Vec<(Place, usize)>, E> {
        let mut around = Vec::new();
        for back in [true, false] {
            let mut steps = std::mem::take(&mut self.steps);
            steps.clear();
            steps.extend(Walk { parts: self.parts, at, back }.take(LOOK));
            if let Some(among) = among {
                // It takes longer to find out about conversations.
                steps.truncate(steps.iter().rposition(|&s| among.has(s)).map_or(0, |last| last + 1));
            }
            let (mut entry, mut away) = (self.entry(at), 0);
            for &next in &steps {
                if !self.parts[(next >> 32) as usize].may_find(self.filter, next as u32 as usize) {
                    continue;
                }
                if self.entry(next) != entry {
                    let talk = self.talk(at)?;
                    if talk.is_none() || away == MESSAGES {
                        break;
                    }
                    if self.talk(next)? != talk {
                        continue;
                    }
                    (entry, away) = (self.entry(next), away + 1);
                }
                if among.is_none_or(|among| among.has(next)) {
                    around.push((next, away));
                }
            }
            self.steps = steps;
        }
        Ok(around)
    }
}

/// Goes from passage to passage in the order of the log, over those that are gone.
struct Walk<'a> {
    parts: &'a [Part<'a>],
    at: Place,
    back: bool,
}
impl Iterator for Walk<'_> {
    type Item = Place;
    fn next(&mut self) -> Option<Place> {
        loop {
            let (part, i) = ((self.at >> 32) as usize, self.at as u32 as usize);
            let (part, i) = match self.back {
                true if i > 0 => (part, i - 1),
                // Behind its last one, from where the next step goes on.
                true if part > 0 => (part - 1, self.parts[part - 1].segment.len()),
                false if i + 1 < self.parts[part].segment.len() => (part, i + 1),
                false if part + 1 < self.parts.len() => (part + 1, 0),
                _ => return None,
            };
            self.at = place(part, i);
            if i < self.parts[part].segment.len() && !self.parts[part].gone.contains(i) {
                return Some(self.at);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        code::{BITS, signs},
        index::{Gone, Question, passages},
        segment::{Aligned, Passage, Segment},
        testing::Rng,
    };
    use std::sync::Arc;

    /// An entry, its shelf, and the words in it. Two shelves have one conversation on them, and those
    /// from 90 on have none.
    type Said<'a> = (u64, u32, &'a [u16]);

    fn meaning(word: u16) -> Vec<f32> {
        let mut r = Rng::new(word as u64 + 1);
        let v: Vec<f32> = (0..BITS).map(|_| r.unit() - 0.5).collect();
        let long = v.iter().map(|x| x * x).sum::<f32>().sqrt();
        v.iter().map(|x| x / long).collect()
    }
    fn segment(said: &[Said]) -> Segment {
        let codes: Vec<Vec<_>> =
            said.iter().map(|s| s.2.iter().map(|&w| signs(&meaning(w))).collect()).collect();
        let coded: Vec<u16> = (0..100).collect();
        let passages: Vec<Passage> = said
            .iter()
            .zip(&codes)
            .map(|((entry, shelf, pieces), codes)| Passage {
                entry: *entry,
                start: 0,
                end: 1,
                shelf: *shelf,
                at: *entry as i64,
                vector: codes[0],
                pieces,
                coded: &coded[..codes.len()],
                codes,
            })
            .collect();
        Segment::open(Arc::new(Aligned::new(&Segment::build(&passages, 2000, 7)))).unwrap()
    }
    fn ask(parts: &[Part], words: &[u16], f: &Filter) -> Vec<(u64, f32)> {
        let q = Question {
            pieces: words.to_vec(),
            words: words.iter().flat_map(|&w| meaning(w)).collect(),
            whole: meaning(words[0]),
        };
        let q = Asked::new(parts, &q).unwrap();
        let talk = |shelf: u32| Ok::<_, ()>((shelf < 90).then_some(shelf as u64 / 2));
        let limits = Limits { by_words: 3, by_meaning: 3, threads: 2 };
        let found = in_company(parts, &[q.clone()], f, limits, talk).unwrap().found;
        let alone = passages(parts, &q, f, limits).found;
        assert!(found.iter().all(|f| f.by_itself == alone.iter().any(|a| at(a) == at(f))));
        found.iter().map(|f| (f.entry, f.score)).collect()
    }

    #[test]
    fn what_was_said_around_it_counts() {
        // Someone asks about 1 and 2, and gets an answer with 3 in it. Others talk at the same time.
        let said: &[Said] = &[
            (1, 0, &[1, 2, 50]),
            (2, 6, &[60, 61]),
            (3, 1, &[3, 51]),
            (4, 6, &[3, 62]),
            (5, 90, &[3, 63]),
            (6, 91, &[1, 2, 64]),
        ];
        let whole = segment(said);
        let gone = Gone::default();
        let parts = [Part { segment: &whole, gone: &gone }];
        let found = ask(&parts, &[1, 2, 3], &Filter::default());
        let score = |e: u64| found.iter().find(|f| f.0 == e).map_or(0.0, |f| f.1);
        assert!(score(3) > score(4) + 0.1 && score(1) > score(6) + 0.05, "{found:?}");
        // Without a conversation there is nothing around it.
        assert!((score(4) - score(5)).abs() < 0.1, "{found:?}");

        // The answer may be found although nothing of the question is in it, but not if it is not
        // looked for or gone.
        let there = |parts: &[Part], f: &Filter| ask(parts, &[1, 2], f).iter().any(|f| f.0 == 3);
        assert!(there(&parts, &Filter::default()));
        assert!(!there(&parts, &Filter { until: Some(3), ..Filter::default() }));
        assert!(!there(&parts, &Filter { shelves: Some(&[!2, 0]), ..Filter::default() }));
        // Then it does not count for those around it either. Both of these have 1 and 2 in them.
        let first = |f: &Filter| ask(&parts, &[1, 2, 3], f).iter().find(|f| f.0 == 1).unwrap().1;
        let alone = first(&Filter { until: Some(2), ..Filter::default() });
        assert_eq!(first(&Filter { until: Some(3), ..Filter::default() }), alone);
        assert!(score(1) > alone + 0.05, "{found:?}");
        let mut without = Gone::default();
        without.add(&whole, 0);
        let parts = [Part { segment: &whole, gone: &without }];
        assert!(!ask(&parts, &[1, 2], &Filter::default()).iter().any(|f| f.0 == 1 || f.0 == 3 && f.1 > 0.2));
    }

    #[test]
    fn is_the_same_however_the_log_is_cut() {
        let mut r = Rng::new(9);
        for _ in 0..40 {
            let n = 2 + r.below(60) as usize;
            let words: Vec<Vec<u16>> =
                (0..n).map(|_| (0..1 + r.below(5)).map(|_| r.below(40) as u16).collect()).collect();
            let said: Vec<Said> = words
                .iter()
                .enumerate()
                .map(|(i, w)| (i as u64 * 2 / 3, 86 + r.below(6) as u32, &w[..]))
                .collect();
            let dead: Vec<bool> = (0..n).map(|_| r.below(4) == 0).collect();
            let alive: Vec<Said> = said.iter().zip(&dead).filter(|x| !x.1).map(|x| *x.0).collect();
            if alive.is_empty() {
                continue;
            }
            let question = [r.below(40) as u16, r.below(40) as u16];
            let gone = Gone::default();
            let whole = segment(&alive);
            let want = ask(&[Part { segment: &whole, gone: &gone }], &question, &Filter::default());
            let cut = 1 + r.below(n as u64 - 1) as usize;
            let two = [&said[..cut], &said[cut..]].map(segment);
            let mut gone = [Gone::default(), Gone::default()];
            for i in (0..n).filter(|&i| dead[i]) {
                if i < cut { gone[0].add(&two[0], i) } else { gone[1].add(&two[1], i - cut) }
            }
            let parts = [0, 1].map(|i| Part { segment: &two[i], gone: &gone[i] });
            assert_eq!(ask(&parts, &question, &Filter::default()), want);
        }
    }
}
