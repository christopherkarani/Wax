//! Memory for AI agents: one store, on your device, that finds what was said.
//!
//! ```no_run
//! # fn main() -> wax::Result<()> {
//! use wax::{Ask, New, Reader, Wax};
//!
//! let reader = Reader::open("e5-small-v2.waxm".as_ref())?;
//! let wax = Wax::open("memory.wax".as_ref(), reader)?;
//! wax.remember(New { text: "The deploy key is in the blue vault.".into(), ..New::default() })?;
//! for hit in wax.recall(&Ask::new("where is the deploy key?"))?.hits {
//!     println!("{:.2} {}", hit.score, hit.text());
//! }
//! # Ok(())
//! # }
//! ```

mod engine;
#[doc(hidden)]
pub mod reader;
mod recall;

pub use engine::Wax;
pub use reader::Reader;
pub use recall::{Answer, Ask, Hit, Took, Why};
pub use wax_store::{Entry, Error, Forgotten, Id, New, Page, Result, Shelves, Stats, Who};
