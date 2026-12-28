//! A server through which devices share a Wax store. Whoever runs it sees only sealed files: how many there are,
//! about how large, and when they came.
//!
//! Each store has a place, which nobody can guess, and a token, which has to come with every request
//! (`Authorization: Bearer ...`). Both are made from the code that the user takes from one device to another, and
//! the first file that comes for a place makes it. `v2/crates/wax-store/src/mirror.rs` is the other side.
//!
//! | | |
//! |---|---|
//! | `GET /v1/PLACE` | The names of its files with their marks: what tells a file from others with its name. With `If-None-Match`, 304 if nothing has changed. |
//! | `GET /v1/PLACE/log/NAME` | A file. The same for `devices` instead of `log`, here and below. |
//! | `PUT /v1/PLACE/log/NAME` | Keeps a file. `Wax-Was` is the mark of the one that it takes the place of, if there is one. 412 if another one is there. |
//! | `DELETE /v1/PLACE/log/NAME` | Deletes it, if it still is the one that `Wax-Was` names. |
//! | `DELETE /v1/PLACE` | Deletes everything. |

mod shelf;

use axum::{
    Json, Router,
    body::{Body, to_bytes},
    extract::{FromRequestParts, Path, State},
    http::{HeaderMap, HeaderName, Method, StatusCode, header, request::Parts},
    response::{IntoResponse, Response},
    routing::get,
};
use serde_json::json;
use sha2::{Digest, Sha256};
use shelf::{No, Shelf};
use std::{collections::HashMap, sync::Arc, time::Duration};
use tower_http::{cors, timeout::TimeoutLayer};

pub struct Settings {
    pub database: std::path::PathBuf,
    /// Only who knows it can begin to share through this server.
    pub key: Option<String>,
    /// How many bytes each store, and all of them together, may take here.
    pub most_each: u64,
    pub most: u64,
}

/// Larger than what a single memory can take, once it is sealed.
const LARGEST: usize = 128 << 20;
/// For a large file on a slow line.
const LONGEST: Duration = Duration::from_secs(600);

const WAS: HeaderName = HeaderName::from_static("wax-was");
const KEY: HeaderName = HeaderName::from_static("wax-key");

struct Server {
    shelf: Shelf,
    key: Option<String>,
}

impl Server {
    fn may_begin(&self, headers: &HeaderMap) -> bool {
        // Of the hashes, how long it takes to compare them says nothing about the key.
        let hash = |key: String| Sha256::digest(key);
        self.key.is_none() || self.key.clone().map(hash) == text(headers, &KEY).map(hash)
    }
}

pub fn router(settings: Settings) -> Result<Router, Box<dyn std::error::Error>> {
    let shelf = Shelf::open(&settings.database, settings.most_each, settings.most)?;
    let server = Arc::new(Server { shelf, key: settings.key });
    // Web pages may ask as well. They need the token like everybody else.
    let cors = cors::CorsLayer::new()
        .allow_origin(cors::Any)
        .allow_methods([Method::GET, Method::PUT, Method::DELETE])
        .allow_headers([header::AUTHORIZATION, header::CONTENT_TYPE, header::IF_NONE_MATCH, WAS, KEY])
        .expose_headers([header::ETAG])
        .max_age(Duration::from_secs(86_400));
    Ok(Router::new()
        .route("/", get(async || "This is a Wax server. See https://github.com/christopherkarani/wax\n"))
        .route("/v1/{place}", get(list).delete(clear))
        .route("/v1/{place}/{within}/{file}", get(fetch).put(put).delete(delete))
        .layer(TimeoutLayer::with_status_code(StatusCode::REQUEST_TIMEOUT, LONGEST))
        .layer(cors)
        .with_state(server))
}

/// The place, the file if there is one, and the token of a request that makes sense.
struct Asked {
    place: String,
    name: String,
    token: String,
}
impl<S: Send + Sync> FromRequestParts<S> for Asked {
    type Rejection = Response;
    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, Response> {
        let Path(path) = Path::<HashMap<String, String>>::from_request_parts(parts, state)
            .await
            .map_err(IntoResponse::into_response)?;
        let part = |name: &str| path.get(name).map_or("", String::as_str);
        let bearer = parts.headers.get(header::AUTHORIZATION).and_then(|h| h.to_str().ok());
        let token = bearer.and_then(|h| h.strip_prefix("Bearer ")).filter(|t| is_hex(t, 64));
        let Some(token) = token else {
            return Err(refuse(StatusCode::UNAUTHORIZED, "the token is missing"));
        };
        let (place, within, file) = (part("place"), part("within"), part("file"));
        let is_file = ["log", "devices"].contains(&within)
            && file.strip_suffix(".wax").is_some_and(|id| is_hex(id, 32));
        if !is_hex(place, 32) || !(is_file || path.len() == 1) {
            return Err(refuse(StatusCode::NOT_FOUND, "there can be no such file"));
        }
        Ok(Self { place: place.into(), name: format!("{within}/{file}"), token: token.into() })
    }
}

