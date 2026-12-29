//! Text in, codes out: the only place where the model meets the index.

use crate::subject::only_asking;
use std::{
    ops::Range,
    panic::{AssertUnwindSafe, catch_unwind},
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use wax_core::{
    code::{Code, enough, signs},
    index::Question,
    passage::{Cut, cut},
};
use wax_model::{DIM, Meaning, Model, ModelError, Piece, READING, Role};
use wax_store::{Codes, Error, Read, Ready, Todo};

/// How many passages of one text are read before the result is saved, unless it is very long.
const PART: usize = 128;

/// What came of reading one text.
pub struct ReadText {
    pub read: Read,
    /// How many passages the model could not read, because of a mistake in it.
    pub failed: usize,
}

/// The model and how it is used. Loading it takes a moment, so share one between stores.
pub struct Reader {
    model: Model,
    cut: Cut,
}

impl Reader {
    /// Loads a model file.
    pub fn open(path: &Path) -> wax_store::Result<Arc<Self>> {
        let model = Model::open(path).map_err(|e| match e {
            ModelError::Io(e) => Error::Io(std::io::Error::new(e.kind(), format!("{}: {e}", path.display()))),
            e => Error::Model(e.to_string()),
        })?;
        Ok(Arc::new(Self::new(model, Cut::default())))
    }

    /// Uses a model file that is in memory in place, if it starts on a 64-byte boundary.
    pub fn from_static(file: &'static [u8]) -> wax_store::Result<Arc<Self>> {
        let model = wax_model::ModelFile::from_static(file).and_then(|f| Model::load(&f));
        Ok(Arc::new(Self::new(model.map_err(|e| Error::Model(e.to_string()))?, Cut::default())))
    }

    /// The model that is part of this program, loaded once.
    #[cfg(feature = "bundled-model")]
    pub fn bundled() -> Arc<Self> {
        #[repr(C, align(64))]
        struct Aligned<T: ?Sized>(T);
        static FILE: &Aligned<[u8]> =
            &Aligned(*include_bytes!(concat!(env!("OUT_DIR"), "/e5-small-v2.waxm")));
        static READER: std::sync::OnceLock<Arc<Reader>> = std::sync::OnceLock::new();
        let load = || Self::from_static(&FILE.0).expect("the model in this program is whole");
        READER.get_or_init(load).clone()
    }

    pub fn new(model: Model, cut: Cut) -> Self {
        assert!(cut.most <= wax_model::MAX_PIECES);
        Self { model, cut }
    }

    pub fn codes(&self) -> Codes {
        Codes { version: READING, model: self.model.id(), vocabulary: self.model.tokenizer.len() }
    }

    /// The word pieces of a text.
    pub fn pieces(&self, text: &str) -> Vec<Piece> {
        self.model.tokenizer.pieces(text)
    }

    /// Cuts a text into passages without reading them yet, so the work can be shared out.
    pub fn passages(&self, text: &str) -> Vec<Vec<Piece>> {
        let pieces = self.pieces(text);
        let at: Vec<Range<usize>> = pieces.iter().map(|p| p.start as usize..p.end as usize).collect();
        cut(text, &at, self.cut).into_iter().map(|r| pieces[r].to_vec()).collect()
    }

    /// Reads one of the [passages](Self::passages) of a text.
    pub fn passage(&self, pieces: &[Piece], m: &mut Meaning) -> Ready {
        assert!(!pieces.is_empty() && pieces.len() <= wax_model::MAX_PIECES);
        self.model.read(Role::Passage, pieces, m);
        let codes: Vec<Code> = m.words.chunks_exact(DIM).map(signs).collect();
        // Nobody looks for a comma.
        let enough = enough(&codes, |i| self.model.tokenizer.is_word(pieces[i].id));
        Ready {
            start: pieces[0].start,
            end: pieces[pieces.len() - 1].end,
            vector: signs(&m.whole),
            pieces: pieces.iter().map(|p| p.id).collect(),
            coded: enough.iter().map(|&i| i as u16).collect(),
            codes: enough.into_iter().map(|i| codes[i]).collect(),
        }
    }

    /// Reads several texts, or the next part of long ones, on up to `threads` threads. Once `stop`
    /// says so, it gives back what it has read until then.
    pub fn read(&self, texts: &[Todo], threads: usize, stop: impl Fn() -> bool + Sync) -> Vec<ReadText> {
        // The model has never failed on a text. If it does one day, that must not keep the others
        // from being found.
        let safe = |f: &mut dyn FnMut()| catch_unwind(AssertUnwindSafe(f)).is_ok();
        let mut cuts: Vec<(Vec<Vec<Piece>>, usize)> = Vec::with_capacity(texts.len());
        for t in texts {
            let mut cut = Vec::new();
            safe(&mut || cut = self.passages(&t.text));
            // A part of a long text, large enough that cutting it anew each time does not matter.
            let part = PART.max(cut.len() / 32);
            let all = cut.len();
            let cut: Vec<_> = cut.into_iter().skip(t.from).take(part).collect();
            cuts.push((cut, all));
        }
        let all: Vec<&Vec<Piece>> = cuts.iter().flat_map(|c| &c.0).collect();
        let next = AtomicUsize::new(0);
        let work = || {
            let (mut m, mut done) = (Meaning::default(), Vec::new());
            while !stop()
                && let i = next.fetch_add(1, Ordering::Relaxed)
                && let Some(p) = all.get(i)
            {
                let mut ready = None;
                safe(&mut || ready = Some(self.passage(p, &mut m)));
                done.push((i, ready));
            }
            done
        };
        let mut done: Vec<(usize, Option<Ready>)> = std::thread::scope(|s| {
            let others: Vec<_> = (1..threads.min(all.len())).map(|_| s.spawn(work)).collect();
            let mut done = work();
            others.into_iter().for_each(|t| done.extend(t.join().expect("reading does not panic")));
            done
        });
        done.sort_unstable_by_key(|d| d.0);

        let mut done = done.into_iter().peekable();
        let (mut result, mut first) = (Vec::with_capacity(texts.len()), 0);
        for (t, (cut, all)) in texts.iter().zip(&cuts) {
            let (mut to, mut passages, mut failed) = (t.from, Vec::new(), 0);
            // After a stop some may be missing. Only those before the first gap count.
            while let Some((_, ready)) =
                done.next_if(|d| d.0 == first + to - t.from && d.0 < first + cut.len())
            {
                to += 1;
                failed += ready.is_none() as usize;
                passages.extend(ready);
            }
            while done.next_if(|d| d.0 < first + cut.len()).is_some() {}
            first += cut.len();
            let read = Read { seq: t.seq, from: t.from, to, passages, rest: to < *all };
            result.push(ReadText { read, failed });
        }
        result
    }

    /// Reads a question. One longer than the model can take at once is cut short.
    pub fn question(&self, text: &str) -> (Vec<Piece>, Question) {
        let mut pieces = self.pieces(text);
        pieces.truncate(wax_model::MAX_PIECES);
        let mut m = Meaning::default();
        self.model.read(Role::Question, &pieces, &mut m);
        // The model needs to see where a sentence ends, but nobody looks for that. For a question mark
        // this matters, because people hardly ever write one and so it would count for a lot.
        // Nor for the words that only ask.
        let only = only_asking(text);
        let asks = |p: &Piece| {
            only.iter().any(|o| o.contains(&(p.start as usize)))
                || matches!(&text[p.start as usize..p.end as usize], "?" | "!" | "." | ",")
        };
        let mut words = m.words;
        if !pieces.iter().all(asks) {
            let kept = words.chunks_exact(DIM).zip(&pieces).filter(|(_, p)| !asks(p));
            words = kept.flat_map(|(w, _)| w.iter().copied()).collect();
            pieces.retain(|p| !asks(p));
        }
        let ids = pieces.iter().map(|p| p.id).collect();
        (pieces, Question { pieces: ids, words, whole: m.whole })
    }
}
