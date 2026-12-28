//! Text in, codes out: the only place where the model meets the index.

use std::{
    ops::Range,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use wax_core::{
    code::signs,
    index::Question,
    passage::{Cut, cut},
};
use wax_model::{DIM, Meaning, Model, ModelError, Piece, READING, Role};
use wax_store::{Codes, Error, Ready};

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

    /// The model that is part of this program, loaded once.
    #[cfg(feature = "bundled-model")]
    pub fn bundled() -> Arc<Self> {
        #[repr(C, align(64))]
        struct Aligned<T: ?Sized>(T);
        static FILE: &Aligned<[u8]> =
            &Aligned(*include_bytes!(concat!(env!("OUT_DIR"), "/e5-small-v2.waxm")));
        static READER: std::sync::OnceLock<Arc<Reader>> = std::sync::OnceLock::new();
        let load = || {
            let model = wax_model::ModelFile::from_static(&FILE.0).and_then(|f| Model::load(&f));
            Arc::new(Self::new(model.expect("the model in this program is whole"), Cut::default()))
        };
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
        Ready {
            start: pieces[0].start,
            end: pieces[pieces.len() - 1].end,
            vector: signs(&m.whole),
            pieces: pieces.iter().map(|p| p.id).collect(),
            codes: m.words.chunks_exact(DIM).map(signs).collect(),
        }
    }

    /// Reads several texts, on up to `threads` threads.
    pub fn read(&self, texts: &[&str], threads: usize) -> Vec<Vec<Ready>> {
        let cut: Vec<Vec<Vec<Piece>>> = texts.iter().map(|t| self.passages(t)).collect();
        let all: Vec<&Vec<Piece>> = cut.iter().flatten().collect();
        let next = AtomicUsize::new(0);
        let work = || {
            let (mut m, mut done) = (Meaning::default(), Vec::new());
            while let i = next.fetch_add(1, Ordering::Relaxed)
                && let Some(p) = all.get(i)
            {
                done.push((i, self.passage(p, &mut m)));
            }
            done
        };
        let mut done: Vec<(usize, Ready)> = std::thread::scope(|s| {
            let others: Vec<_> = (1..threads.min(all.len())).map(|_| s.spawn(work)).collect();
            let mut done = work();
            others.into_iter().for_each(|t| done.extend(t.join().expect("reading does not panic")));
            done
        });
        done.sort_unstable_by_key(|d| d.0);
        let mut done = done.into_iter().map(|d| d.1);
        cut.iter().map(|c| done.by_ref().take(c.len()).collect()).collect()
    }

    /// Reads a question. One longer than the model can take at once is cut short.
    pub fn question(&self, text: &str) -> (Vec<Piece>, Question) {
        let mut pieces = self.pieces(text);
        pieces.truncate(wax_model::MAX_PIECES);
        let mut m = Meaning::default();
        self.model.read(Role::Question, &pieces, &mut m);
        let ids = pieces.iter().map(|p| p.id).collect();
        (pieces, Question { pieces: ids, words: m.words, whole: m.whole })
    }
}
