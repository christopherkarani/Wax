use axum::{
    Router,
    body::{Body, to_bytes},
    http::{HeaderMap, Request, StatusCode},
};
use std::{fs, path::Path};
use tower::ServiceExt;
use wax_server::{Settings, router};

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
async fn only_whoever_has_the_token_gets_in() {
    let dir = tempfile::tempdir().unwrap();
    let r = at(dir.path(), Some("open sesame"), 100 * MB, 100 * MB);
    let path = &format!("{PLACE}{NAME}");
    let key = ("wax-key", "open sesame");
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
    assert_eq!(headers["access-control-expose-headers"], "etag");
}
