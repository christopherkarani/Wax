//! Text in, codes out: the only place where the model meets the index.

use std::ops::Range;
use wax_core::{
    code::{Code, signs},
    index::Question,
    passage::{Cut, cut},
};
use wax_model::{DIM, Meaning, Model, Piece, Role};

/// A stretch of a saved text, ready for the index.
#[derive(Clone, Debug, PartialEq)]
pub struct Ready {
    /// Where it is in the text, in bytes.
    pub span: Range<u32>,
    pub vector: Code,
    pub pieces: Vec<u16>,
    pub codes: Vec<Code>,
}

pub struct Reader {
    model: Model,
    cut: Cut,
}

impl Reader {
    pub fn new(model: Model, cut: Cut) -> Self {
        assert!(cut.most <= wax_model::MAX_PIECES);
        Self { model, cut }
    }
    pub fn model(&self) -> &Model {
        &self.model
    }

    /// Cuts a text into passages without reading them yet, so the work can be shared out.
    pub fn passages(&self, text: &str) -> Vec<Vec<Piece>> {
        let pieces = self.model.tokenizer.pieces(text);
        let at: Vec<Range<usize>> = pieces.iter().map(|p| p.start as usize..p.end as usize).collect();
        cut(text, &at, self.cut).into_iter().map(|r| pieces[r].to_vec()).collect()
    }

    /// Reads one of the [passages](Self::passages) of a text.
    pub fn passage(&self, pieces: &[Piece], m: &mut Meaning) -> Ready {
        assert!(!pieces.is_empty() && pieces.len() <= wax_model::MAX_PIECES);
        self.model.read(Role::Passage, pieces, m);
        Ready {
            span: pieces[0].start..pieces[pieces.len() - 1].end,
            vector: signs(&m.whole),
            pieces: pieces.iter().map(|p| p.id).collect(),
            codes: m.words.chunks_exact(DIM).map(signs).collect(),
        }
    }

    /// A question longer than the model can read at once is cut short.
    pub fn question(&self, text: &str, m: &mut Meaning) -> Question {
        let pieces = self.model.tokenizer.pieces(text);
        self.model.read(Role::Question, &pieces, m);
        Question {
            pieces: pieces.iter().take(wax_model::MAX_PIECES).map(|p| p.id).collect(),
            words: m.words.clone(),
            whole: m.whole.clone(),
        }
    }
}
