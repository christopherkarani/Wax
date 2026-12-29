//! Asking the store something.

use crate::Wax;
use crate::reader::Reader;
use std::{
    collections::HashSet,
    ops::Range,
    time::{Duration, Instant},
};
use wax_core::index::{Asked, Filter, Limits, Part, Question, Results, in_company, together};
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
    /// The most memories to give back.
    pub limit: usize,
    /// How long to wait for the model to read what was only just saved. If it has far more to read
    /// than it can in that time, the search does not wait, but still finds the newest.
    pub patience: Duration,
    /// Say why each memory was found.
    pub explain: bool,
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
            limit: 10,
            patience: Duration::from_secs(2),
            explain: false,
        }
    }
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

/// What fits all of these wordings of one question.
pub(crate) fn found_by(
    parts: &[Part],
    wordings: &[Asked],
    f: &Filter,
    limits: Limits,
    mut talk: impl FnMut(u32) -> Result<Option<u64>>,
) -> Result<Results> {
    let one = |q| in_company(parts, q, f, limits, &mut talk);
    let mut all = wordings.iter().map(one).collect::<Result<Vec<_>>>()?;
    Ok(if all.len() == 1 { all.remove(0) } else { together(all) })
}

/// One memory that fits.
#[derive(Clone, Debug)]
pub struct Hit {
    pub entry: Entry,
    /// 1 would be every word of the question found with exactly its meaning. Those that are only
    /// found around it, in what was said just before or after, count in part.
    pub score: f32,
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
    /// False if something that was saved just before could not be looked at in time.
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
        let complete = s.catch_up(1 << 16, ask.patience)?;
        took.waiting = laps.lap();
        let (pieces, question) = s.reader.question(&ask.question);
        let others = ask.others(&s.reader);
        took.reading = laps.lap();

        let view = s.store()?.view()?;
        let parts = view.parts();
        let shelves = s.store()?.shelves(&ask.shelves)?;
        let filter = Filter { shelves: shelves.as_deref(), since: ask.since, until: ask.until };
        let asked = Asked::new(&parts, &question);
        let wordings: Vec<Asked> =
            asked.iter().cloned().chain(others.iter().filter_map(|q| Asked::new(&parts, q))).collect();
        let mut found = Vec::new();
        if !wordings.is_empty() {
            let mut most = Limits::default().by_words.max(ask.limit.saturating_mul(2));
            loop {
                let limits = Limits { by_words: most, by_meaning: most, threads: s.threads };
                let results = found_by(&parts, &wordings, &filter, limits, |shelf| s.store()?.talk(shelf))?;
                found = results.found;
                let mut told = HashSet::new();
                found.retain(|f| told.insert(f.entry));
                // Many passages of one long text may have taken the places of other entries.
                if found.len() >= ask.limit || !results.more {
                    break;
                }
                most *= 4;
            }
        }
        took.searching = laps.lap();

        // A little more than asked for, in case some are forgotten at this very moment.
        found.truncate(ask.limit.saturating_add(8));
        let entries = s.store()?.entries(&found.iter().map(|f| f.entry).collect::<Vec<_>>())?;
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
            let alone = segment.find(f.entry).len() == 1;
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
            hits.push(Hit { entry, score: f.score, passage, why });
        }
        took.fetching = laps.lap();
        Ok(Answer { hits, complete, passages: view.passages(), took })
    }
}
