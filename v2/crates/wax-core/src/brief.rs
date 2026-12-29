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
    /// Whether it is from notes about what was said.
    pub note: bool,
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

/// Of two passages that fit equally well, the shorter one leaves room for more. How much that
/// counts, as a power of the length: this found the most on the LoCoMo and BEAM benchmarks.
/// Choosing single sentences instead of passages was tried there too, and did not find more.
const SHORT: f64 = 0.12;
/// A passage that is hardly longer than its beginning is told in full.
const HARDLY: f64 = 1.5;
/// What fits less than this much of the best only distracts.
const WORTH: f32 = 0.3;
/// Notes that fit less than this much of the best are about something else. On BEAM, 19 of 20 notes about the right
/// conversation fit better.
const FITS: f32 = 0.5;

/// What the room is for.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Way {
    /// The share for notes, which say in few words what was said in many. What they do not take is for the rest.
    notes: f64,
    /// The share for the beginnings of what fits, but not well enough to be told in full. Mostly they say what it was
    /// about, and there is room for four of them in the place of one passage.
    beginnings: f64,
    /// Tokens of such a beginning.
    pub beginning: usize,
    /// What the user said mostly says more in as many words, but this only counts for beginnings.
    user: f64,
}
impl Way {
    /// For a question whose answer stands somewhere. With more beginnings, more messages were found on BEAM and
    /// LongMemEval, but fewer of the facts that someone asked for in their own conversations with agents: those stand
    /// anywhere in a long message.
    pub const PRECISE: Self = Self { notes: 0.0, beginnings: 0.1, beginning: 40, user: 0.1 };
    /// For a question about a whole project, such as how it went, or in what order.
    pub const WIDE: Self = Self { notes: 0.6, beginnings: 0.36, beginning: 25, user: 1.0 };
}

/// What to tell.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Chosen {
    /// The items, by number, the most useful first.
    pub items: Vec<usize>,
    /// Items of further entries, of which only the beginning is to be told.
    pub begun: Vec<usize>,
    /// Whether something worth telling was left out because it did not fit.
    pub more: bool,
}

