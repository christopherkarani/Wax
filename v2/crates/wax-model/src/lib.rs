//! Runs Wax's small text model on the CPU.
//!
//! The model is e5-small-v2 with 8-bit weights. Its output is the same, bit for bit, on every
//! processor, because every instruction set does the same steps in the same order. That is what lets
//! two devices build the same index from one log.

mod encoder;
pub mod file;
mod kernels;
mod model;
#[doc(hidden)]
pub mod pack;
pub mod tokenizer;

pub use encoder::{DIM, Encoder, Isa, LAYERS, MAX_LEN, Scratch};
pub use file::{ModelError, ModelFile};
pub use model::{MAX_PIECES, Meaning, Model, READING, Role};
pub use tokenizer::{Piece, Tokenizer};
