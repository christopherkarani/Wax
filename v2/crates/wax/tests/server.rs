//! Stores that are shared through a real Wax server, and through servers that behave badly.

use std::{
    io::{Read, Write},
    net::{SocketAddr, TcpListener},
    path::Path,
    time::{Duration, Instant},
};
use tempfile::TempDir;
use wax::{Ask, Error, New, Page, Reader, Wax};
use wax_server::{Settings, serve};

const LONG: Duration = Duration::from_secs(20);

struct Server {
    address: String,
    dir: TempDir,
    runtime: tokio::runtime::Runtime,
}
impl Server {
    fn new(key: Option<&str>, most: u64) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let mut server = Self { address: String::new(), dir, runtime };
        server.begin("127.0.0.1:0".parse().unwrap(), key, most);
        server
    }
    fn begin(&mut self, at: SocketAddr, key: Option<&str>, most: u64) {
        let database = self.dir.path().join("server.db");
        let settings = Settings { database, key: key.map(Into::into), most_each: most, most };
        let listener = self.runtime.block_on(tokio::net::TcpListener::bind(at)).unwrap();
        self.address = format!("http://{}", listener.local_addr().unwrap());
        self.runtime.spawn(async move {
            serve(listener, settings, std::future::pending()).await.map_err(|e| e.to_string())
        });
    }
    /// What it has on disk.
    fn bytes(&self) -> Vec<u8> {
        let files = std::fs::read_dir(self.dir.path()).unwrap();
        files.flat_map(|f| std::fs::read(f.unwrap().path()).unwrap()).collect()
    }
}