/// Chooses the most useful items that take no more than `room` tokens together. `label` is how many
/// of them go to what stands in front of an item.
pub fn choose(items: &[Item], room: usize, label: usize, way: Way) -> Chosen {
    let best = items.iter().map(|i| i.score).fold(0.0, f32::max);
    let mut order: Vec<(f64, usize)> = items
        .iter()
        .enumerate()
        .filter(|(_, x)| x.score > 0.0 && x.score >= WORTH * best)
        .map(|(i, x)| (ln(x.score as f64) - SHORT * ln(x.tokens.max(1) as f64), i))
        .collect();
    let sort = |o: &mut Vec<(f64, usize)>| o.sort_unstable_by(|a, b| b.0.total_cmp(&a.0).then(a.1.cmp(&b.1)));
    sort(&mut order);
    let mut order_of_beginnings = order.clone();
    order_of_beginnings.iter_mut().filter(|o| items[o.1].user).for_each(|o| o.0 += way.user);
    sort(&mut order_of_beginnings);
    // Notes on something else do not belong there.
    let fits = |x: &Item| x.note && way.notes > 0.0 && x.score >= FITS * best;
    let notes: Vec<_> = order.iter().filter(|o| fits(&items[o.1])).copied().collect();

    let beginning = way.beginning + label;
    let long = (beginning as f64 * HARDLY) as usize;
    let (mut told, mut headings) = (HashSet::new(), HashSet::new());
    // The entries that are told, and which item of one says where it was only begun.
    let mut entries: HashMap<u64, Option<usize>> = HashMap::new();
    let mut chosen = Chosen::default();
    let share = |of: f64| (room as f64 * of) as usize;
    let mut left = room;
    // What notes say, what fits best, then the beginnings of more, and then whatever else there is still room for.
    let turns = [(&notes, false), (&order, false), (&order_of_beginnings, true), (&order, false)];
    for (turn, (order, begin)) in turns.into_iter().enumerate() {
        let not_for_notes = room - share(way.notes);
        let keep = match turn {
            0 => not_for_notes,
            // Where there are no notes, more passages and above all more beginnings have to do.
            1 => share(way.beginnings) + (left - not_for_notes) - (left - not_for_notes) / 3,
            _ => 0,
        };
        chosen.more = false;
        for (n, &(_, i)) in order.iter().enumerate() {
            let x = &items[i];
            // In the end there may be room for all of what was only begun.
            let before = entries.get(&x.entry).copied();
            let again = turn == 3 && before == Some(Some(i));
            if !again && (told.contains(&x.same) || (begin && before.is_some())) {
                continue;
            }
            let cut = begin && x.tokens > long;
            let heading = if headings.contains(&x.heading) { 0 } else { x.heading_tokens };
            let cost = if cut { beginning } else { x.tokens }.saturating_add(heading);
            let mut free = left.saturating_sub(keep);
            if turn == 1 && n == 0 {
                // The question may after all be about this alone.
                free = free.max(left / 2);
            }
            if again {
                free += beginning;
            }
            // What was told as a beginning would be told twice.
            if cost > free || (!again && matches!(before, Some(Some(_)))) {
                chosen.more = true;
                continue;
            }
            if again {
                left += beginning;
            }
            left -= cost;
            told.insert(x.same);
            entries.insert(x.entry, cut.then_some(i));
            headings.insert(x.heading);
            if cut { &mut chosen.begun } else { &mut chosen.items }.push(i);
        }
    }
    chosen.begun.retain(|&i| entries[&items[i].entry] == Some(i));
    chosen.more |= !chosen.begun.is_empty();
    chosen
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
            note: false,
            tokens,
            same: entry as usize,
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
                    note: r.below(3) == 0,
                    heading: r.below(9),
                    heading_tokens: 12,
                })
                .collect();
            let room = r.below(3000) as usize;
            let way = if r.below(2) > 0 { Way::WIDE } else { Way::PRECISE };
            let chosen = choose(&items, room, 10, way);
            let whole = |i: &usize| chosen.items.contains(i);
            let headings: HashSet<u64> =
                chosen.items.iter().chain(&chosen.begun).map(|&i| items[i].heading).collect();
            let used = headings.len() * 12
                + chosen.items.iter().map(|&i| items[i].tokens).sum::<usize>()
                + chosen.begun.len() * (way.beginning + 10);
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
        let chosen = choose(&items, 2000, 10, Way::PRECISE);
        assert_eq!(chosen.items, [0, 1, 2, 3, 4, 5, 6, 7]);
        assert_eq!(chosen.begun, (8..15).collect::<Vec<_>>());
        // The user's words come first, and what is hardly longer than a beginning is told in full.
        let mut items = items;
        items[20] = Item { user: true, ..items[20] };
        items[8].tokens = 60;
        let chosen = choose(&items, 2000, 10, Way::PRECISE);
        assert!(chosen.begun.contains(&20) && chosen.items.contains(&8), "{chosen:?}");
    }

    #[test]
    fn a_wide_one_begins_with_notes_and_leaves_no_room_empty() {
        let said = |n: u64| (0..n).map(|i| item(0.8 - i as f32 / 100.0, i * 9, 100)).collect::<Vec<_>>();
        let note = |score| [vec![Item { note: true, ..item(score, 999, 400) }], said(30)].concat();
        let wide = |items: &[Item], room| choose(items, room, 10, Way::WIDE);
        assert_eq!(wide(&note(0.5), 1000).items[0], 0);
        assert!(!choose(&note(0.5), 1000, 10, Way::PRECISE).items.contains(&0));
        // One that is about something else has to wait like everything else.
        let chosen = wide(&note(0.35), 1000);
        assert!(!chosen.items.contains(&0) && chosen.begun.len() > 15, "{chosen:?}");
        // What fits best is told in full, and so is all else for which there is room in the end.
        assert_eq!(wide(&said(30), 300).items, [0]);
        assert_eq!(wide(&[item(0.8, 1, 900)], 1000).items, [0]);
        let chosen = wide(&said(9), 1000);
        assert!(chosen.items.len() == 9 && chosen.begun.is_empty() && !chosen.more, "{chosen:?}");
    }

    #[test]
    fn leaves_out_repetition_and_what_does_not_fit() {
        let again = Item { same: 1, ..item(0.8, 20, 9) };
        let items = [item(0.8, 1, 9), again, item(0.7, 30, 9), item(0.2, 40, 9), item(-0.1, 50, 9)];
        let mut chosen = choose(&items, 10_000, 10, Way::PRECISE);
        chosen.items.sort_unstable();
        assert_eq!(chosen, Chosen { items: vec![0, 2], ..Chosen::default() });
        assert_eq!(choose(&items, 10, 10, Way::PRECISE), Chosen { more: true, ..Chosen::default() });
        assert_eq!(choose(&[], 1000, 10, Way::PRECISE), Chosen::default());
    }

    #[test]
    fn prefers_short_passages() {
        assert_eq!(choose(&[item(0.61, 1, 300), item(0.6, 9, 20)], 1000, 10, Way::PRECISE).items, [1, 0]);
    }

    #[test]
    fn counts_tokens() {
        assert_eq!((tokens(0, 0), tokens(9, 40), tokens(1, 2000)), (0, 14, 500));
    }
}
