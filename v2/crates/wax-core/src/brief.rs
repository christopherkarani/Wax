//! Choosing what to tell a language model when there is room for only so many tokens.

use crate::index::ln;
use std::collections::HashSet;

/// A passage that could be told.
#[derive(Clone, Copy, Debug)]
pub struct Item<'a> {
    /// How well it fits the question.
    pub score: f32,
    pub entry: u64,
    /// Its word pieces. Two passages with the same ones say the same.
    pub pieces: &'a [u16],
    /// Passages with the same one are told under one heading.
    pub heading: u64,
    /// The conversation it is from, if it is from one.
    pub conversation: Option<u64>,
}

/// About how many tokens a text with so many word pieces is.
///
/// Every language model counts differently. This is what Claude Sonnet 5.5 counted, on average, for
/// 300 prompts full of conversations about programming, where a single one was off by about 11%.
/// Many other models count fewer, so for them a brief is smaller than was asked for.
pub fn tokens(pieces: usize) -> usize {
    (pieces * 14).div_ceil(9)
}

/// Tokens for the number of a source and for who said it, and for a heading with a date.
pub const LABEL: usize = 8;
pub const HEADING: usize = 9;

/// Whether what was said just before or after fits as well says something about what was said in
/// between, but less than a passage itself does.
const AROUND: f32 = 0.2;
/// Of two passages that fit equally well, the shorter one leaves room for more. How much that
/// counts, as a power of the length: this found the most on the LoCoMo and BEAM benchmarks.
/// Choosing single sentences instead of passages was tried there too, and did not find more.
const SHORT: f64 = 0.15;
/// What fits less than this much of the best, all things considered, only distracts.
const WORTH: f32 = 0.4;

/// The items to tell, by number, the most useful first.
pub fn choose(items: &[Item], room: usize) -> Vec<usize> {
    let best = items.iter().map(|i| i.score).fold(0.0, f32::max);
    let around = around(items);
    let mut order: Vec<(f64, usize)> = items
        .iter()
        .enumerate()
        .map(|(i, x)| (i, x, x.score + AROUND * around[i]))
        .filter(|(_, x, score)| x.score > 0.0 && *score >= WORTH * best && !x.pieces.is_empty())
        .map(|(i, x, score)| (ln(score as f64) - SHORT * ln((LABEL + tokens(x.pieces.len())) as f64), i))
        .collect();
    order.sort_unstable_by(|a, b| b.0.total_cmp(&a.0).then(a.1.cmp(&b.1)));

    let (mut told, mut headings, mut chosen) = (HashSet::new(), HashSet::new(), Vec::new());
    let mut left = room;
    for (_, i) in order {
        let x = &items[i];
        let heading = if headings.contains(&x.heading) { 0 } else { HEADING };
        let cost = heading + LABEL + tokens(x.pieces.len());
        if cost <= left && told.insert(x.pieces) {
            left -= cost;
            headings.insert(x.heading);
            chosen.push(i);
        }
    }
    chosen
}

/// For each item, the score of the better of the entries just before and after it in the same
/// conversation. Entries that are not among the items count as much as the worst that is.
fn around(items: &[Item]) -> Vec<f32> {
    /// Other conversations may have been going on at the same time, so numbers can be left out.
    const NEAR: u64 = 4;
    let worst = items.iter().map(|i| i.score).fold(f32::INFINITY, f32::min).max(0.0);
    let mut by_place: Vec<usize> = (0..items.len()).filter(|&i| items[i].conversation.is_some()).collect();
    by_place.sort_unstable_by_key(|&i| (items[i].conversation, items[i].entry));
    let entries: Vec<&[usize]> = by_place
        .chunk_by(|&a, &b| (items[a].conversation, items[a].entry) == (items[b].conversation, items[b].entry))
        .collect();
    let mut around = vec![worst; items.len()];
    for two in entries.windows(2) {
        let (a, b) = (&items[two[0][0]], &items[two[1][0]]);
        if a.conversation != b.conversation || b.entry - a.entry > NEAR {
            continue;
        }
        let best = |of: &[usize]| of.iter().map(|&i| items[i].score).fold(worst, f32::max);
        for (one, other) in [(two[0], two[1]), (two[1], two[0])] {
            let s = best(other);
            one.iter().for_each(|&i| around[i] = around[i].max(s));
        }
    }
    around
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::Rng;

    fn item(score: f32, entry: u64, pieces: &[u16]) -> Item<'_> {
        Item { score, entry, pieces, heading: 1, conversation: Some(1) }
    }

    #[test]
    fn keeps_to_the_room_and_wastes_little_of_it() {
        let mut r = Rng::new(8);
        for _ in 0..300 {
            let texts: Vec<Vec<u16>> = (0..r.below(80))
                .map(|_| (0..1 + r.below(200)).map(|_| r.below(30000) as u16).collect())
                .collect();
            let items: Vec<Item> = texts
                .iter()
                .enumerate()
                .map(|(i, t)| Item {
                    score: 0.5 + r.unit() * 0.5,
                    entry: i as u64 * r.below(3),
                    pieces: t,
                    heading: r.below(9),
                    conversation: (r.below(3) > 0).then(|| r.below(9)),
                })
                .collect();
            let room = r.below(3000) as usize;
            let chosen = choose(&items, room);
            let headings: HashSet<u64> = chosen.iter().map(|&i| items[i].heading).collect();
            let size = |&i: &usize| LABEL + tokens(items[i].pieces.len());
            let used = headings.len() * HEADING + chosen.iter().map(size).sum::<usize>();
            assert!(used <= room);
            for i in (0..items.len()).filter(|i| !chosen.contains(i)) {
                assert!(used + HEADING + size(&i) > room, "there was room for more");
            }
        }
    }

    #[test]
    fn leaves_out_repetition_and_what_does_not_fit() {
        let (a, b, c) = ([1, 2, 3], [4, 5], [6]);
        let items =
            [item(0.8, 1, &a), item(0.8, 20, &a), item(0.7, 30, &b), item(0.25, 40, &c), item(-0.1, 50, &c)];
        let mut chosen = choose(&items, 10_000);
        chosen.sort_unstable();
        assert_eq!(chosen, [0, 2]);
        assert!(choose(&items, 10).is_empty() && choose(&[], 1000).is_empty());
    }

    #[test]
    fn prefers_short_passages_and_those_in_good_company() {
        let (long, short, other) = ([7; 200], [8; 10], [9; 10]);
        assert_eq!(choose(&[item(0.61, 1, &long), item(0.6, 9, &short)], 1000), [1, 0]);
        let beside = [item(0.6, 50, &other), item(0.6, 10, &short), item(0.9, 11, &long)];
        assert_eq!(choose(&beside, 50), [1]);
        let apart =
            [item(0.6, 50, &other), item(0.6, 10, &short), Item { conversation: Some(2), ..beside[2] }];
        assert_eq!(choose(&apart, 50), [0]);
    }
}
