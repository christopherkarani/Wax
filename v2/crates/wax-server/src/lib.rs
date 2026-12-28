//! A server through which devices share a Wax store. Whoever runs it sees only sealed files: how many there are,
//! about how large, and when they came.
//!
//! Each store has a place, which nobody can guess, and a token, which has to come with every request
//! (`Authorization: Bearer ...`). Both are made from the code that the user takes from one device to another, and
//! the first file that comes for a place makes it. `v2/crates/wax-store/src/mirror.rs` is the other side.
//!
//! | | |
//! |---|---|
//! | `GET /v1/PLACE` | The names of its files with their marks: what tells a file from others with its name. With `If-None-Match`, 304 if nothing has changed. `Wax-Room` says how many bytes more a file may have, and one that takes the place of others. |
//! | `GET /v1/PLACE/log/NAME` | A file. The same for `devices` instead of `log`, here and below. |
//! | `PUT /v1/PLACE/log/NAME` | Keeps a file. `Wax-Was` is the mark of the one that it takes the place of, if there is one. 412 if another one is there. With `Wax-Replaces: 1`, others are deleted after it, and there is a little more room. 507 if there is none. |
//! | `DELETE /v1/PLACE/log/NAME` | Deletes it, if it still is the one that `Wax-Was` names. |
//! | `DELETE /v1/PLACE` | Deletes everything. With `If-Match`, 412 if it has changed. Nothing new may come for a while after that: 410. |

mod door;
mod load;
mod shelf;

use axum::{
    Json, Router,
    body::Body,
    extract::{FromRequestParts, Path, State},
    http::{HeaderMap, HeaderName, Method, StatusCode, header, request::Parts},
    response::{IntoResponse, Response},
    routing::get,
};
use load::{Leaving, Loads, Lost, ignore};
use serde_json::json;
use sha2::{Digest, Sha256};
use shelf::{New, No, Room, Shelf, tag};
use std::{collections::HashMap, sync::Arc, time::Duration};
use tokio::net::TcpListener;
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
const LARGEST: u64 = 128 << 20;
/// For a large file on a slow line.
const LONGEST: Duration = Duration::from_secs(600);
/// How long those that are there when the server ends have to come to an end.
const LAST: Duration = Duration::from_secs(10);

const WAS: HeaderName = HeaderName::from_static("wax-was");
const KEY: HeaderName = HeaderName::from_static("wax-key");
const REPLACES: HeaderName = HeaderName::from_static("wax-replaces");
const ROOM: HeaderName = HeaderName::from_static("wax-room");

struct Server {
    shelf: Shelf,
    loads: Loads,
    key: Option<String>,
}

impl Server {
    fn may_begin(&self, headers: &HeaderMap) -> bool {
        // Of the hashes, how long it takes to compare them says nothing about the key.
        let hash = |key: String| Sha256::digest(key);
        self.key.is_none() || self.key.clone().map(hash) == text(headers, &KEY).map(hash)
    }
}

/// Answers everybody who comes to `listener`, until `end` comes.
pub async fn serve(
    listener: TcpListener,
    settings: Settings,
    end: impl Future<Output = ()> + Send + 'static,
) -> Result<(), Box<dyn std::error::Error>> {
    let (tell, told) = tokio::sync::oneshot::channel();
    let end = async {
        end.await;
        let _ = tell.send(());
    };
    let all = axum::serve(door::Door::new(listener), router(settings)?).with_graceful_shutdown(end);
    let late = async {
        // Without a word if it all ended by itself.
        if told.await.is_ok() {
            tokio::time::sleep(LAST).await;
        } else {
            std::future::pending().await
        }
    };
    tokio::select! {
        done = all => done?,
        () = late => {}
    }
    Ok(())
}

pub fn router(settings: Settings) -> Result<Router, Box<dyn std::error::Error>> {
    // Anything else could not be in a request.
    if settings.key.as_ref().is_some_and(|k| k.is_empty() || !k.bytes().all(|b| b.is_ascii_graphic())) {
        return Err("the key may have only letters from a to z, digits and signs, and no spaces".into());
    }
    let shelf = Shelf::open(&settings.database, settings.most_each, settings.most)?;
    let folder = settings.database.parent().filter(|f| !f.as_os_str().is_empty()).unwrap_or(".".as_ref());
    let loads = Loads::new(folder.into(), (settings.most / 8).max(2 * LARGEST));
    let server = Arc::new(Server { shelf, loads, key: settings.key });
    // Web pages may ask as well. They need the token like everybody else.
    let cors = cors::CorsLayer::new()
        .allow_origin(cors::Any)
        .allow_methods([Method::GET, Method::PUT, Method::DELETE])
        .allow_headers([
            header::AUTHORIZATION,
            header::CONTENT_TYPE,
            header::IF_MATCH,
            header::IF_NONE_MATCH,
            WAS,
            REPLACES,
            KEY,
        ])
        .expose_headers([header::ETAG, ROOM])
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
#[derive(Clone)]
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

fn broken(e: &dyn std::fmt::Display) -> Response {
    eprintln!("wax-server: {e}");
    refuse(StatusCode::INTERNAL_SERVER_ERROR, "something is wrong with the server")
}

/// Asks the database, on a thread that may wait.
async fn ask<T: Send + 'static>(
    server: Arc<Server>,
    what: impl FnOnce(&Server) -> Result<T, No> + Send + 'static,
) -> Result<T, Response> {
    let done = tokio::task::spawn_blocking(move || what(&server)).await;
    done.map_err(|e| broken(&e))?.map_err(|no| match no {
        No::Unknown => refuse(StatusCode::NOT_FOUND, "nothing is shared here"),
        No::Forbidden => refuse(StatusCode::FORBIDDEN, "the token is wrong"),
        No::Gone => refuse(StatusCode::GONE, "the file is gone"),
        No::Other => refuse(StatusCode::PRECONDITION_FAILED, "there is another file"),
        No::Full => refuse(StatusCode::INSUFFICIENT_STORAGE, "there may not be more on this server"),
        No::Ended => refuse(StatusCode::GONE, "all devices have just stopped sharing this"),
        No::Broken(e) => broken(&e),
    })
}