fn open(dir: &Path, name: &str) -> Wax {
    Wax::open(&dir.join(name), Reader::bundled()).unwrap()
}
fn texts(wax: &Wax) -> Vec<String> {
    let all = wax.list(Page { most: 999, ..Page::default() }).unwrap();
    all.into_iter().rev().map(|e| e.text.unwrap()).collect()
}
fn say(text: &str) -> New {
    New { text: text.into(), ..New::default() }
}
fn sync(wax: &Wax) -> wax::Synced {
    wax.sync(LONG, false).unwrap().expect("there was time enough")
}
fn within(most: Duration, what: impl Fn() -> bool) {
    let begun = Instant::now();
    while !what() {
        assert!(begun.elapsed() < most, "it does not happen");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn two_devices_and_a_server() {
    let mut server = Server::new(None, 100_000_000);
    let dir = tempfile::tempdir().unwrap();
    let (mac, phone) = (open(dir.path(), "mac"), open(dir.path(), "phone"));
    mac.remember(say("The cat is called Miso.")).unwrap();
    let secret = mac.remember(say("The door code is QUARTZ-7731.")).unwrap();
    let sharing = mac.share_on(&server.address, "Mac").unwrap();
    assert_eq!(sharing.address().as_ref(), Some(&server.address));
    assert_eq!(sync(&mac).sent, 2);
    phone.remember(say("The dog is called Bruno.")).unwrap();
    phone.join_on(&format!("{}/", server.address), &sharing.code.to_string(), "Phone").unwrap();
    let done = sync(&phone);
    assert_eq!((done.new, done.sent), (2, 1));
    // A device says that it is there once nobody reads its log at that moment.
    within(LONG, || sync(&mac).devices.len() == 2 && sync(&phone).devices.len() == 2);
    assert_eq!(texts(&mac).len(), 3);
    assert!(phone.recall(&Ask::new("what is the cat called?")).unwrap().hits[0].text().contains("Miso"));
    // Nothing can be read on the server.
    let sealed = server.bytes();
    assert!(sealed.len() > 10_000 && !sealed.windows(6).any(|w| w == b"QUARTZ" || w == b"called"));

    // What is forgotten goes everywhere, and the others say when they have done it.
    mac.forget(&[secret]).unwrap();
    assert_eq!(sync(&mac).devices[1].to_forget, 1);
    assert_eq!(sync(&phone).erased, 1);
    within(LONG, || {
        sync(&phone);
        let done = sync(&mac);
        done.clean && done.devices.iter().all(|d| (d.behind, d.to_forget) == (0, 0))
    });
    assert_eq!(texts(&phone).len(), 2);

    // A store that was closed goes on where it was, and so does a server.
    let at: SocketAddr = server.address.trim_start_matches("http://").parse().unwrap();
    drop(phone);
    server.runtime = tokio::runtime::Runtime::new().unwrap();
    mac.remember(say("The boat is blue.")).unwrap();
    assert!(matches!(mac.sync(LONG, false), Err(Error::Server(..))));
    server.begin(at, None, 100_000_000);
    sync(&mac);
    let phone = open(dir.path(), "phone");
    // By itself this time.
    within(LONG, || texts(&phone).len() == 3);
    phone.remember(say("The sail is white.")).unwrap();
    within(LONG, || texts(&mac).len() == 4);

    phone.stop_sharing().unwrap();
    assert!(phone.sharing().unwrap().is_none() && !dir.path().join("phone/server").exists());
    assert_eq!(sync(&mac).devices.len(), 1);
    // Nobody else needs it.
    mac.stop_sharing().unwrap();
    let code = sharing.code.to_string();
    assert!(matches!(phone.join_on(&server.address, &code, "Phone"), Err(Error::Invalid(_))));
    assert_eq!((texts(&mac).len(), texts(&phone).len()), (4, 4));
}

#[test]
fn a_server_with_a_key_and_little_room() {
    let server = Server::new(Some("open@sesame"), 140_000);
    let dir = tempfile::tempdir().unwrap();
    let (mac, phone) = (open(dir.path(), "mac"), open(dir.path(), "phone"));
    let with = |key: &str| server.address.replace("://", &format!("://{key}@"));
    assert!(matches!(mac.share_on(&server.address, "Mac"), Err(Error::Server(..))));
    assert!(matches!(mac.share_on(&with("sesame"), "Mac"), Err(Error::Server(..))));
    let sharing = mac.share_on(&with("open@sesame"), "Mac").unwrap();
    assert_eq!(sharing.address(), Some(server.address.clone()));
    sync(&mac);
    let code = sharing.code.to_string();
    let wrong = code.replace(&code[..4], if code.starts_with('0') { "1111" } else { "0000" });
    assert!(matches!(phone.join_on(&server.address, &wrong, "Phone"), Err(Error::Invalid(_))));
    // Other devices need no key.
    phone.join_on(&server.address, &code, "Phone").unwrap();
    sync(&phone);

    let long = mac.remember(say(&"a long story ".repeat(7_000))).unwrap();
    sync(&mac);
    mac.remember(say(&"another story ".repeat(7_000))).unwrap();
    let full = mac.sync(LONG, false).unwrap_err().to_string();
    assert!(full.contains("there may not be more"), "{full}");
    // Forgetting makes room, also where there is none for the word of it.
    mac.forget(&[long]).unwrap();
    sync(&mac);
    sync(&phone);
    assert_eq!(texts(&phone).len(), 1);
    assert!(texts(&phone)[0].starts_with("another"));
}

fn join(wax: &Wax, server: &Server, code: &str) {
    wax.join_on(&server.address, code, "another").unwrap();
}
/// Whether a server still has something under a code.
fn has(server: &Server, code: &str) -> bool {
    let dir = tempfile::tempdir().unwrap();
    match open(dir.path(), "a").join_on(&server.address, code, "a") {
        Ok(_) => true,
        Err(Error::Invalid(_)) => false,
        Err(e) => panic!("{e}"),
    }
}

/// Such as if somebody puts back only the log from a backup.
#[test]
fn files_that_are_lost_here_come_back_from_the_server() {
    let server = Server::new(None, 100_000_000);
    let dir = tempfile::tempdir().unwrap();
    let mac = open(dir.path(), "mac");
    for i in 0..5 {
        mac.remember(say(&format!("The boat number {i} is blue."))).unwrap();
    }
    let code = mac.share_on(&server.address, "Mac").unwrap().code.to_string();
    sync(&mac);
    let phone = open(dir.path(), "phone");
    join(&phone, &server, &code);
    phone.remember(say("The sail is white.")).unwrap();
    sync(&phone);
    // The other one is gone for good, so only the server has what it said.
    drop(phone);
    std::fs::remove_dir_all(dir.path().join("mac/server")).unwrap();
    sync(&mac);
    assert_eq!(texts(&mac).len(), 6);
    drop(mac);
    // A folder that has moved, too.
    std::fs::remove_dir_all(dir.path().join("mac/server/log")).unwrap();
    std::fs::rename(dir.path().join("mac"), dir.path().join("moved")).unwrap();
    let mac = open(dir.path(), "moved");
    mac.remember(say("The mast is red.")).unwrap();
    sync(&mac);
    let other = open(dir.path(), "other");
    join(&other, &server, &code);
    sync(&other);
    assert_eq!(texts(&other).len(), 7);
    assert!(!dir.path().join("mac").exists());
}

#[test]
fn one_leaves_at_the_moment_another_joins() {
    let server = Server::new(None, 100_000_000);
    let dir = tempfile::tempdir().unwrap();
    let mut from = open(dir.path(), "0");
    from.remember_all(&(0..25).map(|i| say(&format!("The boat number {i} is blue."))).collect::<Vec<_>>())
        .unwrap();
    let mut code = from.share_on(&server.address, "0").unwrap().code.to_string();
    sync(&from);
    for i in 1..4 {
        // The new one has nothing of it yet, and has said so to nobody but the server.
        let to = open(dir.path(), &i.to_string());
        join(&to, &server, &code);
        assert!(from.stop_sharing().unwrap());
        sync(&to);
        assert_eq!(texts(&to).len(), 25);
        assert_eq!(to.devices().unwrap().len(), 1);
        code = to.sharing().unwrap().unwrap().code.to_string();
        from = to;
    }
    assert!(from.stop_sharing().unwrap());
    assert!(!has(&server, &code));
}

#[test]
fn nothing_stays_on_a_server_that_nobody_shares_through() {
    let mut server = Server::new(None, 100_000_000);
    let dir = tempfile::tempdir().unwrap();
    let mac = open(dir.path(), "mac");
    let share = |i: usize| {
        let long = format!("The story number {i} is long. ").repeat(20_000);
        mac.remember_all(&(0..8).map(|n| say(&format!("{n} {long}"))).collect::<Vec<_>>()).unwrap();
        mac.share_on(&server.address, "Mac").unwrap().code.to_string()
    };
    // While something is on its way there.
    for i in 0..4 {
        let code = share(i);
        std::thread::scope(|s| {
            s.spawn(|| mac.sync(LONG, false));
            std::thread::sleep(Duration::from_millis(40 * i as u64));
            assert!(mac.stop_sharing().unwrap());
        });
        assert!(!dir.path().join("mac/server").exists());
        std::thread::sleep(Duration::from_millis(300));
        assert!(!has(&server, &code));
    }
    // While the server is out of reach.
    let code = share(9);
    sync(&mac);
    let at: SocketAddr = server.address.trim_start_matches("http://").parse().unwrap();
    server.runtime = tokio::runtime::Runtime::new().unwrap();
    assert!(!mac.stop_sharing().unwrap());
    assert!(mac.sharing().unwrap().is_none());
    drop(mac);
    server.begin(at, None, 100_000_000);
    assert!(has(&server, &code));
    // The one that asked is a device now, but nobody will ever hear of it again.
    let _mac = open(dir.path(), "mac");
    let left = |_: ()| {
        rusqlite::Connection::open(dir.path().join("mac/log.db"))
            .unwrap()
            .query_row("SELECT count(*) FROM server_left", [], |r| r.get::<_, u64>(0))
            .unwrap()
    };
    within(LONG, || left(()) == 0);
}

/// Something that never fits does not keep what is forgotten on the server.
/// One that is gone for good does not keep another from hearing it.
#[test]
fn a_dead_server_is_in_nobodys_way() {
    let (alive, dir) = (Server::new(None, 100_000_000), tempfile::tempdir().unwrap());
    // Which of them is asked first depends on the code.
    std::thread::scope(|s| {
        for i in 0..6 {
            let (alive, dir) = (&alive, dir.path());
            s.spawn(move || {
                let wax = open(dir, &format!("{i}"));
                let dead = Server::new(None, 100_000_000);
                wax.share_on(&dead.address, "a").unwrap();
                drop(dead);
                assert!(!wax.stop_sharing().unwrap());
                let code = wax.share_on(&alive.address, "a").unwrap().code.to_string();
                sync(&wax);
                // Each has files there until it says goodbye.
                assert!(!wax.stop_sharing().unwrap() && !has(alive, &code));
            });
        }
    });
}

#[test]
fn a_full_server_still_forgets() {
    let server = Server::new(None, 200_000);
    let dir = tempfile::tempdir().unwrap();
    let (mac, phone) = (open(dir.path(), "mac"), open(dir.path(), "phone"));
    let secret = mac.remember(say("The door code is QUARTZ-7731.")).unwrap();
    mac.remember(say("The cat is called Miso.")).unwrap();
    let code = mac.share_on(&server.address, "Mac").unwrap().code.to_string();
    sync(&mac);
    join(&phone, &server, &code);
    sync(&phone);
    mac.remember(say(&"a very long story ".repeat(20_000))).unwrap();
    mac.sync(LONG, false).unwrap_err();
    mac.forget(&[secret]).unwrap();
    let full = mac.sync(LONG, false).unwrap_err().to_string();
    assert!(full.contains("there may not be more"), "{full}");
    sync(&phone);
    assert_eq!(texts(&phone), ["The cat is called Miso."]);
}

/// Answers every request with this, or never.
fn odd_server(answer: Option<&'static str>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = format!("http://{}", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            std::thread::spawn(move || {
                let mut stream = stream.unwrap();
                let _ = stream.read(&mut [0; 4096]);
                match answer {
                    Some(answer) => drop(stream.write_all(answer.as_bytes())),
                    None => std::thread::sleep(Duration::from_secs(60)),
                }
            });
        }
    });
    address
}

