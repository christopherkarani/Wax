//! Notices where the user said that something never happened, though it may have.
//!
//! Someone asks "have I ever used Zotero?" In March they had set it up, and in May they wrote that they
//! had never used anything like it. A language model that reads both mostly believes one of them and does
//! not say a word about the other. So the brief says that there may be two answers. Whether there are is
//! for the reader to find out: no meaning is understood here, only a few English words.

use crate::brief::Source;
use std::collections::HashSet;
use wax_store::Who;

/// What fits a question less than this much of the best says nothing about the very thing.
const NEVER: f32 = 0.9;
const OTHER: f32 = 0.6;

/// Whether a question can be answered with yes or no, in English.
pub(crate) fn asks_whether(question: &str) -> bool {
    const FIRST: [&str; 14] = [
        "have", "haven't", "has", "hasn't", "had", "did", "didn't", "do", "does", "am", "is", "are", "was",
        "were",
    ];
    question.split(['.', '?', '!', ',', ':', ';', '\n']).any(|s| {
        let all = words(s);
        all.first().is_some_and(|w| FIRST.contains(&w.as_str()))
            || all.iter().any(|w| w == "whether" || w == "ever")
    })
}

/// Points out where somebody denied what the question is about, if they may have said before that it was so.
pub(crate) fn line(question: &str, sources: &[Source]) -> Option<String> {
    let said = || sources.iter().filter(|s| !s.rule && matches!(s.entry.who, Who::User | Who::Member));
    let best = sources.iter().filter(|s| !s.rule).map(|s| s.score).fold(0.0, f32::max);
    let same = |a: &Source, b: &Source| (a.entry.who, &a.entry.by) == (b.entry.who, &b.entry.by);
    // What came to be only after that is no contradiction.
    let before = |a: &Source, b: &Source| (a.entry.at, a.entry.seq) < (b.entry.at, b.entry.seq);
    let about = subjects(question);
    let denies = |s: &&Source| {
        let text = s.entry.text.as_deref().unwrap_or("");
        s.score >= NEVER * best
            && s.parts.iter().any(|p| denied(text.get(p.clone()).unwrap_or(""), &about))
            && said().any(|o| before(o, s) && same(o, s) && o.score >= OTHER * best)
    };
    let s = said().filter(denies).max_by(|a, b| a.score.total_cmp(&b.score))?;
    let who = if s.entry.who == Who::User { "the user" } else { "a teammate" };
    Some(format!(
        "\nIn [m{}] {who} says \"never\". If that contradicts something else here, say so and ask which is right.\n",
        s.number
    ))
}

/// Whether a sentence says that the one who wrote it never did something, in a word that the question has too.
fn denied(text: &str, about: &HashSet<String>) -> bool {
    text.split(['.', '!', '?', '\n']).any(|s| never(&words(s)) && !subjects(s).is_disjoint(about))
}
fn never(all: &[String]) -> bool {
    let before = |i: usize, n: usize| i.checked_sub(n).map_or("", |i| &*all[i]);
    let is_me = |w: &str| {
        matches!(w, "i" | "we" | "i've" | "we've" | "i'd" | "we'd" | "ive" | "have" | "had" | "has")
    };
    all.iter().enumerate().any(|(i, w)| match w.as_str() {
        // Not "have I never", which asks.
        "never" if matches!(before(i, 1), "i" | "we") && matches!(before(i, 2), "have" | "had") => false,
        // Also "I have honestly never".
        "never" => is_me(before(i, 1)) || is_me(before(i, 2)),
        "ever" => [1, 2].iter().any(|&n| matches!(before(i, n), "haven't" | "hadn't" | "not")),
        _ => false,
    })
}

/// The beginnings of the words that say what a text is about.
fn subjects(text: &str) -> HashSet<String> {
    const OTHER: &str = "have haven't has had hadn't been did didn't does doing done was were are you your our the and for \
        with any ever never not that that's this these them they what when which how why who can could would should \
        will into from about before after than then there here some something anything anyone one all also only just \
        really actually like need want know get got but out its it's i've we've i'd i'm";
    let other: HashSet<&str> = OTHER.split_whitespace().collect();
    let all = words(text).into_iter().filter(|w| w.chars().count() > 2 && !other.contains(&**w));
    all.map(|w| w.chars().take(5).collect()).collect()
}

fn words(text: &str) -> Vec<String> {
    let text = text.to_lowercase().replace('’', "'");
    let bare = |w: &str| w.trim_matches('\'').to_owned();
    text.split(|c: char| !c.is_alphanumeric() && c != '\'').map(bare).filter(|w| !w.is_empty()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn knows_who_denies_and_who_asks() {
        let denied = |t: &str| denied(t, &subjects("Have I ever used Zotero or met Kelly at night?"));
        for t in [
            "I've never used any citation software, like Zotero.",
            "Hi. And I have honestly never met Kelly",
            "We’ve never sailed at night",
            "I haven't ever used it",
            "I like it, but have never used it",
        ] {
            assert!(denied(t), "{t}");
        }
        for t in [
            "Never use Zotero.",
            "Have I never used Zotero?",
            "I've never tried them",
            "Zotero is all I have. Never mind",
            "Zotero never works, does it?",
            "nevertheless I have Zotero",
            "",
        ] {
            assert!(!denied(t), "{t}");
        }
        for q in ["Have I ever met Kelly?", "Hi! did we paint the hull", "Tell me whether I used Zotero"] {
            assert!(asks_whether(q), "{q}");
        }
        for q in ["What did I say about Kelly?", "How is the hull painted?", "every sail we have", ""] {
            assert!(!asks_whether(q), "{q}");
        }
    }
}
