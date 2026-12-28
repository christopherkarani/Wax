//! Choosing what to tell a language model when there is room for only so many tokens.

use crate::index::ln;
use std::collections::{HashMap, HashSet};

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
    /// Whether the user said it.
    pub user: bool,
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
/// The share of the room for the beginnings of what fits, but not well enough to be told in full.
/// Mostly they say what it was about, and there is room for four of them in the place of one
/// passage, so questions about a whole project find far more of what they need. A larger share found
/// even more on BEAM and LongMemEval, but fewer words of the right answers.
const BEGINNINGS: f64 = 0.35;
/// Tokens of such a beginning. A passage that is hardly longer than that is told in full.
pub const BEGINNING: usize = 40;
const HARDLY: f64 = 1.5;
/// What the user said mostly says more in as many words, but this only counts for beginnings.
const USER: f64 = 0.1;
/// What fits less than this much of the best, all things considered, only distracts.
const WORTH: f32 = 0.4;

/// What to tell.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Chosen {
    /// The items, by number, the most useful first.
    pub items: Vec<usize>,
    /// Items of further entries, of which only the beginning is to be told: [`BEGINNING`] tokens.
    pub begun: Vec<usize>,
    /// Whether something worth telling was left out because it did not fit.
    pub more: bool,
}

/// Chooses the most useful items that take no more than `room` tokens together. `label` is how many
/// of them go to what stands in front of an item.
pub fn choose(items: &[Item], room: usize, label: usize) -> Chosen {
    let best = items.iter().map(|i| i.score).fold(0.0, f32::max);
    let around = around(items);
    let mut order: Vec<(f64, usize)> = items
        .iter()
        .enumerate()
        .map(|(i, x)| (i, x, x.score + AROUND * around[i]))
        .filter(|(_, x, score)| x.score > 0.0 && *score >= WORTH * best)
        .map(|(i, x, score)| (ln(score as f64) - SHORT * ln(x.tokens.max(1) as f64), i))
        .collect();
    let sort = |o: &mut Vec<(f64, usize)>| o.sort_unstable_by(|a, b| b.0.total_cmp(&a.0).then(a.1.cmp(&b.1)));
    sort(&mut order);
    let mut order_of_beginnings = order.clone();
    order_of_beginnings.iter_mut().filter(|o| items[o.1].user).for_each(|o| o.0 += USER);
    sort(&mut order_of_beginnings);

    let beginning = BEGINNING + label;
    let long = (beginning as f64 * HARDLY) as usize;
    let (mut told, mut entries, mut headings) = (HashSet::new(), HashMap::new(), HashSet::new());
    let mut chosen = Chosen::default();
    let kept = (room as f64 * BEGINNINGS) as usize;
    let mut left = room - kept;
    // What fits best, then the beginnings of more, and then whatever else there is still room for.
    for (order, begin, more) in [(&order, false, 0), (&order_of_beginnings, true, kept), (&order, false, 0)] {
        left += more;
        chosen.more = false;
        for &(_, i) in order {
            let x = &items[i];
            if told.contains(&x.same) || (begin && entries.contains_key(&x.entry)) {
                continue;
            }
            let cut = begin && x.tokens > long;
            let heading = if headings.contains(&x.heading) { 0 } else { x.heading_tokens };
            let cost = if cut { beginning } else { x.tokens }.saturating_add(heading);
            // What was told as a beginning would be told twice.
            if cost > left || entries.get(&x.entry) == Some(&true) {
                chosen.more = true;
                continue;
            }
            left -= cost;
            told.insert(x.same);
            entries.insert(x.entry, cut);
            headings.insert(x.heading);
            if cut { &mut chosen.begun } else { &mut chosen.items }.push(i);
        }
    }
    chosen.more |= !chosen.begun.is_empty();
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
            user: false,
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
                    user: r.below(2) > 0,
                    conversation: (r.below(3) > 0).then(|| r.below(9)),
                    heading: r.below(9),
                    heading_tokens: 12,
                })
                .collect();
            let room = r.below(3000) as usize;
            let chosen = choose(&items, room, 10);
            let whole = |i: &usize| chosen.items.contains(i);
            let headings: HashSet<u64> =
                chosen.items.iter().chain(&chosen.begun).map(|&i| items[i].heading).collect();
            let used = headings.len() * 12
                + chosen.items.iter().map(|&i| items[i].tokens).sum::<usize>()
                + chosen.begun.len() * (BEGINNING + 10);
            assert!(used <= room);
            assert_eq!(chosen.more, chosen.items.len() < items.len());
            let begun: HashSet<u64> = chosen.begun.iter().map(|&i| items[i].entry).collect();
            assert_eq!(begun.len(), chosen.begun.len());
            assert!(chosen.items.iter().all(|&i| !begun.contains(&items[i].entry)), "told twice");
            for i in (0..items.len()).filter(|i| !whole(i) && !begun.contains(&items[*i].entry)) {
                assert!(used + 12 + items[i].tokens > room, "there was room for more");
            }
        }
    }

    #[test]
    fn begins_more_than_it_tells() {
        let items: Vec<Item> = (0..40).map(|i| item(0.8 - i as f32 / 100.0, i * 9, 200)).collect();
        let chosen = choose(&items, 2000, 10);
        assert_eq!(chosen.items, [0, 1, 2, 3, 4, 5]);
        assert_eq!(chosen.begun, (6..21).collect::<Vec<_>>());
        // The user's words come first, and what is hardly longer than a beginning is told in full.
        let mut items = items;
        items[25] = Item { user: true, ..items[25] };
        items[6].tokens = 60;
        let chosen = choose(&items, 2000, 10);
        assert!(chosen.begun.contains(&25) && chosen.items.contains(&6), "{chosen:?}");
    }

    #[test]
    fn leaves_out_repetition_and_what_does_not_fit() {
        let again = Item { same: 1, ..item(0.8, 20, 9) };
        let items = [item(0.8, 1, 9), again, item(0.7, 30, 9), item(0.25, 40, 9), item(-0.1, 50, 9)];
        let mut chosen = choose(&items, 10_000, 10);
        chosen.items.sort_unstable();
        assert_eq!(chosen, Chosen { items: vec![0, 2], ..Chosen::default() });
        assert_eq!(choose(&items, 10, 10), Chosen { more: true, ..Chosen::default() });
        assert_eq!(choose(&[], 1000, 10), Chosen::default());
    }

    #[test]
    fn prefers_short_passages_and_those_in_good_company() {
        assert_eq!(choose(&[item(0.61, 1, 300), item(0.6, 9, 20)], 1000, 10).items, [1, 0]);
        let beside = [item(0.6, 50, 20), item(0.6, 10, 20), item(0.9, 11, 300)];
        assert_eq!(choose(&beside, 40, 10).items, [1]);
        let apart = [beside[0], beside[1], Item { conversation: Some(2), ..beside[2] }];
        assert_eq!(choose(&apart, 40, 10).items, [0]);
    }

    #[test]
    fn counts_tokens() {
        assert_eq!((tokens(0, 0), tokens(9, 40), tokens(1, 2000)), (0, 14, 500));
    }
}