#[test]
fn other_servers() {
    let dir = tempfile::tempdir().unwrap();
    let wax = open(dir.path(), "a");
    let why = |address: &str| wax.share_on(address, "a").unwrap_err().to_string();
    let page = "HTTP/1.1 200 OK\r\ncontent-length: 6\r\nconnection: close\r\n\r\n<html>";
    assert!(why(&odd_server(Some(page))).contains("there is no Wax server"));
    let gone = "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n";
    assert!(why(&odd_server(Some(gone))).contains("there is no Wax server"));
    let away = "HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1:1/\r\ncontent-length: 0\r\nconnection: close\r\n\r\n";
    why(&odd_server(Some(away)));
    why("http://127.0.0.1:1");
    assert!(why("http://example.com").contains("https://"));
    assert!(wax.sharing().unwrap().is_none());
}

#[test]
fn nobody_waits_for_a_server_that_does_not_answer() {
    let server = Server::new(None, 100_000_000);
    let dir = tempfile::tempdir().unwrap();
    let wax = open(dir.path(), "a");
    wax.share_on(&server.address, "a").unwrap();
    sync(&wax);
    drop(wax);
    let db = rusqlite::Connection::open(dir.path().join("a/log.db")).unwrap();
    db.execute("UPDATE shared SET server = ?", [odd_server(None)]).unwrap();
    db.close().unwrap();

    let wax = open(dir.path(), "a");
    // By now it asks the server by itself.
    std::thread::sleep(Duration::from_secs(4));
    let quick = |what: &dyn Fn()| {
        let begun = Instant::now();
        what();
        assert!(begun.elapsed() < Duration::from_secs(1), "{:?}", begun.elapsed());
    };
    quick(&|| assert_eq!(wax.remember_all(&[say("The cat is called Miso.")]).unwrap().new, 1));
    quick(&|| assert_eq!(wax.recall(&Ask::new("cat")).unwrap().hits.len(), 1));
    quick(&|| assert!(wax.sync(Duration::from_millis(300), false).unwrap().is_none()));
    quick(&|| assert!(wax.pause()));
    wax.resume();
    std::thread::sleep(Duration::from_millis(300));
    let begun = Instant::now();
    drop(wax);
    assert!(begun.elapsed() < Duration::from_secs(1), "{:?}", begun.elapsed());
}
