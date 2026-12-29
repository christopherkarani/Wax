//! What a question to a memory is about. "What did I say about the car?" is about the car, but in a store with little
//! in it, "I said" sets some memory apart just as well, whatever that is about.

use std::ops::Range;

use crate::when::times;

/// Words that only ask, or that say who said something to whom.
#[rustfmt::skip]
const ASK: &[&str] = &[
    "a", "again", "all", "already", "also", "am", "and", "any", "anything", "are", "aren", "ask", "asked", "asking", "been",
    "before", "can", "could", "couldn", "d", "did", "didn", "do", "does", "doesn", "don", "else", "ever", "everything",
    "for", "had", "has", "hasn", "have", "haven", "hello", "hey", "hi", "how", "i", "is", "isn", "it", "just", "ll", "m",
    "me", "no", "of", "ok", "okay", "on", "once", "please", "re", "s", "saying", "so", "something", "speak", "speaking",
    "spoke", "spoken", "still", "stuff", "t", "talk", "talked", "talking", "telling", "that", "the", "there", "they",
    "thing", "things", "think", "thinking", "this", "thought", "to", "us", "ve", "was", "wasn", "we", "were", "what",
    "when", "where", "which", "who", "why", "will", "with", "would", "write", "written", "wrote", "you",
];
/// Those of them that also ask without "about", as in "Did I mention that Ana is back?"
#[rustfmt::skip]
const TELL: &[&str] = &[
    "agree", "agreed", "decide", "decided", "discuss", "discussed", "know", "mention", "mentioned", "recall", "remember",
    "remind", "said", "say", "tell", "told",
];
/// What may come between those and what they are about.
const TO: &[&str] = &["if", "me", "of", "on", "that", "to", "us", "you"];
/// Of the times that a question names, those that are over have one of these.
const AGO: &[&str] =
    &["ago", "earlier", "last", "lately", "previous", "recently", "this", "today", "yesterday"];
/// If one of these comes before it, a time belongs to what the question is about.
const OF: &[&str] = &[
    "a", "after", "an", "are", "before", "by", "due", "for", "from", "is", "of", "since", "the", "till",
    "until", "was", "were",
];
/// "The talk about yoga" is something that somebody may look for.
const NAMES: &[&str] = &["a", "an", "the"];

/// Whether a word says nothing about what somebody wants to know.
pub(crate) fn only_asks(word: &str) -> bool {
    word == "about" || ASK.contains(&word) || TELL.contains(&word)
}

/// The parts of a question that only ask, in bytes: up to what it is about, and when that was said, for a memory seldom
/// tells its own time. None if it does not begin with such words, or has nothing else.
pub fn only_asking(question: &str) -> Vec<Range<usize>> {
    let times = times(question);
    let of_time = |at: usize| times.iter().any(|t| t.contains(&at));
    let (mut told, mut about) = (None, None);
    let mut before = "";
    let mut to = false;
    for (at, word, is_new) in words(question).filter(|w| !of_time(w.0)) {
        let lower = word.to_lowercase();
        let is = |some: &[&str]| some.contains(&&*lower);
        // Will, IT and US are not the words that they look like.
        let is_name = !is_new && word != "I" && word.starts_with(char::is_uppercase);
        let is_noun = NAMES.contains(&before) && (is(TELL) || is(&["ask", "speak", "talk", "write"]));
        if is_name || is_noun || !only_asks(&lower) {
            // The first word that is more than a question.
            let Some(subject) = about.or(told) else { return Vec::new() };
            let later = times.into_iter().filter(|t| t.start >= subject && is_when_said(question, t));
            return [0..subject].into_iter().chain(later).collect();
        }
        if about.is_none() {
            let end = at + word.len();
            if lower == "about" {
                about = Some(next(question, end));
            } else if is(TELL) && !before.is_empty() {
                told = Some(next(question, end));
                to = true;
            } else if to && is(TO) {
                told = Some(next(question, end));
            } else {
                to = false;
            }
        }
        before = word;
    }
    Vec::new()
}

