//! Wax for JavaScript in a browser. `v2/web` holds the other side, and says how to build this.
//!
//! There is one store at a time, and one thread. A text goes in by asking for [`wax_room`] and writing it
//! there, and a reply is read from where it says until the next call.
//!
//! What needs a Wax server takes several calls: the reply to the first says what is to be `sent`, the page sends it
//! and hands over what came back with [`wax_hear`], and so on until there is a real reply. Meanwhile it may call for
//! something else, but for nothing else that needs a server.
#![cfg(target_family = "wasm")]

use serde_json::{Map, Value, json};
use std::{cell::RefCell, path::Path, sync::Arc};
use wax::{
    Error, Reader, Wax, json,
    net::{Letter, Reply, Task, begin},
};

#[derive(Default)]
struct All {
    /// What JavaScript writes: a request, or the name of a folder.
    room: Vec<u8>,
    reply: String,
    model: Option<&'static mut [Aligned]>,
    reader: Option<Arc<Reader>>,
    store: Option<Arc<Wax>>,
    /// What waits for a server, and what that is to get.
    task: Option<(Task, Option<Vec<u8>>)>,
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
        all.store = Some(Arc::new(Wax::open(Path::new(folder), reader)?));
        Ok(OK.into())
    })
}

/// Does what the request in the room says.
#[unsafe(no_mangle)]
extern "C" fn wax_call() -> *const u8 {
    answer(|all| {
        let request = String::from_utf8(std::mem::take(&mut all.room))
            .map_err(|_| Error::Invalid("this is not text"))?;
        let store = all.store()?;
        all.go_on(begin(async move { store.reply(&request).await.to_string() }))
    })
}

/// Shares what is new with other devices, if it is time for that, or in a `hurry`. This is to be called every few
/// seconds.
#[unsafe(no_mangle)]
extern "C" fn wax_share(hurry: u32) -> *const u8 {
    answer(|all| {
        let store = all.store()?;
        all.go_on(begin(async move {
            store
                .share_if_due(hurry != 0)
                .await
                .map_or_else(|e| json::failure(&e).to_string(), |()| OK.into())
        }))
    })
}

/// Where the body of what is to be sent begins.
#[unsafe(no_mangle)]
extern "C" fn wax_body() -> *const u8 {
    ALL.with_borrow(|all| match &all.task {
        Some((_, Some(body))) => body.as_ptr(),
        _ => std::ptr::null(),
    })
}

/// Goes on with what a server replied. The room has the `ETag` and the `Wax-Room` that came with it, each with the end
/// of a line after it, `about` bytes in all, and then the body. If there was no reply, `status` is 0, and the room
/// says why.
#[unsafe(no_mangle)]
extern "C" fn wax_hear(status: u16, about: usize) -> *const u8 {
    answer(|all| {
        let (task, _) = all.task.take().ok_or(Error::Invalid("nothing waits for a server"))?;
        let body = all.room.split_off(about.min(all.room.len()));
        let about = String::from_utf8(std::mem::take(&mut all.room)).unwrap_or_default();
        let mut about = about.lines().map(|l| Some(l.to_owned()).filter(|l| !l.is_empty()));
        let (version, room) = (about.next().flatten(), about.next().flatten());
        let reply = match status {
            0 => Err(String::from_utf8_lossy(&body).into_owned()),
            _ => Ok(Reply { status, version, room, body }),
        };
        all.go_on(task.hear(reply))
    })
}

/// Drops what waits for a server, too.
#[unsafe(no_mangle)]
extern "C" fn wax_close() {
    ALL.with_borrow_mut(|all| (all.task, all.store) = (None, None));
}

/// How long the last reply is, in bytes.
#[unsafe(no_mangle)]
extern "C" fn wax_reply_length() -> usize {
    ALL.with_borrow(|all| all.reply.len())
}

impl All {
    fn store(&self) -> Result<Arc<Wax>, Error> {
        self.store.clone().ok_or(Error::Invalid("the store is not open"))
    }

    /// The reply, or what is to be sent first.
    fn go_on(&mut self, done: Result<String, (Task, Letter)>) -> Result<String, Error> {
        let (task, letter) = match done {
            Ok(reply) => return Ok(reply),
            Err(_) if self.task.is_some() => {
                return Err(Error::Invalid("something else waits for a server already"));
            }
            Err(more) => more,
        };
        let headers: Map<_, Value> =
            letter.headers.into_iter().map(|(name, value)| (name.into(), value.into())).collect();
        let length = letter.body.as_ref().map(Vec::len);
        self.task = Some((task, letter.body));
        let send = json!({"method": letter.method, "url": letter.url, "headers": headers, "body": length});
        Ok(json!({ "send": send }).to_string())
    }
}

const OK: &str = r#"{"ok":{}}"#;

fn answer(f: impl FnOnce(&mut All) -> Result<String, Error>) -> *const u8 {
    ALL.with_borrow_mut(|all| {
        all.reply = f(all).unwrap_or_else(|e| json::failure(&e).to_string());
        all.reply.as_ptr()
    })
}
