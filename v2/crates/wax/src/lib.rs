//! Memory for AI agents: one store, on your device, that finds what was said.
//!
//! ```no_run
//! # fn main() -> wax::Result<()> {
//! use wax::{Ask, New, Reader, Wax};
//!
//! let wax = Wax::open("memory.wax".as_ref(), Reader::bundled())?;
//! wax.remember(New { text: "The deploy key is in the blue vault.".into(), ..New::default() })?;
//! for hit in wax.recall(&Ask::new("where is the deploy key?"))?.hits {
//!     println!("{:.2} {}", hit.score, hit.text());
//! }
//! # Ok(())
//! # }
//! ```

mod brief;
mod engine;
mod import;
pub mod json;
mod lately;
#[doc(hidden)]
pub mod reader;
mod recall;
mod secrets;

pub use brief::{Brief, Room, Source, unseen};
pub use engine::Wax;
pub use import::{Imported, project};
pub use reader::Reader;
pub use recall::{Answer, Ask, Hit, Took, Why};
/// The files in which Claude Code keeps its conversations.
pub mod claude_code {
    pub use crate::import::{asked, transcripts};
}
pub use wax_store::{Entry, Error, Forgotten, Id, Moment, New, Page, Result, Saved, Shelves, Stats, Who};
