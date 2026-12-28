// Wax for every language that can call C.
//
// All text is UTF-8. Requests and replies are JSON: see v2/crates/wax/src/json.rs for what can be
// asked. A reply is {"ok": {...}} or {"error": {"kind": "...", "message": "..."}}, and has to be
// given back with wax_free. All functions may be called from any thread, several at once.

#ifndef WAX_H
#define WAX_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct wax_store wax_store;

// Opens the store in a folder, or makes one. On success sets *store and returns {"ok": {}}.
// Otherwise sets it to NULL and returns the error.
char *wax_open(const uint8_t *folder, size_t length, wax_store **store);

// Does what a request says.
char *wax_call(const wax_store *store, const uint8_t *request, size_t length);

// Closes the store. No call may be using it or come after this. NULL is fine.
void wax_close(wax_store *store);

// Gives back a reply. NULL is fine.
void wax_free(char *reply);

// The version, such as "2.0.0". Not to be given back.
const char *wax_version(void);

#ifdef __cplusplus
}
#endif

#endif