/// Whether the time at the end of a question says when something was said, as in "about the car last week". What comes
/// "on Friday" or "in May" may be what it is about, and so may what is "due today", or "the Today screen".
fn is_when_said(question: &str, time: &Range<usize>) -> bool {
    let all = question[time.clone()].to_lowercase();
    let is_ago = all.split(|c: char| !c.is_alphanumeric()).any(|w| AGO.contains(&w));
    let before = words(&question[..time.start]).last().map_or(String::new(), |w| w.1.to_lowercase());
    let is_end = !question[time.end..].contains(char::is_alphanumeric);
    is_ago && is_end && !OF.contains(&&*before)
}

/// Each word, where it is, and whether it begins a sentence.
fn words(text: &str) -> impl Iterator<Item = (usize, &str, bool)> {
    // "On-call" and "A/B" are words of their own.
    let within = |c: char| c.is_alphanumeric() || "-/&_".contains(c);
    let mut last = 0;
    text.split(move |c: char| !within(c)).filter(|w| !w.is_empty()).map(move |word| {
        let at = word.as_ptr() as usize - text.as_ptr() as usize;
        let is_new = last == 0 || text[last..at].contains(['.', '!', '?', '\n', ':']);
        last = at + word.len();
        (at, word, is_new)
    })
}

/// Where the next word begins.
fn next(text: &str, from: usize) -> usize {
    text[from..].find(char::is_alphanumeric).map_or(text.len(), |n| from + n)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn left(question: &str) -> String {
        let out = only_asking(question);
        let kept = question.char_indices().filter(|(i, _)| !out.iter().any(|o| o.contains(i)));
        kept.map(|(_, c)| c).collect()
    }

    #[test]
    fn finds_what_a_question_is_about() {
        for (question, about) in [
            ("What did I say about the car?", "the car?"),
            ("do you remember what I told you about my passport", "my passport"),
            ("What's that thing I told you about the car?", "the car?"),
            ("Didn't I tell you about \"Émile\"?", "Émile\"?"),
            ("Hi! What was I saying about the Café?", "the Café?"),
            ("what about yoga", "yoga"),
            ("Did I ever mention that Priya is allergic?", "Priya is allergic?"),
            ("can you tell me the wifi password", "the wifi password"),
            ("have we talked about the dog before?", "the dog before?"),
            // When it was said is nothing that a memory says.
            ("what did I say today about the car?", "the car?"),
            ("What did we decide last Monday about the car?", "the car?"),
            ("What did I tell you about the car last week?", "the car ?"),
            ("Did I mention the car yesterday?", "the car ?"),
            // Or it is.
            ("what did I say about the Today screen", "the Today screen"),
            ("what did I tell you about yesterday's incident", "yesterday's incident"),
            ("Did I mention that the rent is due on Friday?", "the rent is due on Friday?"),
            ("what did I say about the rent that is due today", "the rent that is due today"),
            ("What did we decide about the deadline of 4 December?", "the deadline of 4 December?"),
            // From there on each word may matter.
            ("what did we decide about who can deploy", "who can deploy"),
            ("what did they say about me at the interview", "me at the interview"),
            ("what do you know about US taxes", "US taxes"),
            ("do you know why we have no dog", "why we have no dog"),
            ("do you remember on-call duty", "on-call duty"),
        ] {
            assert_eq!(left(question), about);
        }
        for whole in [
            // They say what they want to know from the first word on.
            "What did Ana say about the car?",
            "what did Will say about the car",
            "When do I have to pay the rent?",
            "the talk about yoga",
            "recall notice for the car",
            "remember me checkbox on the login page",
            "tell the team about the release",
            "know-how about welding",
            // Or have nothing else.
            "What did I say?",
            "What did I say yesterday?",
            "What did we talk about on Monday?",
            "did we agree on it",
            "what was that about?",
            "what about",
            "",
        ] {
            assert_eq!(left(whole), whole);
        }
    }
}
