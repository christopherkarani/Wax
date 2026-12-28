//! Cutting a long text into passages the model can read, at places where a reader would pause.

use std::ops::Range;

#[derive(Clone, Copy, Debug)]
pub struct Cut {
    /// The most word pieces in one passage.
    pub most: usize,
    /// About how many pieces two neighbours share, so that nothing is split from what it refers to.
    pub shared: usize,
}
impl Default for Cut {
    fn default() -> Self {
        Self { most: 256, shared: 32 }
    }
}

/// How good it is to start a new passage after `gap`, the text between two pieces.
fn pause(before: &str, gap: &str) -> u8 {
    let lines = gap.bytes().filter(|&b| b == b'\n').count();
    match lines {
        0 if gap.is_empty() => 0,
        0 if before.ends_with(['.', '!', '?', '。', '！', '？']) => 2,
        0 => 1,
        1 => 3,
        _ => 4,
    }
}

/// Splits `text`, whose word pieces start and end at `at` (in bytes, in order), into ranges of
/// pieces. Every piece is in at least one, and the ranges are in order.
pub fn cut(text: &str, at: &[Range<usize>], c: Cut) -> Vec<Range<usize>> {
    assert!(c.most > 2 * c.shared && c.most > 1);
    let mut out = Vec::new();
    let mut from = 0;
    while at.len() - from > c.most {
        // The best pause for piece `i` to follow, the last one if there are several.
        let best = |r: Range<usize>| {
            r.max_by_key(|&i| {
                (pause(&text[..at[i - 1].end], text.get(at[i - 1].end..at[i].start).unwrap_or("")), i)
            })
        };
        let end = best(from + c.most * 2 / 3..from + c.most + 1).unwrap_or(from + c.most);
        out.push(from..end);
        // Start the next one a little earlier, but never at or before the start of this one.
        from = match c.shared {
            0 => end,
            s => best((end - s).max(from + 1)..end - s / 2 + 1).unwrap_or(end),
        };
    }
    if from < at.len() {
        out.push(from..at.len());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::Rng;

    fn words(text: &str) -> Vec<Range<usize>> {
        let mut out: Vec<Range<usize>> = Vec::new();
        for (i, c) in text.char_indices().filter(|x| !x.1.is_whitespace()) {
            match out.last_mut() {
                Some(l) if l.end == i => l.end += c.len_utf8(),
                _ => out.push(i..i + c.len_utf8()),
            }
        }
        out
    }

    #[test]
    fn short_text_is_one_passage_and_long_text_breaks_at_pauses() {
        let c = Cut { most: 12, shared: 4 };
        assert_eq!(cut("one two", &words("one two"), c), [0..2]);
        assert!(cut("", &[], c).is_empty());
        let t = "a b c d e f g h i. j k l m n o p q r s";
        assert_eq!(cut(t, &words(t), c)[0], 0..9, "after the full stop");
        let t = "a b c d e f g h i. j\nk l m n o p q r s";
        assert_eq!(cut(t, &words(t), c)[0], 0..10, "a new line is a longer pause");
    }

    #[test]
    fn every_piece_is_covered_whatever_the_text() {
        let mut r = Rng::new(6);
        for _ in 0..500 {
            let len = r.below(400) as usize;
            let t: String = (0..len).map(|_| ['a', 'é', ' ', '.', '\n', '好'][r.below(6) as usize]).collect();
            let mut at = words(&t);
            if r.below(2) == 0 {
                at = t.char_indices().map(|(i, c)| i..i + c.len_utf8()).collect();
            }
            let shared = r.below(9) as usize;
            let c = Cut { most: 2 * shared + 2 + r.below(20) as usize, shared };
            let got = cut(&t, &at, c);
            let mut next = 0;
            for w in &got {
                assert!(w.start <= next && w.end > next && w.len() <= c.most, "{got:?}");
                next = w.end;
            }
            assert_eq!(next, at.len());
        }
    }
}
