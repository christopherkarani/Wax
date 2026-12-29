//! Asking the store something.

use crate::{Wax, only_names_a_time, reader::Reader};
use std::{
    collections::HashSet,
    ops::Range,
    time::{Duration, Instant},
};
use wax_core::index::{Asked, Limits, Question};
use wax_store::{Entry, Result, Shelves};

/// A question, and where to look for what it is about.
#[derive(Clone, Debug)]
pub struct Ask {
    pub question: String,
    /// The same question in other words, if whoever asks can think of some. People seldom remember the
    /// words that were used, and what fits all wordings best comes first.
    pub also: Vec<String>,
    pub shelves: Shelves,
    /// The earliest time, and the first time that is too late, in milliseconds since 1970.
    pub since: Option<i64>,
    pub until: Option<i64>,
    /// The spaces whose rules a brief tells, such as the project that an agent works on: of those
    /// where the question looks, that is. What is asked for in others is told like anything else.
    /// `None` means all of them.
    pub rules: Option<Vec<String>>,
    /// Look only in this store, and not in those of the user's teams. If a question looks only in some spaces, what
    /// a team has for a project that the user does not have counts as if it were for every project.
    pub only_own: bool,
    /// The most memories to give back.
    pub limit: usize,
    /// How long to wait for the model to read what was only just saved. If it has far more to read
    /// than it can in that time, the search does not wait, but still finds the newest.
    pub patience: Duration,
    /// Say why each memory was found.
    pub explain: bool,
    /// Whether the question is about all that was said of something, such as how a project went or in what order things
    /// were done, and not for something that stands in one place. A brief then has [notes](Wax::next_note) and the
    /// beginnings of many messages instead of a few in full. `None` lets the words of the question decide, if they are
    /// English.
    pub wide: Option<bool>,
    /// When it is asked, in milliseconds since 1970, for words such as "yesterday". `None` means now.
    pub now: Option<i64>,
}
impl Ask {
    pub fn new(question: impl Into<String>) -> Self {
        Self {
            question: question.into(),
            also: Vec::new(),
            shelves: Shelves::default(),
            since: None,
            until: None,
            rules: None,
            only_own: false,
            limit: 10,
            patience: Duration::from_secs(2),
            explain: false,
            wide: None,
            now: None,
        }
    }

    pub(crate) fn is_wide(&self) -> bool {
        self.wide.unwrap_or_else(|| sounds_wide(&self.question) || only_names_a_time(&self.question))
    }
}

/// Whether a question asks for all that was said of something, by its words. Only such words as hardly occur in a
/// question about a single thing.
fn sounds_wide(question: &str) -> bool {
    const SAY: [&str; 18] = [
        "summary",
        "overview",
        "recap",
        "timeline of",
        "in what order",
        "in which order",
        "order in which",
        "what is the order of",
        "what was the order of",
        "order of events",
        "sequence of events",
        "from start to finish",
        "from beginning to end",
        "the whole story",
        "up to date on",
        "catch me up",
        "where do things stand",
        "what have we done",
    ];
    // Of these there are several forms.
    const BEGIN: [&str; 2] = ["summari", "chronolog"];
    let words = question.to_lowercase();
    let has = |s: &str, whole: bool| {
        words.match_indices(s).any(|(at, _)| {
            !words[..at].ends_with(char::is_alphanumeric)
                && !(whole && words[at + s.len()..].starts_with(char::is_alphanumeric))
        })
    };
    SAY.iter().any(|s| has(s, true)) || BEGIN.iter().any(|s| has(s, false))
}

/// More wordings than this only take time.
const WORDINGS: usize = 8;

impl Ask {
    /// The other wordings, as the model read them.
    pub(crate) fn others(&self, reader: &Reader) -> Vec<Question> {
        let others = self.also.iter().filter(|a| !a.trim().is_empty() && **a != self.question);
        others.take(WORDINGS - 1).map(|a| reader.question(a).1).collect()
    }
}

/// One memory that fits.
#[derive(Clone, Debug)]
pub struct Hit {
    pub entry: Entry,
    /// 1 would be every word of the question found with exactly its meaning. Those that are only
    /// found around it, in what was said just before or after, count in part.
    pub score: f32,
    /// It was said at a time that the question names, such as "last week", or soon after. That counts like one
    /// more word, so it may come before what has a higher score.
    pub timely: bool,
    /// The part of the text that fits best, in bytes. The whole text, unless it is long.
    pub passage: Range<usize>,
    /// Empty unless the question asked to explain.
    pub why: Vec<Why>,
}
impl Hit {
    /// The part of the text that fits best.
    pub fn text(&self) -> &str {
        self.entry.text.as_deref().and_then(|t| t.get(self.passage.clone())).unwrap_or("")
    }
}

/// How one word piece of the question was matched in the passage itself.
#[derive(Clone, Debug, PartialEq)]
pub struct Why {
    /// Where the piece is in the question, in bytes.
    pub asked: Range<usize>,
    /// Where the piece closest to it is in the text, in bytes.
    pub found: Range<usize>,
    /// How close the two are, up to 1.
    pub similarity: f32,
    /// How much this piece says about what is wanted. All of them add up to 1.
    pub share: f32,
}