fn is_hex(text: &str, long: usize) -> bool {
    text.len() == long && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn refuse(status: StatusCode, why: &str) -> Response {
    (status, Json(json!({ "error": why }))).into_response()
}

/// Asks the database, on a thread that may wait.
async fn ask<T: Send + 'static>(
    server: Arc<Server>,
    what: impl FnOnce(&Server) -> Result<T, No> + Send + 'static,
) -> Result<T, Response> {
    let done = tokio::task::spawn_blocking(move || what(&server)).await;
    let broken = |e: &dyn std::fmt::Display| {
        eprintln!("wax-server: {e}");
        refuse(StatusCode::INTERNAL_SERVER_ERROR, "something is wrong with the server")
    };
    done.map_err(|e| broken(&e))?.map_err(|no| match no {
        No::Unknown => refuse(StatusCode::NOT_FOUND, "nothing is shared here"),
        No::Forbidden => refuse(StatusCode::FORBIDDEN, "the token is wrong"),
        No::Gone => refuse(StatusCode::GONE, "the file is gone"),
        No::Other => refuse(StatusCode::PRECONDITION_FAILED, "there is another file"),
        No::Full => refuse(StatusCode::INSUFFICIENT_STORAGE, "there may not be more on this server"),
        No::Broken(e) => broken(&e),
    })
}

fn text(headers: &HeaderMap, name: &HeaderName) -> Option<String> {
    headers.get(name).and_then(|h| h.to_str().ok()).map(Into::into)
}

async fn list(
    State(server): State<Arc<Server>>,
    asked: Asked,
    headers: HeaderMap,
) -> Result<Response, Response> {
    let seen = text(&headers, &header::IF_NONE_MATCH);
    // A proxy may have marked it as weak.
    let seen = seen.and_then(|t| t.trim_start_matches("W/").trim_matches('"').parse().ok());
    let may_begin = server.may_begin(&headers);
    let listing = ask(server, move |s| match s.shelf.list(&asked.place, &asked.token, seen) {
        Err(No::Unknown) => Ok(None),
        listing => listing.map(Some),
    });
    Ok(match listing.await? {
        None => {
            let why = json!({ "error": "nothing is shared here", "may_begin": may_begin });
            (StatusCode::NOT_FOUND, Json(why)).into_response()
        }
        Some(None) => StatusCode::NOT_MODIFIED.into_response(),
        Some(Some(l)) => {
            let tag =
                [(header::ETAG, format!("\"{}\"", l.version)), (header::CACHE_CONTROL, "no-cache".into())];
            (tag, Json(json!({ "files": l.files }))).into_response()
        }
    })
}

async fn fetch(State(server): State<Arc<Server>>, asked: Asked) -> Result<Response, Response> {
    let file = ask(server, move |s| s.shelf.get(&asked.place, &asked.token, &asked.name)).await?;
    let about = [(header::CONTENT_TYPE, "application/octet-stream"), (header::CACHE_CONTROL, "no-store")];
    Ok((about, file).into_response())
}

async fn put(
    State(server): State<Arc<Server>>,
    asked: Asked,
    headers: HeaderMap,
    file: Body,
) -> Result<Response, Response> {
    let was = text(&headers, &WAS);
    let (place, token) = (asked.place.clone(), asked.token.clone());
    // Before anything is received.
    let is_theirs = ask(server.clone(), move |s| s.shelf.is_theirs(&place, &token)).await?;
    if !is_theirs && !server.may_begin(&headers) {
        return Err(refuse(
            StatusCode::FORBIDDEN,
            "nobody can begin to share here without the key of this server",
        ));
    }
    let file = to_bytes(file, LARGEST).await;
    let file =
        file.map_err(|_| refuse(StatusCode::PAYLOAD_TOO_LARGE, "the file is too large, or did not arrive"))?;
    if file.is_empty() || !file.len().is_multiple_of(4096) {
        return Err(refuse(StatusCode::BAD_REQUEST, "the file is not whole"));
    }
    ask(server, move |s| s.shelf.put(&asked.place, &asked.token, &asked.name, was.as_deref(), &file)).await?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

async fn delete(
    State(server): State<Arc<Server>>,
    asked: Asked,
    headers: HeaderMap,
) -> Result<Response, Response> {
    let was = text(&headers, &WAS);
    ask(server, move |s| s.shelf.delete(&asked.place, &asked.token, &asked.name, was.as_deref())).await?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

async fn clear(State(server): State<Arc<Server>>, asked: Asked) -> Result<Response, Response> {
    ask(server, move |s| s.shelf.clear(&asked.place, &asked.token)).await?;
    Ok(StatusCode::NO_CONTENT.into_response())
}