fn text(headers: &HeaderMap, name: &HeaderName) -> Option<String> {
    headers.get(name).and_then(|h| h.to_str().ok()).map(Into::into)
}

/// The tag in such a header. A proxy may have marked it as weak.
fn tag_in(headers: &HeaderMap, name: &HeaderName) -> Option<String> {
    text(headers, name).map(|t| t.trim_start_matches("W/").trim_matches('"').into())
}

async fn list(
    State(server): State<Arc<Server>>,
    asked: Asked,
    headers: HeaderMap,
) -> Result<Response, Response> {
    let may_begin = server.may_begin(&headers);
    let (files, Room { any, replacing }) =
        ask(server, move |s| s.shelf.list(&asked.place, &asked.token)).await?;
    let room = [(ROOM, format!("{any} {replacing}")), (header::CACHE_CONTROL, "no-cache".into())];
    let Some(files) = files else {
        let why = json!({ "error": "nothing is shared here", "may_begin": may_begin });
        return Ok((StatusCode::NOT_FOUND, room, Json(why)).into_response());
    };
    let now = tag(&files);
    let etag = [(header::ETAG, format!("\"{now}\""))];
    if tag_in(&headers, &header::IF_NONE_MATCH) == Some(now) {
        return Ok((StatusCode::NOT_MODIFIED, room, etag).into_response());
    }
    Ok((room, etag, Json(json!({ "files": files }))).into_response())
}

const BUSY: &str = "too much is going on at this server; it will do in a moment";

async fn fetch(State(server): State<Arc<Server>>, asked: Asked) -> Result<Response, Response> {
    let Asked { place, name, token } = asked.clone();
    let size = ask(server.clone(), move |s| s.shelf.size(&place, &token, &name)).await?;
    let taken = server.loads.take(size).await;
    let taken = taken.ok_or_else(|| refuse(StatusCode::SERVICE_UNAVAILABLE, BUSY))?;
    let get = move |s: &Server| {
        let mut file = s.loads.file()?;
        let size = s.shelf.get(&asked.place, &asked.token, &asked.name, &mut file)?;
        Ok((file, size))
    };
    let (file, size) = ask(server, get).await?;
    let about = [(header::CONTENT_TYPE, "application/octet-stream"), (header::CACHE_CONTROL, "no-store")];
    Ok((about, Body::new(Leaving::new(file, size, taken))).into_response())
}

async fn put(
    State(server): State<Arc<Server>>,
    asked: Asked,
    headers: HeaderMap,
    mut file: Body,
) -> Result<Response, Response> {
    let done = keep(server, asked, &headers, &mut file).await;
    if done.is_err() {
        ignore(file).await;
    }
    done.map(|()| StatusCode::NO_CONTENT.into_response())
}
async fn keep(
    server: Arc<Server>,
    asked: Asked,
    headers: &HeaderMap,
    file: &mut Body,
) -> Result<(), Response> {
    let size = text(headers, &header::CONTENT_LENGTH).and_then(|n| n.parse::<u64>().ok());
    let size =
        size.ok_or_else(|| refuse(StatusCode::LENGTH_REQUIRED, "nobody said how large the file is"))?;
    if size > LARGEST {
        return Err(refuse(StatusCode::PAYLOAD_TOO_LARGE, "the file is too large"));
    }
    if size == 0 || !size.is_multiple_of(4096) {
        return Err(refuse(StatusCode::BAD_REQUEST, "the file is not whole"));
    }
    let Asked { place, name, token } = asked;
    let new = New { name, was: text(headers, &WAS), size, replaces: headers.contains_key(REPLACES) };
    // Before anything is received.
    let (to, with, what) = (place.clone(), token.clone(), new.clone());
    let is_theirs = ask(server.clone(), move |s| s.shelf.may_put(&to, &with, &what));
    if !is_theirs.await? && !server.may_begin(headers) {
        return Err(refuse(
            StatusCode::FORBIDDEN,
            "nobody can begin to share here without the key of this server",
        ));
    }
    let received = server.loads.receive(std::mem::take(file), size).await;
    let (mut file, _taken) = received.map_err(|lost| match lost {
        Lost::Late => refuse(StatusCode::REQUEST_TIMEOUT, "the file did not arrive"),
        Lost::Busy => refuse(StatusCode::SERVICE_UNAVAILABLE, BUSY),
        Lost::Broken(e) => broken(&e),
    })?;
    ask(server, move |s| s.shelf.put(&place, &token, &new, &mut file)).await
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

async fn clear(
    State(server): State<Arc<Server>>,
    asked: Asked,
    headers: HeaderMap,
) -> Result<Response, Response> {
    let (was, may_begin) = (tag_in(&headers, &header::IF_MATCH), server.may_begin(&headers));
    ask(server, move |s| s.shelf.clear(&asked.place, &asked.token, was.as_deref(), may_begin)).await?;
    Ok(StatusCode::NO_CONTENT.into_response())
}