#[derive(Clone, Debug, Default)]
pub struct Answer {
    /// The best first.
    pub hits: Vec<Hit>,
    /// False if something that was saved just before could not be looked at in time, or if the store of a team cannot be
    /// used. Then [`trouble`](Wax::trouble) says why.
    pub complete: bool,
    /// How many passages were searched.
    pub passages: usize,
    pub took: Took,
}

/// Where the time went.
#[derive(Clone, Copy, Debug, Default)]
pub struct Took {
    /// Waiting for new memories to be read.
    pub waiting: Duration,
    /// Reading the question.
    pub reading: Duration,
    pub searching: Duration,
    /// Getting the texts.
    pub fetching: Duration,
}

/// Measures one step after another.
pub(crate) struct Laps(Instant);
impl Laps {
    pub fn start() -> Self {
        Self(Instant::now())
    }
    /// The time since the last call.
    pub fn lap(&mut self) -> Duration {
        let now = Instant::now();
        now - std::mem::replace(&mut self.0, now)
    }
}

impl Wax {
    /// Finds the memories that fit a question.
    pub fn recall(&self, ask: &Ask) -> Result<Answer> {
        let s = &self.shared;
        let mut took = Took::default();
        let mut laps = Laps::start();
        // Nobody waits for very long texts.
        let complete = s.catch_up_everywhere(1 << 16, ask)?;
        took.waiting = laps.lap();
        let times = s.times(ask, None)?;
        let (pieces, question) = s.reader.question(&ask.question);
        let others = ask.others(&s.reader);
        took.reading = laps.lap();

        let every = s.everywhere(ask)?;
        let parts = every.parts();
        let asked = Asked::new(&parts, &question);
        let wordings: Vec<Asked> =
            asked.iter().cloned().chain(others.iter().filter_map(|q| Asked::new(&parts, q))).collect();
        let mut found = Vec::new();
        let enough = ask.limit.saturating_add(8);
        if !wordings.is_empty() {
            let mut most = Limits::default().by_words.max(ask.limit.saturating_mul(2));
            loop {
                let limits = Limits { by_words: most, by_meaning: most, threads: s.threads };
                let results = every.search(&parts, &wordings, ask, &times, limits)?;
                found = results.found;
                let mut told = HashSet::new();
                found.retain(|f| told.insert(f.entry));
                // A little more than asked for, in case some are forgotten at this very moment. What the user shared with
                // a team is found twice.
                found = every.without_copies(found, enough, ask)?;
                // Many passages of one long text may have taken the places of other entries.
                if found.len() >= ask.limit || !results.more {
                    break;
                }
                most *= 4;
            }
        }
        took.searching = laps.lap();

        found.truncate(enough);
        let entries = every.entries(&found.iter().map(|f| f.entry).collect::<Vec<_>>())?;
        let mut entries = entries.into_iter().filter(|e| e.current).peekable();
        let mut hits = Vec::new();
        for f in found {
            let Some(entry) = entries.next_if(|e| e.seq == f.entry) else { continue };
            if hits.len() == ask.limit {
                break;
            }
            let segment = parts[f.part as usize].segment;
            let p = segment.passage(f.passage as usize);
            let long = entry.text.as_ref().map_or(0, |t| t.len());
            let alone = segment.find(p.entry).len() == 1;
            let passage = if alone { 0..long } else { p.start as usize..p.end as usize };
            let why = match &asked {
                Some(a) if ask.explain => {
                    let text = entry.text.as_deref().unwrap_or("");
                    // Cutting is quick, and gives back where each piece was.
                    let there = s.reader.passages(text).into_iter().find(|c| c[0].start == p.start);
                    let found = a.explain(segment, f.passage as usize);
                    let one = |(q, m): (&wax_model::Piece, wax_core::index::Match)| {
                        let t = there.as_ref()?.get(m.piece)?;
                        Some(Why {
                            asked: q.start as usize..q.end as usize,
                            found: t.start as usize..t.end as usize,
                            similarity: m.similarity,
                            share: m.share,
                        })
                    };
                    pieces.iter().zip(found).filter_map(one).collect()
                }
                _ => Vec::new(),
            };
            hits.push(Hit { entry, score: f.score, timely: f.timely > 0.0, passage, why });
        }
        took.fetching = laps.lap();
        let complete = complete && every.is_whole();
        Ok(Answer { hits, complete, passages: every.passages(), took })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn knows_a_question_about_all_of_it() {
        for q in [
            "Can you summarize what we did on the boat?",
            "Give me a SUMMARY of the plan.",
            "In what order did I bring up the hull, the mast and the keel?",
            "What is the order of the three trips I took?",
            "Is there a chronology of it?",
        ] {
            assert!(sounds_wide(q), "{q}");
        }
        for q in [
            "What colour is the hull?",
            "Who ordered the paint?",
            "What progress did Mira make?",
            "When does the order of varnish from Lindqvist arrive?",
            "What does the crane cost over the course of the next week?",
            "How do we recapture the screen?",
            "¿Un resumen?",
            "",
        ] {
            assert!(!sounds_wide(q), "{q}");
        }
        assert!(Ask { wide: Some(true), ..Ask::new("What colour is the hull?") }.is_wide());
    }
}
