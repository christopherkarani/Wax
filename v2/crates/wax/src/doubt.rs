//! Notices where the user said that something never happened, though it may have.
//!
//! Someone asks "have I ever used Zotero?" In March they had set it up, and in May they wrote that they
//! had never used anything like it. A language model that reads both mostly believes one of them and does
//! not say a word about the other. So the brief says that there may be two answers. Whether there are is
//! for the reader to find out: no meaning is understood here, only a few English words.

use crate::brief::Source;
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

/// Says that the user denied something that the question is about, if someone who was asked about it before
/// may have said that it was so.
pub(crate) fn line(sources: &[Source]) -> Option<String> {
    let said = || sources.iter().filter(|s| !s.rule && matches!(s.entry.who, Who::User | Who::Member));
    let best = sources.iter().filter(|s| !s.rule).map(|s| s.score).fold(0.0, f32::max);
    let when = |s: &Source| (s.entry.at, s.entry.seq);
    // What came to be only after that is no contradiction.
    let denies = |s: &&Source| {
        s.score >= NEVER * best
            && s.parts
                .iter()
                .any(|p| never(s.entry.text.as_deref().and_then(|t| t.get(p.clone())).unwrap_or("")))
            && said().any(|o| when(o) < when(s) && o.score >= OTHER * best)
    };
    let s = said().filter(denies).max_by(|a, b| a.score.total_cmp(&b.score))?;
    let who = if s.entry.who == Who::User { "the user" } else { "a teammate" };
    Some(format!(
        "\nIn [m{}] {who} says that something never happened. If anything above says that it did, tell of both and ask which is right.\n",
        s.number
    ))
}

/// Whether someone says that they never did something.
fn never(text: &str) -> bool {
    let all = words(text);
    let me = |w: &String| {
        matches!(w.as_str(), "i" | "we" | "have" | "had" | "has" | "i've" | "we've" | "i'd" | "we'd" | "ive")
    };
    all.iter().enumerate().any(|(i, w)| match w.as_str() {
        // Also "I have honestly never".
        "never" => all[i.saturating_sub(2)..i].iter().any(me),
        "ever" => {
            all[i.saturating_sub(2)..i].iter().any(|w| matches!(w.as_str(), "haven't" | "hadn't" | "not"))
        }
        _ => false,
    })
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
        for t in [
            "I've never used any citation software, like Zotero.",
            "And I have honestly never met Kelly",
            "We’ve never sailed at night",
            "I haven't ever been there",
            "I like it, but have never tried it",
        ] {
            assert!(never(t), "{t}");
        }
        for t in [
            "Never push to main.",
            "That never works, does it?",
            "nevertheless I have it",
            "Have you ever?",
            "",
        ] {
            assert!(!never(t), "{t}");
        }
        for q in ["Have I ever met Kelly?", "Hi! did we paint the hull", "Tell me whether I used Zotero"] {
            assert!(asks_whether(q), "{q}");
        }
        for q in ["What did I say about Kelly?", "How is the hull painted?", "every sail we have", ""] {
            assert!(!asks_whether(q), "{q}");
        }
    }
}
