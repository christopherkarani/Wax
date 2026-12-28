//! What is said around a passage: in the rest of its entry, and just before and after it in the same
//! conversation. The words of a question often stand there, because a conversation names its topic only
//! once, and the question for an answer is in another message.

use crate::index::{
    Asked, Filter, Found, Limits, Part, Place, Results, best_first, compare, passages, place,
};
use std::collections::{HashMap, HashSet};

/// How many messages count on each side.
const MESSAGES: usize = 6;
/// If a word fits one of the question better there than any word of the passage does, so much of the
/// difference counts for the message next to it. On the LoCoMo benchmark a little more found the most,
/// and in someone's own conversations with agents a little less. Far more than this harms both.
const NEXT: f32 = 0.4;
/// With each further message it is so much of that.
const FARTHER: f32 = 0.7;
/// How many passages are looked at on each side. Those of other conversations may stand in between, and
/// one entry may be a whole book.
const LOOK: usize = 24;
/// What is around so many of the best may be found too, even if nothing in it fits by itself.
const LED_TO: usize = 100;

/// Like [`passages`], but what is said around a passage counts as well. `talk` tells which conversation
/// is on a shelf, if there is one. The same one may be on several shelves.
pub fn in_company<E>(
    parts: &[Part],
    q: &Asked,
    f: &Filter,
    limits: Limits,
    talk: impl FnMut(u32) -> Result<Option<u64>, E>,
) -> Result<Results, E> {
    let mut all = passages(parts, q, f, limits);
    let mut near = Near { parts, talk, talks: HashMap::new() };
    // Each passage that is found, with those around it.
    let mut around = Vec::new();
    let mut there: HashSet<Place> = all.found.iter().map(at).collect();
    for i in 0..all.found.len().min(LED_TO) {
        around.push(near.around(at(&all.found[i]))?);
        for &(other, _) in &around[i] {
            let (part, passage) = ((other >> 32) as u32, other as u32);
            if parts[part as usize].may_find(f, passage as usize) && there.insert(other) {
                all.found.push(Found { entry: near.entry(other), part, passage, score: 0.0 });
            }
        }
    }
    for f in &all.found[around.len()..] {
        around.push(near.around(at(f))?);
    }

    let mut places: Vec<Place> = around.iter().flatten().map(|x| x.0).chain(there).collect();
    places.sort_unstable();
    places.dedup();
    let n = q.probes.len();
    let far = compare(parts, q, &places, limits.threads);
    let fits: Vec<f32> =
        far.iter().zip(q.probes.iter().cycle()).map(|(&d, p)| p.similarity(d as u32)).collect();
    // How close a passage comes to each piece of the question.
    let fits = |at: Place| {
        let i = places.binary_search(&at).expect("all of them were compared");
        &fits[i * n..][..n]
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

fn at(f: &Found) -> Place {
    place(f.part as usize, f.passage as usize)
}

/// Knows what is next to what.
struct Near<'a, F> {
    parts: &'a [Part<'a>],
    talk: F,
    /// What it said about each shelf.
    talks: HashMap<u32, Option<u64>>,
}
impl<E, F: FnMut(u32) -> Result<Option<u64>, E>> Near<'_, F> {
    fn entry(&self, at: Place) -> u64 {
        self.parts[(at >> 32) as usize].segment.entries()[at as u32 as usize]
    }

    fn talk(&mut self, at: Place) -> Result<Option<u64>, E> {
        let shelf = self.parts[(at >> 32) as usize].segment.shelves()[at as u32 as usize];
        if let Some(talk) = self.talks.get(&shelf) {
            return Ok(*talk);
        }
        let talk = (self.talk)(shelf)?;
        self.talks.insert(shelf, talk);
        Ok(talk)
    }

    /// The passages around one, and how many messages each is away.
    fn around(&mut self, at: Place) -> Result<Vec<(Place, usize)>, E> {
        let talk = self.talk(at)?;
        let mut around = Vec::new();
        for back in [true, false] {
            let (mut entry, mut away) = (self.entry(at), 0);
            for next in (Walk { parts: self.parts, at, back }).take(LOOK) {
                if self.entry(next) != entry {
                    if talk.is_none() || away == MESSAGES {
                        break;
                    }
                    if self.talk(next)? != talk {
                        continue;
                    }
                    (entry, away) = (self.entry(next), away + 1);
                }
                around.push((next, away));
            }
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
        index::{Gone, Question},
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
        let one = |(s, codes): (&Said<'_>, &Vec<_>)| (s.0, s.1, s.2.to_vec(), codes.clone());
        let all: Vec<_> = said.iter().zip(&codes).map(one).collect();
        let passages: Vec<Passage> = all
            .iter()
            .map(|(entry, shelf, pieces, codes)| Passage {
                entry: *entry,
                start: 0,
                end: 1,
                shelf: *shelf,
                at: *entry as i64,
                vector: codes[0],
                pieces,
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
        in_company(parts, &q, f, limits, talk).unwrap().found.iter().map(|f| (f.entry, f.score)).collect()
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
