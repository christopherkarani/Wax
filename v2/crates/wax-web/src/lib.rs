//! Wax for JavaScript in a browser. `v2/web` holds the other side, and says how to build this.
//!
//! There is one store at a time, and one thread. A text goes in by asking for [`wax_room`] and writing it
//! there, and a reply is read from where it says until the next call.
#![cfg(target_family = "wasm")]

use std::{cell::RefCell, path::Path, sync::Arc};
use wax::{Error, Reader, Wax, json};

#[derive(Default)]
struct All {
    /// What JavaScript writes: a request, or the name of a folder.
    room: Vec<u8>,
    reply: String,
    model: Option<&'static mut [Aligned]>,
    reader: Option<Arc<Reader>>,
    store: Option<Wax>,
}

#[repr(C, align(64))]
#[derive(Clone, Copy)]
struct Aligned([u8; 64]);

thread_local! {
    static ALL: RefCell<All> = RefCell::default();
}

/// Room for this many bytes. It stays where it is until the next call of any function here.
#[unsafe(no_mangle)]
extern "C" fn wax_room(length: usize) -> *mut u8 {
    ALL.with_borrow_mut(|all| {
        all.room.clear();
        all.room.resize(length, 0);
        all.room.as_mut_ptr()
    })
}

/// Room for the model file. It stays where it is, and the model is used right there.
#[unsafe(no_mangle)]
extern "C" fn wax_model_room(length: usize) -> *mut u8 {
    ALL.with_borrow_mut(|all| {
        let room = vec![Aligned([0; 64]); length.div_ceil(64)].leak();
        all.model.insert(room).as_mut_ptr().cast()
    })
}

/// Loads the model once its file is in the room for it.
#[unsafe(no_mangle)]
extern "C" fn wax_load_model() -> *const u8 {
    answer(|all| {
        let model = all.model.take().ok_or(Error::Invalid("there is no model file"))?;
        // SAFETY: `Aligned` is plain bytes with no padding.
        let bytes = unsafe { std::slice::from_raw_parts(model.as_ptr().cast(), size_of_val(model)) };
        all.reader = Some(Reader::from_static(bytes)?);
        Ok(OK.into())
    })
}

/// Opens the store in the folder whose name is in the room.
#[unsafe(no_mangle)]
extern "C" fn wax_open() -> *const u8 {
    answer(|all| {
        let folder = std::str::from_utf8(&all.room).map_err(|_| Error::Invalid("this is not text"))?;
        let reader = all.reader.clone().ok_or(Error::Invalid("the model is not loaded"))?;
        all.store = Some(Wax::open(Path::new(folder), reader)?);
        Ok(OK.into())
    })
}

/// Does what the request in the room says.
#[unsafe(no_mangle)]
extern "C" fn wax_call() -> *const u8 {
    answer(|all| {
        let request = std::str::from_utf8(&all.room).map_err(|_| Error::Invalid("this is not text"))?;
        let store = all.store.as_ref().ok_or(Error::Invalid("the store is not open"))?;
        Ok(store.call(request))
    })
}

#[unsafe(no_mangle)]
extern "C" fn wax_close() {
    ALL.with_borrow_mut(|all| all.store = None);
}

/// How long the last reply is, in bytes.
#[unsafe(no_mangle)]
extern "C" fn wax_reply_length() -> usize {
    ALL.with_borrow(|all| all.reply.len())
}

const OK: &str = r#"{"ok":{}}"#;

fn answer(f: impl FnOnce(&mut All) -> Result<String, Error>) -> *const u8 {
    ALL.with_borrow_mut(|all| {
        all.reply = f(all).unwrap_or_else(|e| json::failure(&e).to_string());
        all.reply.as_ptr()
    })
}
