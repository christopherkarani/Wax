//! Wax for Kotlin and Java, on Android and elsewhere. `v2/kotlin` holds the other side, the class `Native`.
//!
//! Texts go through as bytes, because what Java calls UTF-8 is something else.

use jni::{
    Env, EnvUnowned,
    errors::{Result, ThrowRuntimeExAndDefault},
    objects::{JByteArray, JClass, JLongArray},
    sys::jlong,
};
use std::{
    panic::{AssertUnwindSafe, catch_unwind},
    path::Path,
};
use wax::{Error, Reader, Wax, json};

fn text(env: &Env, bytes: &JByteArray) -> Result<Option<String>> {
    Ok(String::from_utf8(env.convert_byte_array(bytes)?).ok())
}

fn invalid(why: &'static str) -> String {
    json::failure(&Error::Invalid(why)).to_string()
}

const NO_ROOM: &str = r#"{"error":{"kind":"memory","message":"Java has too little memory left for the reply; ask for less at once"}}"#;

fn give<'l>(env: &mut Env<'l>, reply: &str) -> Result<JByteArray<'l>> {
    match env.byte_array_from_slice(reply.as_bytes()) {
        Ok(reply) => Ok(reply),
        Err(_) => {
            env.exception_clear();
            env.byte_array_from_slice(NO_ROOM.as_bytes())
        }
    }
}

/// Opens the store in a folder, and writes where it is into `store`. Gives back a reply.
#[unsafe(no_mangle)]
pub extern "system" fn Java_io_github_christopherkarani_wax_Native_open<'l>(
    mut env: EnvUnowned<'l>,
    _: JClass<'l>,
    folder: JByteArray<'l>,
    store: JLongArray<'l>,
) -> JByteArray<'l> {
    env.with_env(|env| -> Result<_> {
        let opened = match text(env, &folder)?.filter(|f| !f.is_empty()) {
            Some(folder) => {
                catch_unwind(AssertUnwindSafe(|| Wax::open(Path::new(&folder), Reader::bundled())))
            }
            None => Ok(Err(Error::Invalid("the folder needs a name"))),
        };
        let reply = match opened {
            Ok(Ok(wax)) => {
                let wax = Box::into_raw(Box::new(wax));
                store.set_region(env, 0, &[wax as jlong])?;
                r#"{"ok":{}}"#.to_owned()
            }
            Ok(Err(e)) => json::failure(&e).to_string(),
            Err(_) => json::mistake().to_string(),
        };
        give(env, &reply)
    })
    .resolve::<ThrowRuntimeExAndDefault>()
}

/// Does what a request says, and gives back the reply.
///
/// # Safety
/// `store` comes from `open` and is not closed.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_io_github_christopherkarani_wax_Native_call<'l>(
    mut env: EnvUnowned<'l>,
    _: JClass<'l>,
    store: jlong,
    request: JByteArray<'l>,
) -> JByteArray<'l> {
    env.with_env(|env| -> Result<_> {
        // SAFETY: the caller promises it.
        let store = unsafe { (store as *const Wax).as_ref() };
        let reply = match (store, text(env, &request)?) {
            (Some(store), Some(request)) => store.call(&request),
            (None, _) => invalid("the store is not open"),
            (_, None) => invalid("the request is not UTF-8 text"),
        };
        give(env, &reply)
    })
    .resolve::<ThrowRuntimeExAndDefault>()
}

/// # Safety
/// `store` comes from `open`, and nothing uses it now or later.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_io_github_christopherkarani_wax_Native_close<'l>(
    mut env: EnvUnowned<'l>,
    _: JClass<'l>,
    store: jlong,
) {
    env.with_env(|_| -> Result<_> {
        if store != 0 {
            // SAFETY: the caller promises it.
            let store = unsafe { Box::from_raw(store as *mut Wax) };
            let _ = catch_unwind(AssertUnwindSafe(|| drop(store)));
        }
        Ok(())
    })
    .resolve::<ThrowRuntimeExAndDefault>()
}
