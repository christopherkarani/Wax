//! Short names for memories, such as `m12`: their place in the store. A brief shows them, people can
//! type them, and an agent can hold on to them.

use crate::line;
use std::fmt;
use wax::{Entry, Id, Wax};

pub struct Name(pub u64);
impl fmt::Display for Name {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.pad(&format!("m{}", self.0))
    }
}

/// The name of a memory that was only just saved.
pub fn of(wax: &Wax, id: Id) -> wax::Result<Name> {
    wax.get(id)?.map(|e| Name(e.seq)).ok_or(wax::Error::NotFound(id))
}

/// The memory with a name, such as `m12`, or with an id.
pub fn find(wax: &Wax, name: &str) -> Result<Entry, String> {
    let bare = name.trim().trim_start_matches('[').trim_end_matches(']');
    let found = if let Ok(id) = bare.parse::<Id>() {
        wax.get(id).map(|e| e.filter(|e| e.text.is_some()))
    } else if let Ok(seq) = bare.strip_prefix(['m', 'M']).unwrap_or(bare).parse() {
        wax.numbered(seq)
    } else {
        return Err(format!("“{}” is not the name of a memory; a name looks like m12", line(name, 40)));
    };
    let none = || format!("there is no memory {bare}, or it was forgotten");
    found.map_err(|e| e.to_string())?.ok_or_else(none)
}

/// The same, but not for a memory that something else has replaced.
pub fn current(wax: &Wax, name: &str) -> Result<Entry, String> {
    let e = find(wax, name)?;
    if e.current {
        return Ok(e);
    }
    let all = wax.history(e.id).map_err(|e| e.to_string())?;
    let Some(new) = all.iter().rfind(|e| e.current) else {
        return Err(format!("{} was replaced, and then forgotten", Name(e.seq)));
    };
    let text = line(new.text.as_deref().unwrap_or(""), 200);
    Err(format!("{} was replaced by {}, which says: {text}", Name(e.seq), Name(new.seq)))
}
