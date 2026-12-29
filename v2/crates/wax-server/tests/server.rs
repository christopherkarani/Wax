use axum::{
    Router,
    body::{Body, to_bytes},
    http::{HeaderMap, Request, StatusCode},
};
use std::{fs, path::Path};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tower::ServiceExt;
use wax_server::{Settings, router, serve};

const PLACE: &str = "/v1/00112233445566778899aabbccddeeff";
const NAME: &str = "/log/0197a5b0c1d27e3f8a9b0c1d2e3f4a5b.wax";
const MB: u64 = 1_000_000;

fn at(dir: &Path, key: Option<&str>, most_each: u64, most: u64) -> Router {
    let database = dir.join("server.db");
    router(Settings { database, key: key.map(Into::into), most_each, most }).unwrap()
}

/// A sealed file: what tells it from others comes first.
fn file(n: u8, blocks: usize) -> Vec<u8> {
    let mut all = vec![n; 4096 * blocks];
    all[8..12].copy_from_slice(b"word");
    all
}
fn mark(file: &[u8]) -> String {
    file[..32].iter().map(|b| format!("{b:02x}")).collect()
}

async fn ask(
    router: &Router,
    how: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: Vec<u8>,
) -> (StatusCode, HeaderMap, Vec<u8>) {
    let token = format!("Bearer {}", "a".repeat(64));
    let mut request = Request::builder().method(how).uri(path);
    if !headers.iter().any(|(name, _)| *name == "authorization") {
        request = request.header("authorization", token);
    }
    for (name, value) in headers {
        request = request.header(*name, *value);
    }
    if how == "PUT" {
        request = request.header("content-length", body.len());
    }
    let reply = router.clone().oneshot(request.body(Body::from(body)).unwrap()).await.unwrap();
    let (parts, body) = reply.into_parts();
    (parts.status, parts.headers, to_bytes(body, usize::MAX).await.unwrap().to_vec())
}

async fn listing(router: &Router) -> serde_json::Value {
    let (status, _, body) = ask(router, "GET", PLACE, &[], vec![]).await;
    assert_eq!(status, 200);
    serde_json::from_slice::<serde_json::Value>(&body).unwrap()["files"].take()
}

#[tokio::test]
async fn keeps_replaces_and_deletes() {
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), None, 100 * MB, 100 * MB);
    let path = &format!("{PLACE}{NAME}");
    let (one, two) = (file(1, 1), file(2, 3));
    assert_eq!(ask(&r, "GET", PLACE, &[], vec![]).await.0, 404);
    assert_eq!(ask(&r, "PUT", path, &[], one.clone()).await.0, 204);
    // Once more, because the answer did not arrive.
    assert_eq!(ask(&r, "PUT", path, &[], one.clone()).await.0, 204);
    assert_eq!(ask(&r, "GET", path, &[], vec![]).await.2, one);
    assert_eq!(listing(&r).await, serde_json::json!({ &NAME[1..]: mark(&one) }));

    let tag = ask(&r, "GET", PLACE, &[], vec![]).await.1["etag"].to_str().unwrap().to_owned();
    assert_eq!(ask(&r, "GET", PLACE, &[("if-none-match", &tag)], vec![]).await.0, 304);
    assert_eq!(ask(&r, "GET", PLACE, &[("if-none-match", &format!("W/{tag}"))], vec![]).await.0, 304);
    // Whoever does not know what is there now would undo what somebody else did.
    assert_eq!(ask(&r, "PUT", path, &[], two.clone()).await.0, 412);
    assert_eq!(ask(&r, "PUT", path, &[("wax-was", &mark(&two))], two.clone()).await.0, 412);
    for _ in 0..2 {
        assert_eq!(ask(&r, "PUT", path, &[("wax-was", &mark(&one))], two.clone()).await.0, 204);
    }
    assert_eq!(ask(&r, "GET", PLACE, &[("if-none-match", &tag)], vec![]).await.0, 200);
    assert_eq!(ask(&r, "DELETE", path, &[("wax-was", &mark(&one))], vec![]).await.0, 412);

    // It is all still there after the server was away.
    drop(r);
    let r = at(dir.path(), None, 100 * MB, 100 * MB);
    assert_eq!(ask(&r, "GET", path, &[], vec![]).await.2, two);
    assert_eq!(ask(&r, "DELETE", path, &[("wax-was", &mark(&two))], vec![]).await.0, 204);
    assert_eq!(ask(&r, "DELETE", path, &[], vec![]).await.0, 410);
    assert_eq!(ask(&r, "GET", path, &[], vec![]).await.0, 410);
    assert_eq!(listing(&r).await, serde_json::json!({}));
    // Nor is it in what the server keeps on disk.
    for f in fs::read_dir(dir.path()).unwrap() {
        let bytes = fs::read(f.unwrap().path()).unwrap();
        assert!(!bytes.windows(4).any(|w| w == b"word"));
    }
    assert_eq!(ask(&r, "DELETE", PLACE, &[], vec![]).await.0, 204);
    assert_eq!(ask(&r, "GET", PLACE, &[], vec![]).await.0, 404);
}

