use crate::{
    DIM, Encoder, MAX_LEN, ModelError, ModelFile, Piece, Scratch, Tokenizer,
    tokenizer::{END, START},
};
use std::path::Path;

/// What the text is, because the model reads a question and a saved text differently.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Question,
    Passage,
}

/// Has to change whenever this code would make other codes from the same model file: when text is
/// split, centred or turned differently. Also when others of them are kept.
pub const READING: u32 = 2;

/// The most word pieces that fit beside the marks the model needs around them.
pub const MAX_PIECES: usize = MAX_LEN - LEAD - 1;
/// The start mark, then "query:" or "passage:", which are two pieces.
const LEAD: usize = 3;

/// The numbers for one text. Each group of [`DIM`] has length 1.
#[derive(Default)]
pub struct Meaning {
    /// One group for each word piece, in order.
    pub words: Vec<f32>,
    /// One group for the text as a whole.
    pub whole: Vec<f32>,
    raw: Vec<f32>,
    scratch: Scratch,
}

/// Everything Wax takes from its model file.
pub struct Model {
    pub tokenizer: Tokenizer,
    encoder: Encoder,
    lead: [Vec<u16>; 2],
    /// The average numbers of words and of whole texts, measured once on ordinary conversations.
    /// All texts lean the same way; taking the lean off leaves what sets each one apart.
    lean_words: Vec<f32>,
    lean_whole: Vec<f32>,
    turn: Turn,
    id: u64,
}

impl Model {
    pub fn open(path: &Path) -> Result<Self, ModelError> {
        Self::load(&ModelFile::open(path)?)
    }

    pub fn load(f: &ModelFile) -> Result<Self, ModelError> {
        let vocab = f.any::<u8>("vocab")?;
        let vocab = std::str::from_utf8(&vocab)
            .map_err(|_| ModelError::Invalid("the word list is not text".into()))?;
        let tokenizer = Tokenizer::new(vocab);
        let lead = |s: &str| {
            let mut ids = vec![START];
            ids.extend(tokenizer.pieces(s).iter().map(|p| p.id));
            if ids.len() == LEAD {
                Ok(ids)
            } else {
                Err(ModelError::Invalid("the word list is not this model's".into()))
            }
        };
        let encoder = Encoder::load(f)?;
        if encoder.vocabulary() != tokenizer.len() {
            return Err(ModelError::Invalid("the word list is not this model's".into()));
        }
        Ok(Self {
            lead: [lead("query: ")?, lead("passage: ")?],
            encoder,
            lean_words: f.array::<f32>("lean.words", DIM)?.to_vec(),
            lean_whole: f.array::<f32>("lean.whole", DIM)?.to_vec(),
            turn: Turn::new(),
            // Mixed, so that a new way of reading counts as a new model.
            id: (f.id() ^ READING as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15),
            tokenizer,
        })
    }

    /// Identifies the file and the way it is read. Numbers from models with different ids cannot be
    /// compared.
    pub fn id(&self) -> u64 {
        self.id
    }

    /// Reads at most [`MAX_PIECES`] pieces and ignores the rest.
    pub fn read(&self, role: Role, pieces: &[Piece], out: &mut Meaning) {
        self.read_plain(role, pieces, out);
        out.words.chunks_exact_mut(DIM).for_each(|w| self.finish(w, &self.lean_words));
        self.finish(&mut out.whole, &self.lean_whole);
    }

    fn finish(&self, v: &mut [f32], lean: &[f32]) {
        v.iter_mut().zip(lean).for_each(|(x, m)| *x -= m);
        self.turn.apply(v);
        unit(v);
    }

    /// The same before the lean is taken off, which is what the lean is measured from.
    pub fn read_plain(&self, role: Role, pieces: &[Piece], out: &mut Meaning) {
        let pieces = &pieces[..pieces.len().min(MAX_PIECES)];
        let mut ids = self.lead[role as usize].clone();
        ids.extend(pieces.iter().map(|p| p.id));
        ids.push(END);
        self.encoder.run(&ids, &mut out.scratch, &mut out.raw);
        out.words.clear();
        out.words.extend_from_slice(&out.raw[LEAD * DIM..(LEAD + pieces.len()) * DIM]);
        average(&out.raw, &mut out.whole);
    }
}

fn average(rows: &[f32], out: &mut Vec<f32>) {
    out.clear();
    out.resize(DIM, 0.0);
    for r in rows.chunks_exact(DIM) {
        out.iter_mut().zip(r).for_each(|(a, b)| *a += b);
    }
    unit(out);
}

/// Scales to length 1.
fn unit(v: &mut [f32]) {
    let n = v.iter().map(|x| x * x).sum::<f32>().sqrt();
    if n > 0.0 {
        v.iter_mut().for_each(|x| *x /= n);
    }
}

/// Turns all directions together, so that no single number carries more than its share. Keeping
/// one bit of each number then loses the least. Distances and angles stay as they were.
struct Turn {
    flips: [[f32; DIM]; 4],
}

impl Turn {
    fn new() -> Self {
        // Splitmix64 from a fixed start. Changing this changes every code ever saved.
        let mut state = 0x5741_5832u64;
        let mut next = || {
            state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = state;
            z = (z ^ z >> 30).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ z >> 27).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^ z >> 31
        };
        Self {
            flips: std::array::from_fn(|_| {
                std::array::from_fn(|_| if next() >> 63 == 0 { 1.0 } else { -1.0 })
            }),
        }
    }

    fn apply(&self, v: &mut [f32]) {
        const WIDE: usize = 256;
        for (round, flips) in self.flips.iter().enumerate() {
            v.iter_mut().zip(flips).for_each(|(x, f)| *x *= f);
            // The first 256 numbers, then the last 256, so that all of them get mixed.
            let from = if round % 2 == 0 { 0 } else { DIM - WIDE };
            let part = &mut v[from..from + WIDE];
            let mut half = 1;
            while half < WIDE {
                for pair in part.chunks_exact_mut(2 * half) {
                    let (a, b) = pair.split_at_mut(half);
                    for (a, b) in a.iter_mut().zip(b) {
                        (*a, *b) = (*a + *b, *a - *b);
                    }
                }
                half *= 2;
            }
            part.iter_mut().for_each(|x| *x /= 16.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn turning_keeps_angles_and_spreads_every_direction() {
        let t = Turn::new();
        let one = |i: usize| {
            let mut v = vec![0f32; DIM];
            v[i] = 1.0;
            t.apply(&mut v);
            v
        };
        let all: Vec<Vec<f32>> = (0..DIM).map(one).collect();
        for i in 0..DIM {
            // An even spread would be 0.05 each.
            assert!(all[i].iter().all(|x| x.abs() < 0.3), "{i}");
            for j in 0..DIM {
                let d: f32 = all[i].iter().zip(&all[j]).map(|(a, b)| a * b).sum();
                assert!((d - (i == j) as u32 as f32).abs() < 1e-5, "{i} {j} {d}");
            }
        }
    }
}
