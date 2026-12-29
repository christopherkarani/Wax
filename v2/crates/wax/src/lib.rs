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
mod codex;
mod doubt;
mod engine;
mod everywhere;
mod import;
pub mod json;
mod lately;
pub mod net;
mod notes;
#[doc(hidden)]
pub mod reader;
mod recall;
mod secrets;
mod server;
#[cfg(test)]
mod server_tests;
mod sharing;
mod subject;
mod teams;
mod wax_1;
mod when;

pub use brief::{Brief, Room, Source, quoted, unseen};
pub use codex::Heard;
pub use engine::Wax;
pub use import::{Imported, NOWHERE, asked};
pub use notes::Wanted;
pub use reader::Reader;
pub use recall::{Answer, Ask, Hit, Took, Why};
pub use secrets::has_secrets;
pub use subject::only_asking;
pub use teams::{Team, Through, teams_in};
pub use wax_1::{Moved, wax_1_stores};
pub use wax_store::{
    Code, Device, Entry, Error, Forgotten, Id, Moment, New, Page, Result, Rule, Saved, Sharing, Shelves,
    Stats, Synced, Who, private_file, private_folder,
};
pub use when::only_names_a_time;