#[tokio::test]
async fn nothing_comes_back_after_the_end() {
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), None, 100 * MB, 100 * MB);
    let path = &format!("{PLACE}{NAME}");
    let tag = async || ask(&r, "GET", PLACE, &[], vec![]).await.1["etag"].to_str().unwrap().to_owned();
    assert_eq!(ask(&r, "PUT", path, &[], file(1, 1)).await.0, 204);
    let one = tag().await;
    assert_eq!(ask(&r, "PUT", path, &[("wax-was", &mark(&file(1, 1)))], file(2, 1)).await.0, 204);
    let two = tag().await;
    assert_ne!(one, two);
    // Another device has come since somebody took itself for the last one.
    assert_eq!(ask(&r, "DELETE", PLACE, &[("if-match", &one)], vec![]).await.0, 412);
    assert_eq!(ask(&r, "DELETE", PLACE, &[("if-match", &two)], vec![]).await.0, 204);
    // This one was on its way already.
    assert_eq!(ask(&r, "PUT", path, &[], file(3, 1)).await.0, 410);
    assert_eq!(ask(&r, "GET", PLACE, &[], vec![]).await.0, 404);
    // Or even the first one was.
    let other = PLACE.replace("00", "01");
    assert_eq!(ask(&r, "DELETE", &other, &[], vec![]).await.0, 204);
    assert_eq!(ask(&r, "PUT", &format!("{other}{NAME}"), &[], file(3, 1)).await.0, 410);
    assert_eq!(ask(&r, "PUT", &format!("{}{NAME}", PLACE.replace("00", "02")), &[], file(3, 1)).await.0, 204);

    // The same tag means the same files, whatever happened to the server.
    drop(r);
    fs::remove_file(dir.path().join("server.db")).unwrap();
    let r = at(dir.path(), None, 100 * MB, 100 * MB);
    assert_eq!(ask(&r, "PUT", path, &[], file(2, 1)).await.0, 204);
    assert_eq!(ask(&r, "GET", PLACE, &[("if-none-match", &one)], vec![]).await.0, 200);
    assert_eq!(ask(&r, "GET", PLACE, &[("if-none-match", &two)], vec![]).await.0, 304);
}

