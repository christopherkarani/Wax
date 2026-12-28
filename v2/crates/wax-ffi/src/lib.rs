//! Wax for every language that can call C. `include/wax.h` says how to use it.

use std::{
    ffi::{CStr, CString, c_char},
    panic::{AssertUnwindSafe, catch_unwind},
    path::Path,
};
use wax::{Reader, Wax, json};

fn reply(json: String) -> *mut c_char {
    // JSON writes a NUL as \u0000, so there is never one in the text.
    CString::new(json).unwrap_or_default().into_raw()
}

/// # Safety
/// `at` points to `length` bytes that do not change during the call, or `length` is 0.
unsafe fn text<'a>(at: *const u8, length: usize) -> Option<&'a str> {
    if at.is_null() || length == 0 {
        return Some("");
    }
    // SAFETY: the caller promises it.
    std::str::from_utf8(unsafe { std::slice::from_raw_parts(at, length) }).ok()
}

fn invalid(why: &'static str) -> String {
    json::failure(&wax::Error::Invalid(why)).to_string()
}

/// # Safety
/// `folder` points to `length` bytes. `store` points to a place for a pointer, or is null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wax_open(folder: *const u8, length: usize, store: *mut *mut Wax) -> *mut c_char {
    if store.is_null() {
        return reply(invalid("there is no place to put the store"));
    }
    let open = || {
        // SAFETY: the caller promises it.
        let folder = unsafe { text(folder, length) }.filter(|f| !f.is_empty());
        let folder = folder.ok_or_else(|| invalid("the name of the folder is not UTF-8 text"))?;
        Wax::open(Path::new(folder), Reader::bundled()).map_err(|e| json::failure(&e).to_string())
    };
    let opened = catch_unwind(AssertUnwindSafe(open));
    let (at, said) = match opened.unwrap_or_else(|_| Err(json::mistake().to_string())) {
        Ok(wax) => (Box::into_raw(Box::new(wax)), r#"{"ok":{}}"#.to_owned()),
        Err(said) => (std::ptr::null_mut(), said),
    };
    // SAFETY: the caller promises it.
    unsafe { store.write(at) };
    reply(said)
}

/// # Safety
/// `store` comes from [`wax_open`] and is not closed, and `request` points to `length` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wax_call(store: *const Wax, request: *const u8, length: usize) -> *mut c_char {
    // SAFETY: the caller promises it.
    let (store, request) = unsafe { (store.as_ref(), text(request, length)) };
    reply(match (store, request) {
        (Some(store), Some(request)) => store.call(request),
        (None, _) => invalid("the store is not open"),
        (_, None) => invalid("the request is not UTF-8 text"),
    })
}

/// # Safety
/// `store` is null or comes from [`wax_open`], and nothing uses it now or later.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wax_close(store: *mut Wax) {
    if !store.is_null() {
        // SAFETY: the caller promises it.
        let store = unsafe { Box::from_raw(store) };
        let _ = catch_unwind(AssertUnwindSafe(|| drop(store)));
    }
}

