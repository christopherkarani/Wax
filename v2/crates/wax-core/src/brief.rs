//! Choosing what to tell a language model when there is room for only so many tokens.

use crate::index::ln;
use std::collections::HashSet;

/// A passage that could be told.
#[derive(Clone, Copy, Debug, Default)]
pub struct Item {
    /// How well it fits the question.
    pub score: f32,
    /// How many tokens it takes, with what stands in front of it.
    pub tokens: usize,
    /// Items with the same number say the same.
    pub same: usize,
    pub entry: u64,
    /// The conversation it is from, if it is from one.
    pub conversation: Option<u64>,
    /// Items with the same one are told under one heading, and how many tokens that takes.
    pub heading: u64,
    pub heading_tokens: usize,
}

/// About how many tokens a text is, given the number of its word pieces and of its bytes.
///
/// Every language model counts differently. 14 for 9 pieces is what Claude Sonnet 5.5 counted, on
/// average, for 300 prompts full of conversations about programming, where a single one was off by
/// about 11%. Many other models count fewer, so for them a brief is smaller than was asked for.
/// Wax's own model takes long strange words, and words in many scripts, for a single piece, so
/// there the bytes decide.
pub fn tokens(pieces: usize, bytes: usize) -> usize {
    (pieces * 14).div_ceil(9).max(bytes.div_ceil(4))
}

/// Whether what was said just before or after fits as well says something about what was said in
/// between, but less than a passage itself does.
const AROUND: f32 = 0.2;
/// Of two passages that fit equally well, the shorter one leaves room for more. How much that
/// counts, as a power of the length: this found the most on the LoCoMo and BEAM benchmarks.
/// Choosing single sentences instead of passages was tried there too, and did not find more.
const SHORT: f64 = 0.15;
/// What fits less than this much of the best, all things considered, only distracts.
const WORTH: f32 = 0.4;

/// What to tell.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Chosen {
    /// The items, by number, the most useful first.
    pub items: Vec<usize>,
    /// Whether something worth telling was left out because it did not fit.
    pub more: bool,
}

/// Chooses the most useful items that take no more than `room` tokens together.
pub fn choose(items: &[Item], room: usize) -> Chosen {
    let best = items.iter().map(|i| i.score).fold(0.0, f32::max);
    let around = around(items);
    let mut order: Vec<(f64, usize)> = items
        .iter()
        .enumerate()
        .map(|(i, x)| (i, x, x.score + AROUND * around[i]))
        .filter(|(_, x, score)| x.score > 0.0 && *score >= WORTH * best)
        .map(|(i, x, score)| (ln(score as f64) - SHORT * ln(x.tokens.max(1) as f64), i))
        .collect();
    order.sort_unstable_by(|a, b| b.0.total_cmp(&a.0).then(a.1.cmp(&b.1)));

    let (mut told, mut headings) = (HashSet::new(), HashSet::new());
    let (mut chosen, mut left) = (Chosen::default(), room);
    for (_, i) in order {
        let x = &items[i];
        if told.contains(&x.same) {
            continue;
        }
        let heading = if headings.contains(&x.heading) { 0 } else { x.heading_tokens };
        let cost = x.tokens.saturating_add(heading);
        if cost > left {
            chosen.more = true;
            continue;
        }
        left -= cost;
        told.insert(x.same);
        headings.insert(x.heading);
        chosen.items.push(i);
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

    fn item(score: f32, entry: u64, tokens: usize) -> Item {
        Item {
            score,
            entry,
            tokens,
            same: entry as usize,
            conversation: Some(1),
            heading: 1,
            heading_tokens: 10,
        }
    }

    #[test]
    fn keeps_to_the_room_and_wastes_little_of_it() {
        let mut r = Rng::new(8);
        for _ in 0..300 {
            let items: Vec<Item> = (0..r.below(80))
                .map(|i| Item {
                    score: 0.5 + r.unit() * 0.5,
                    tokens: 1 + r.below(300) as usize,
                    same: i as usize,
                    entry: i * r.below(3),
                    conversation: (r.below(3) > 0).then(|| r.below(9)),
                    heading: r.below(9),
                    heading_tokens: 12,
                })
                .collect();
            let room = r.below(3000) as usize;
            let chosen = choose(&items, room);
            let headings: HashSet<u64> = chosen.items.iter().map(|&i| items[i].heading).collect();
            let used = headings.len() * 12 + chosen.items.iter().map(|&i| items[i].tokens).sum::<usize>();
            assert!(used <= room);
            assert_eq!(chosen.more, chosen.items.len() < items.len());
            for i in (0..items.len()).filter(|i| !chosen.items.contains(i)) {
                assert!(used + 12 + items[i].tokens > room, "there was room for more");
            }
        }
    }

    #[test]
    fn leaves_out_repetition_and_what_does_not_fit() {
        let again = Item { same: 1, ..item(0.8, 20, 9) };
        let items = [item(0.8, 1, 9), again, item(0.7, 30, 9), item(0.25, 40, 9), item(-0.1, 50, 9)];
        let mut chosen = choose(&items, 10_000);
        chosen.items.sort_unstable();
        assert_eq!(chosen, Chosen { items: vec![0, 2], more: false });
        assert_eq!(choose(&items, 10), Chosen { items: vec![], more: true });
        assert_eq!(choose(&[], 1000), Chosen::default());
    }

    #[test]
    fn prefers_short_passages_and_those_in_good_company() {
        assert_eq!(choose(&[item(0.61, 1, 300), item(0.6, 9, 20)], 1000).items, [1, 0]);
        let beside = [item(0.6, 50, 20), item(0.6, 10, 20), item(0.9, 11, 300)];
        assert_eq!(choose(&beside, 40).items, [1]);
        let apart = [beside[0], beside[1], Item { conversation: Some(2), ..beside[2] }];
        assert_eq!(choose(&apart, 40).items, [0]);
    }

    #[test]
    fn counts_tokens() {
        assert_eq!((tokens(0, 0), tokens(9, 40), tokens(1, 2000)), (0, 14, 500));
    }
}