#[tokio::test]
async fn only_whoever_has_the_token_gets_in() {
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), Some("open-sesame"), 100 * MB, 100 * MB);
    let path = &format!("{PLACE}{NAME}");
    let key = ("wax-key", "open-sesame");
    assert_eq!(ask(&r, "PUT", path, &[], file(1, 1)).await.0, 403);
    assert_eq!(ask(&r, "PUT", path, &[("wax-key", "open")], file(1, 1)).await.0, 403);
    for (headers, may_begin) in [(&[][..], "false"), (&[key], "true")] {
        let (status, _, body) = ask(&r, "GET", PLACE, headers, vec![]).await;
        let said = format!("\"may_begin\":{may_begin}");
        assert!(status == 404 && String::from_utf8(body).unwrap().contains(&said));
    }
    assert_eq!(ask(&r, "PUT", path, &[key], file(1, 1)).await.0, 204);
    // Whoever shares already needs no key, such as other devices.
    assert_eq!(ask(&r, "PUT", path, &[("wax-was", &mark(&file(1, 1)))], file(2, 1)).await.0, 204);

    let other = format!("Bearer {}", "b".repeat(64));
    let missing = [("authorization", "Basic abc")];
    for (how, path) in [("GET", PLACE), ("GET", path), ("PUT", path), ("DELETE", path), ("DELETE", PLACE)] {
        assert_eq!(ask(&r, how, path, &[("authorization", &other), key], file(3, 1)).await.0, 403, "{how}");
        assert_eq!(ask(&r, how, path, &missing, file(3, 1)).await.0, 401, "{how}");
    }
    assert_eq!(ask(&r, "GET", path, &[], vec![]).await.2, file(2, 1));
    for odd in ["/log/..%2f..%2fx.wax", "/other/0197a5b0c1d27e3f8a9b0c1d2e3f4a5b.wax", "/log/ABC.wax"] {
        assert_eq!(ask(&r, "PUT", &format!("{PLACE}{odd}"), &[key], file(1, 1)).await.0, 404, "{odd}");
    }
    assert_eq!(ask(&r, "GET", "/v1/short", &[], vec![]).await.0, 404);
}

#[tokio::test]
async fn nobody_takes_all_the_room() {
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), None, 3 * 4096, 5 * 4096);
    let path = |place: u32, n: u32| format!("/v1/{place:032x}/log/{n:032x}.wax");
    assert_eq!(ask(&r, "PUT", &path(1, 1), &[], file(1, 2)).await.0, 204);
    assert_eq!(ask(&r, "PUT", &path(1, 2), &[], file(1, 2)).await.0, 507);
    // A smaller one can always take its place.
    assert_eq!(ask(&r, "PUT", &path(1, 1), &[("wax-was", &mark(&file(1, 2)))], file(2, 1)).await.0, 204);
    assert_eq!(ask(&r, "PUT", &path(1, 2), &[], file(1, 2)).await.0, 204);
    assert_eq!(ask(&r, "PUT", &path(2, 1), &[], file(1, 3)).await.0, 507);
    assert_eq!(ask(&r, "PUT", &path(2, 1), &[], file(1, 2)).await.0, 204);
    assert_eq!(ask(&r, "DELETE", &path(1, 2), &[], vec![]).await.0, 204);
    assert_eq!(ask(&r, "PUT", &path(2, 2), &[], file(1, 1)).await.0, 204);
    for odd in [vec![], vec![1; 5000]] {
        assert_eq!(ask(&r, "PUT", &path(2, 3), &[], odd).await.0, 400);
    }

    // Even on a full server, a file without what was forgotten can take the place of one that has it.
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), None, 16 * 4096, 80 * 4096);
    let room = async |place| {
        let (_, headers, _) = ask(&r, "GET", &format!("/v1/{place:032x}"), &[], vec![]).await;
        headers["wax-room"].to_str().unwrap().to_owned()
    };
    assert_eq!(room(1).await, format!("{} {}", 16 * 4096, 18 * 4096));
    assert_eq!(ask(&r, "PUT", &path(1, 1), &[], file(1, 15)).await.0, 204);
    assert_eq!(room(1).await, format!("{} {}", 4096, 3 * 4096));
    assert_eq!(ask(&r, "PUT", &path(1, 2), &[], file(1, 2)).await.0, 507);
    assert_eq!(ask(&r, "PUT", &path(1, 2), &[("wax-replaces", "1")], file(1, 2)).await.0, 204);
    assert_eq!(ask(&r, "PUT", &path(1, 3), &[("wax-replaces", "1")], file(1, 2)).await.0, 507);
    assert_eq!(room(1).await, format!("0 {}", 4096));
    assert_eq!(room(2).await, format!("{} {}", 16 * 4096, 18 * 4096));
}