/// # Safety
/// `reply` is null or comes from one of the functions above, and is not used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wax_free(reply: *mut c_char) {
    if !reply.is_null() {
        // SAFETY: the caller promises it.
        drop(unsafe { CString::from_raw(reply) });
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn wax_version() -> *const c_char {
    const VERSION: &CStr =
        match CStr::from_bytes_with_nul(concat!(env!("CARGO_PKG_VERSION"), "\0").as_bytes()) {
            Ok(v) => v,
            Err(_) => unreachable!(),
        };
    VERSION.as_ptr()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn take(reply: *mut c_char) -> serde_json::Value {
        // SAFETY: it comes from one of the functions below and is given back once.
        unsafe {
            let v = serde_json::from_slice(CStr::from_ptr(reply).to_bytes()).unwrap();
            wax_free(reply);
            v
        }
    }

    #[test]
    fn everything_can_be_done_through_c() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("a.wax");
        let folder = folder.to_str().unwrap();
        let mut store = std::ptr::null_mut();
        // SAFETY: every pointer is to something that outlives the call.
        unsafe {
            assert_eq!(
                take(wax_open(folder.as_ptr(), folder.len(), &mut store))["ok"],
                serde_json::json!({})
            );
            let call = |r: &str| take(wax_call(store, r.as_ptr(), r.len()));
            let ids = call(
                r#"{"do":"remember","memories":[{"text":"The cat is called Miso.","space":"home","at":5,"meta":{"a":[1]}},
                   {"text":"Rent is due on the first.\u0000","who":"agent","key":"k"}]}"#,
            );
            let id = ids["ok"]["ids"][0].as_str().unwrap().to_owned();
            let a = call(
                r#"{"do":"recall","question":"what is the cat's name?","explain":true,"patience":60000,"limit":1}"#,
            );
            let hit = &a["ok"]["hits"][0];
            assert_eq!((&hit["entry"]["id"], &hit["entry"]["meta"]["a"][0]), (&id.clone().into(), &1.into()));
            assert!(
                hit["why"].as_array().unwrap().len() > 4
                    && a["ok"]["took"]["reading"].as_f64().unwrap() > 0.0
            );
            let new = call(&format!(r#"{{"do":"correct","id":"{id}","text":"The cat is called Tofu."}}"#));
            assert_eq!(
                call(&format!(r#"{{"do":"history","id":{}}}"#, new["ok"]["id"]))["ok"]["memories"]
                    .as_array()
                    .unwrap()
                    .len(),
                2
            );
            assert_eq!(
                call(r#"{"do":"list","space":"home"}"#)["ok"]["memories"][0]["text"],
                "The cat is called Tofu."
            );
            assert_eq!(call(r#"{"do":"spaces"}"#)["ok"]["spaces"].as_array().unwrap().len(), 2);
            let gone = call(&format!(r#"{{"do":"forget","ids":[{}]}}"#, new["ok"]["id"]));
            assert_eq!(
                (gone["ok"]["ids"].as_array().unwrap().len(), &gone["ok"]["complete"]),
                (2, &true.into())
            );
            assert_eq!(call(r#"{"do":"settle","patience":60000}"#)["ok"]["settled"], true);
            assert_eq!(call(r#"{"do":"stats"}"#)["ok"]["current"], 1);
            assert_eq!(call(r#"{"do":"check"}"#)["ok"]["damaged"], 0);
            assert_eq!(
                call(&format!(r#"{{"do":"get","id":"{id}"}}"#))["ok"]["text"],
                serde_json::Value::Null
            );
            for (wrong, kind) in [
                ("{", "invalid"),
                (r#"{"do":"fly"}"#, "invalid"),
                (r#"{"do":"recall"}"#, "invalid"),
                (r#"{"do":"stats","typo":1}"#, "invalid"),
                (r#"{"do":"get","id":"7"}"#, "invalid"),
                (r#"["stats"]"#, "invalid"),
                (r#"{"do":"remember","memories":[["A text."]]}"#, "invalid"),
                (r#"{"do":"correct","id":"00000000-0000-7000-8000-000000000000","text":"x"}"#, "not_found"),
            ] {
                assert_eq!(call(wrong)["error"]["kind"], kind, "{wrong}");
            }
            assert_eq!(take(wax_call(store, [0xFFu8].as_ptr(), 1))["error"]["kind"], "invalid");
            wax_close(store);
            assert_eq!(take(wax_call(std::ptr::null(), b"{}".as_ptr(), 2))["error"]["kind"], "invalid");
            let file = dir.path().join("a.wax/log.db");
            let file = file.to_str().unwrap();
            assert_eq!(take(wax_open(file.as_ptr(), file.len(), &mut store))["error"]["kind"], "not_a_store");
            assert!(store.is_null());
            assert_eq!(take(wax_open(file.as_ptr(), 1, std::ptr::null_mut()))["error"]["kind"], "invalid");
            wax_free(std::ptr::null_mut());
            wax_close(std::ptr::null_mut());
        }
    }
}
