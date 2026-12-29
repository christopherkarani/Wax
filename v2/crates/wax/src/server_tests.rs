//! What can only go wrong at one moment, which these choose. Everything else about servers is in `tests/server.rs`.

use crate::{
    Code, New, Page, Reader, Wax,
    net::now,
    server::{Client, Listed, run_errands},
};
use std::{cell::Cell, path::Path, sync::Mutex, time::Duration};
use wax_server::{Settings, serve};
use wax_store::{Server, Store};

const LONG: Duration = Duration::from_secs(20);

fn begin(dir: &Path, on: &tokio::runtime::Runtime) -> String {
    let most = 100_000_000;
    let settings = Settings { database: dir.join("server.db"), key: None, most_each: most, most };
    let listener = on.block_on(tokio::net::TcpListener::bind("127.0.0.1:0")).unwrap();
    let address = format!("http://{}", listener.local_addr().unwrap());
    on.spawn(
        async move { serve(listener, settings, std::future::pending()).await.map_err(|e| e.to_string()) },
    );
    address
}
fn say(text: &str) -> New {
    New { text: text.into(), ..New::default() }
}
fn files(client: &Client) -> Vec<String> {
    match now(client.list(None)).unwrap() {
        Listed::Now { files, .. } => files.into_keys().collect(),
        _ => Vec::new(),
    }
}
/// A store that is shared through a server, without a thread that shares by itself.
fn store_on(client: &Client, code: &Code, folder: &Path) -> Store {
    let store = Store::open(folder, Reader::bundled().codes()).unwrap();
    let (file, what) = store.introduce(code, "a").unwrap();
    now(client.put(&file, None, false, what)).unwrap();
    store.share_on(&client.server.address, code.clone(), "a").unwrap();
    store
}

#[test]
fn another_program_replaces_a_file_that_is_about_to_go_to_the_server() {
    let (at, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let address = begin(at.path(), &runtime);
    let code = Code::new();
    let client = Client { server: Server::new(&address, &code).unwrap(), go: &|| true };
    let store = store_on(&client, &code, &dir.path().join("a"));
    let ids = store.save(&[say("keep"), say("one"), say("two")]).unwrap().ids;
    let share = |s: &Store| {
        s.sync(&|| true).unwrap().unwrap();
        now(run_errands(s, &Mutex::default(), &|| true)).unwrap().unwrap();
    };
    (0..3).for_each(|_| share(&store));
    store.forget(&[ids[1]]).unwrap();
    store.sync(&|| true).unwrap().unwrap();
    // One file has gone there, and the other program forgets something before the next one does.
    let is_done = Cell::new(false);
    let go = || {
        let some = files(&client).iter().filter(|f| f.starts_with("log/")).count();
        if some > 1 && !is_done.replace(true) {
            store.forget(&[ids[2]]).unwrap();
            store.sync(&|| true).unwrap().unwrap();
        }
        true
    };
    now(run_errands(&store, &Mutex::default(), &go)).unwrap();
    assert!(is_done.get());
    // Now this device is lost, and a new one gets what the server has.
    drop(store);
    let new = store_on(&client, &code, &dir.path().join("b"));
    (0..2).for_each(|_| share(&new));
    let all = new.list(Page { most: 9, ..Page::default() }).unwrap();
    assert_eq!(all.iter().map(|e| e.text.as_deref().unwrap()).collect::<Vec<_>>(), ["keep"]);
}

/// It would seem to be the last device, and everything there would be deleted.
#[test]
fn nobody_says_goodbye_for_a_device_that_comes_back() {
    let (at, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let address = begin(at.path(), &runtime);
    let wax = Wax::open(&dir.path().join("a"), Reader::bundled()).unwrap();
    let code = wax.share_on(&address, "a").unwrap().code;
    wax.sync(LONG, false).unwrap();
    let client = Client { server: Server::new(&address, &code).unwrap(), go: &|| true };
    let store = wax.shared.store().unwrap();
    // The server has not heard of it yet.
    store.stop_sharing().unwrap();
    let left = store.comes_back(&client.server).unwrap().expect("nobody is at it").expect("it is to hear");
    assert!(wax.tell_servers(LONG).unwrap() && !files(&client).is_empty());
    // But if the device did not get there, it still does.
    store.still_leaves(&left).unwrap();
    assert!(wax.tell_servers(LONG).unwrap() && files(&client).is_empty());
}