/// Says something to a real server, and returns what comes until the server hangs up.
async fn say(to: std::net::SocketAddr, what: &[u8]) -> String {
    let mut c = tokio::net::TcpStream::connect(to).await.unwrap();
    let mut left = what;
    while !left.is_empty() {
        match c.write(left).await {
            Ok(n) => left = &left[n..],
            // A small Mac runs out of buffers (ENOBUFS) if much is on its way at once, but soon has some again.
            Err(e) if e.raw_os_error() == Some(55) && cfg!(target_vendor = "apple") => {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            Err(e) => panic!("{e}"),
        }
    }
    let mut all = Vec::new();
    let _ = c.read_to_end(&mut all).await;
    String::from_utf8_lossy(&all).into_owned()
}

/// Time goes by itself as soon as everybody waits.
#[tokio::test(start_paused = true)]
async fn strangers_get_neither_all_memory_nor_all_connections() {
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let to = listener.local_addr().unwrap();
    let settings =
        Settings { database: dir.path().join("server.db"), key: None, most_each: 500 * MB, most: 500 * MB };
    let (end, ended) = tokio::sync::oneshot::channel::<()>();
    let server = tokio::spawn(async move {
        serve(listener, settings, async { ended.await.unwrap() }).await.map_err(|e| e.to_string())
    });

    // Those who say nothing, or not all of it, have to go.
    let now = tokio::time::Instant::now();
    assert_eq!(say(to, b"").await, "");
    assert_eq!(say(to, b"GET / HTTP/1.1\r\nhost: a").await, "");
    let size = 128 << 20;
    let head = |n: u32, more: &str| {
        let (path, token) = (format!("{PLACE}/log/{n:032x}.wax"), "a".repeat(64));
        format!("PUT {path} HTTP/1.1\r\nhost: a\r\nauthorization: Bearer {token}\r\n{more}\r\n")
    };
    assert!(say(to, head(1, "").as_bytes()).await.starts_with("HTTP/1.1 411"));
    let large = head(1, &format!("content-length: {size}\r\n"));
    // There may be thousands of these at once, because what never came takes no room.
    let many: Vec<_> = (0..20)
        .map(|_| {
            tokio::spawn({
                let l = large.clone();
                async move { say(to, l.as_bytes()).await }
            })
        })
        .collect();
    let small = [head(2, "content-length: 4096\r\nconnection: close\r\n").into_bytes(), file(1, 1)].concat();
    assert!(say(to, &small).await.starts_with("HTTP/1.1 204"));
    for one in many {
        let said = one.await.unwrap();
        assert!(said.is_empty() || said.starts_with("HTTP/1.1 408"), "{said}");
    }
    assert!(now.elapsed().as_secs() < 3600);

    // Somebody who still talks does not keep the server from ending.
    let mut c = tokio::net::TcpStream::connect(to).await.unwrap();
    c.write_all(large.as_bytes()).await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    let now = tokio::time::Instant::now();
    end.send(()).unwrap();
    server.await.unwrap().unwrap();
    assert!(now.elapsed().as_secs() <= 10);
}

/// Together they are more than what the server had memory for once, and then each waited for the others.
#[tokio::test(flavor = "multi_thread")]
async fn many_large_files_arrive_at_once() {
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let to = listener.local_addr().unwrap();
    let settings =
        Settings { database: dir.path().join("server.db"), key: None, most_each: 500 * MB, most: 4000 * MB };
    tokio::spawn(async move {
        serve(listener, settings, std::future::pending()).await.map_err(|e| e.to_string())
    });
    let large = std::sync::Arc::new(file(1, 24 << 8));
    let (token, size) = ("a".repeat(64), large.len());
    let ask = |how: &str, place: u32, more: &str| {
        let head = format!("{how} /v1/{place:032x}{NAME} HTTP/1.1\r\nhost: a\r\nconnection: close\r\n");
        format!("{head}authorization: Bearer {token}\r\n{more}\r\n").into_bytes()
    };
    let puts: Vec<_> = (0..14)
        .map(|place| (ask("PUT", place, &format!("content-length: {size}\r\n")), large.clone()))
        .map(|(head, large)| tokio::spawn(async move { say(to, &[&head, &large[..]].concat()).await }))
        .collect();
    for one in puts {
        let said = one.await.unwrap();
        assert!(said.starts_with("HTTP/1.1 204"), "{said}");
    }
    let said = say(to, &ask("GET", 13, "")).await;
    assert!(said.starts_with("HTTP/1.1 200") && said.as_bytes().ends_with(&large));
}

/// The number of files has a limit as well, and does not keep anybody from forgetting either.
#[tokio::test]
async fn a_store_with_very_many_files_can_still_replace_some() {
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), None, 100 * MB, 100 * MB);
    let path = |n: u32| format!("{PLACE}/log/{n:032x}.wax");
    assert_eq!(ask(&r, "PUT", &path(0), &[], file(1, 1)).await.0, 204);
    let db = rusqlite::Connection::open(dir.path().join("server.db")).unwrap();
    let many = "WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 1999)
                INSERT INTO file (place, name, mark, size) SELECT substr(?, 5), 'log/x' || i, '', 0 FROM n";
    db.execute(many, [PLACE]).unwrap();
    assert_eq!(ask(&r, "PUT", &path(1), &[], file(1, 1)).await.0, 507);
    assert_eq!(ask(&r, "PUT", &path(1), &[("wax-replaces", "1")], file(1, 1)).await.0, 204);
    assert_eq!(ask(&r, "DELETE", &path(0), &[], vec![]).await.0, 204);
}

