//! The time zone in a browser. The C library that SQLite uses there knows none, so its function for that is
//! replaced by one that asks JavaScript.

use std::ffi::c_void;

#[link(wasm_import_module = "wax")]
unsafe extern "C" {
    /// How many seconds the clocks here are ahead of UTC at a time, in seconds since 1970.
    safe fn ahead(at: f64) -> i32;
}
unsafe extern "C" {
    fn gmtime_r(at: *const i64, to: *mut c_void) -> *mut c_void;
}

/// # Safety
/// `at` points to a time, and `to` to a `struct tm`.
#[unsafe(no_mangle)]
unsafe extern "C" fn localtime_r(at: *const i64, to: *mut c_void) -> *mut c_void {
    // SAFETY: the caller promises it.
    let at = unsafe { *at };
    let here = at.saturating_add(ahead(at as f64).into());
    // SAFETY: the caller promises it.
    unsafe { gmtime_r(&here, to) }
}