/// Whoever reads very slowly gets in nobody's way, and has to go at last.
#[tokio::test(start_paused = true)]
async fn slow_readers_have_to_go() {
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), None, 500 * MB, 500 * MB);
    let large = file(1, 24 << 8);
    assert_eq!(ask(&r, "PUT", &format!("{PLACE}{NAME}"), &[], large.clone()).await.0, 204);
    drop(r);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let to = listener.local_addr().unwrap();
    let settings =
        Settings { database: dir.path().join("server.db"), key: None, most_each: 500 * MB, most: 500 * MB };
    tokio::spawn(async move {
        serve(listener, settings, std::future::pending()).await.map_err(|e| e.to_string())
    });
    let head = |how: &str, name: &str, more: &str| {
        let token = "a".repeat(64);
        let head = format!("{how} {PLACE}{name} HTTP/1.1\r\nhost: a\r\nauthorization: Bearer {token}\r\n");
        format!("{head}{more}\r\n").into_bytes()
    };
    let mut many = Vec::new();
    for _ in 0..30 {
        let mut c = tokio::net::TcpStream::connect(to).await.unwrap();
        c.write_all(&head("GET", NAME, "")).await.unwrap();
        c.read_exact(&mut [0; 4096]).await.unwrap();
        many.push(c);
    }
    let small = head("PUT", &NAME.replace("5b.", "5c."), "content-length: 4096\r\nconnection: close\r\n");
    assert!(say(to, &[small, file(2, 1)].concat()).await.starts_with("HTTP/1.1 204"));
    let mut one = many.pop().unwrap();
    let (now, mut got) = (tokio::time::Instant::now(), 4096);
    while let Ok(n @ 1..) = one.read(&mut [0; 4096]).await {
        got += n;
        tokio::time::sleep(std::time::Duration::from_secs(10)).await;
        assert!(now.elapsed().as_secs() < 100_000);
    }
    assert!(got < large.len() / 2, "{got}");
}

#[test]
fn a_key_that_nobody_could_send_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    for key in ["", "two words", "schlüssel", "a\nb", "50%25"] {
        let settings =
            Settings { database: dir.path().join("a.db"), key: Some(key.into()), most_each: MB, most: MB };
        assert!(router(settings).is_err(), "{key}");
    }
}

#[tokio::test]
async fn web_pages_may_ask() {
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), None, MB, MB);
    let asks = [
        ("origin", "https://example.com"),
        ("access-control-request-method", "PUT"),
        ("access-control-request-headers", "authorization,wax-was"),
    ];
    let (status, headers, _) = ask(&r, "OPTIONS", &format!("{PLACE}{NAME}"), &asks, vec![]).await;
    assert_eq!((status, headers["access-control-allow-origin"].to_str().unwrap()), (StatusCode::OK, "*"));
    let (_, headers, _) = ask(&r, "GET", PLACE, &asks[..1], vec![]).await;
    assert_eq!(headers["access-control-expose-headers"], "etag,wax-room");
}
