use crate::*;
use std::{
    collections::{BTreeMap, BTreeSet},
    io::{BufRead, BufReader},
    process::{Command, Stdio},
    time::Instant,
};
use wax_core::{
    checksum,
    code::Code,
    index::{Asked, Filter, Gone, Limits, Part, Question, search},
    segment::{Aligned, Passage, Segment},
};

const CODES: Codes = Codes { version: 1, model: 77, vocabulary: 5000 };

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        checksum(&self.0.to_le_bytes())
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

fn word(w: &str) -> (u16, Code) {
    let h = checksum(w.as_bytes());
    ((h % 5000) as u16, std::array::from_fn(|i| checksum(&(h + i as u64).to_le_bytes())))
}
/// Stands in for the model: a passage for every five words, with codes that depend on the words.
fn read(text: &str) -> Vec<Ready> {
    let words: Vec<&str> = text.split_whitespace().collect();
    let one = |(i, w): (usize, &[&str])| {
        let (pieces, codes): (Vec<u16>, Vec<Code>) = w.iter().map(|w| word(w)).unzip();
        Ready { start: i as u32, end: i as u32 + 1, vector: codes[0], pieces, codes }
    };
    words.chunks(5).enumerate().map(one).collect()
}
fn read_all(s: &Store) -> Result<()> {
    loop {
        let todo = s.todo(2000)?;
        if todo.is_empty() {
            return Ok(());
        }
        s.done(&todo.iter().map(|t| (t.seq, read(&t.text))).collect::<Vec<_>>())?;
    }
}
fn settle(s: &Store) {
    read_all(s).unwrap();
    while s.tidy().unwrap() {}
}
fn said(text: impl Into<String>) -> New {
    New { text: text.into(), ..New::default() }
}
fn open(folder: &Path) -> Store {
    Store::open(folder, CODES).unwrap()
}
fn question(text: &str) -> Question {
    let mut q = Question { whole: vec![0.0; 384], ..Question::default() };
    for w in text.split_whitespace() {
        let (id, code) = word(w);
        q.pieces.push(id);
        let v = (0..384).map(|i| if code[i / 64] >> (i % 64) & 1 == 1 { 0.05 } else { -0.05 });
        q.words.extend(v);
    }
    q.whole.copy_from_slice(&q.words[..384]);
    q
}
fn find(parts: &[Part], text: &str) -> Vec<(u64, f32)> {
    let asked = Asked::new(parts, &question(text)).unwrap();
    let found = search(parts, &asked, &Filter::default(), Limits::default());
    found.iter().map(|f| (f.entry, f.score)).collect()
}
/// What a search has to give, from an index made in one go from the log alone.
fn find_in_log(s: &Store, text: &str) -> Vec<(u64, f32)> {
    let mut all = s.list(Page { most: usize::MAX >> 1, ..Page::default() }).unwrap();
    all.reverse();
    let ready: Vec<(u64, Ready)> =
        all.iter().flat_map(|e| read(e.text.as_ref().unwrap()).into_iter().map(|r| (e.seq, r))).collect();
    let passages: Vec<Passage> = ready
        .iter()
        .map(|(entry, r)| Passage {
            entry: *entry,
            start: r.start,
            end: r.end,
            shelf: 0,
            at: 0,
            vector: r.vector,
            pieces: &r.pieces,
            codes: &r.codes,
        })
        .collect();
    let data = Segment::build(&passages, CODES.vocabulary, CODES.model);
    let segment = Segment::open(Arc::new(Aligned::new(&data))).unwrap();
    find(&[Part { segment: &segment, gone: &Gone::default() }], text)
}
use std::sync::Arc;

/// Every file of the store, read into one place.
fn on_disk(folder: &Path) -> Vec<u8> {
    let mut all = Vec::new();
    for f in std::fs::read_dir(folder).unwrap() {
        let p = f.unwrap().path();
        all.extend(if p.is_dir() { on_disk(&p) } else { std::fs::read(p).unwrap() });
    }
    all
}
fn holds(all: &[u8], what: &[u8]) -> bool {
    all.windows(what.len()).any(|w| w == what)
}

#[test]
fn saving_correcting_and_forgetting() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let mut first = said("my dog is called Rex");
    first.space = "home".into();
    first.key = Some("a".into());
    first.meta = Some("{\"from\":1}".into());
    first.at = Some(5);
    let ids = s.save(&[first.clone(), said("the sky is blue"), first.clone()]).unwrap();
    assert_eq!((ids.len(), ids[0]), (3, ids[2]), "one key is saved once");
    assert_eq!(s.save(&[first.clone()]).unwrap()[0], ids[0]);
    assert_eq!(ids[0].to_string().parse::<Id>().unwrap(), ids[0]);

    let new = s.correct(ids[0], "my dog is called Max", Who::Agent).unwrap();
    let e = s.entry(new).unwrap().unwrap();
    assert_eq!((e.space.as_str(), e.who, e.replaces, e.current), ("home", Who::Agent, Some(ids[0]), true));
    assert!(matches!(s.correct(ids[0], "x", Who::User), Err(Error::NotFound(_))), "it is already replaced");
    let again = s.correct(new, "my dog is called Moss", Who::User).unwrap();
    for id in [ids[0], new, again] {
        assert_eq!(s.history(id).unwrap().iter().map(|e| e.id).collect::<Vec<_>>(), [ids[0], new, again]);
    }
    settle(&s);
    assert_eq!(find(&s.view().unwrap().parts(), "called"), find_in_log(&s, "called"));
    assert_eq!(s.spaces().unwrap(), [("".into(), 1), ("home".into(), 1)]);

    let gone = s.forget(&[again, new]).unwrap();
    assert_eq!((gone.ids, gone.complete), (vec![again, new, ids[0]], true));
    assert!(s.forget(&[again]).unwrap().ids.is_empty(), "forgetting twice is fine");
    let never = "00000000-0000-7000-8000-000000000000".parse().unwrap();
    assert!(matches!(s.forget(&[ids[1], never]), Err(Error::NotFound(_))));
    assert!(s.entry(ids[1]).unwrap().unwrap().current, "all or nothing");
    let e = s.entry(ids[0]).unwrap().unwrap();
    assert_eq!((e.text, e.meta, e.current), (None, None, false));
    assert_eq!(s.save(&[first]).unwrap()[0], ids[0], "importing again does not bring it back");
    assert_eq!(s.stats().unwrap().current, 1);
    assert!(s.save(&[said("fine"), said(" \n")]).is_err());
    assert_eq!(s.stats().unwrap().current, 1, "all or nothing");
}

#[test]
fn forgotten_text_is_nowhere_on_disk() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let other = open(dir.path());
    let secret = "swordfish zanzibar quicksilver marmalade";
    let codes: Vec<u8> = word("quicksilver").1.iter().flat_map(|w| w.to_le_bytes()).collect();
    // Found in the queue, in the pending rows and in a segment, in turn.
    for stage in 0..3 {
        for i in 0..40 {
            s.save(&[said(format!("filler number {i} of stage {stage}"))]).unwrap();
        }
        let id = s.save(&[said(secret)]).unwrap()[0];
        match stage {
            0 => {}
            1 => read_all(&s).unwrap(),
            _ => settle(&s),
        }
        other.view().unwrap();
        assert!(holds(&on_disk(dir.path()), b"zanzibar"));
        assert_eq!(holds(&on_disk(dir.path()), &codes), stage > 0);
        assert!(s.forget(&[id]).unwrap().complete);
        let all = on_disk(dir.path());
        assert!(!holds(&all, b"zanzibar") && !holds(&all, &codes), "stage {stage}");
        settle(&s);
        assert!(!holds(&on_disk(dir.path()), &codes));
        assert_eq!(find(&other.view().unwrap().parts(), "zanzibar"), find_in_log(&s, "zanzibar"));
    }
}

/// Two handles on one store, as two programs would have, do everything there is to do in a random
/// order. A search must always find exactly what one over the bare log would.
#[test]
fn the_index_always_agrees_with_the_log() {
    for seed in 0..12 {
        let mut r = Rng(seed);
        let dir = tempfile::tempdir().unwrap();
        let stores = [open(dir.path()), open(dir.path())];
        let mut live: Vec<Id> = Vec::new();
        let mut merged = false;
        for step in 0..400 {
            let s = &stores[r.below(2)];
            let mut text = || {
                let n = 1 + r.below(12);
                (0..n).map(|_| format!("w{}", r.below(8) * r.below(30))).collect::<Vec<_>>().join(" ")
            };
            let texts: Vec<New> = (0..4).map(|_| said(text())).collect();
            match r.below(100) {
                0..45 => live.extend(s.save(&texts[..1 + r.below(4)]).unwrap()),
                45..52 if !live.is_empty() => {
                    let i = r.below(live.len());
                    live[i] = s.correct(live[i], &texts[0].text, Who::User).unwrap();
                }
                52..60 if !live.is_empty() => {
                    let id = live.swap_remove(r.below(live.len()));
                    assert!(s.forget(&[id]).unwrap().complete);
                }
                60..80 => {
                    // The other program may read the same ones, or read later ones first.
                    let mut todo = s.todo(1 + r.below(300)).unwrap();
                    if r.below(3) == 0 {
                        todo.drain(..todo.len() / 2);
                    }
                    s.done(&todo.iter().map(|t| (t.seq, read(&t.text))).collect::<Vec<_>>()).unwrap();
                }
                80..97 => merged |= s.tidy().unwrap(),
                _ => {
                    // Something damages a file.
                    let files: Vec<_> = std::fs::read_dir(dir.path().join("index"))
                        .unwrap()
                        .map(|f| f.unwrap().path())
                        .collect();
                    if !files.is_empty() {
                        let f = &files[r.below(files.len())];
                        let mut data = std::fs::read(f).unwrap();
                        std::fs::remove_file(f).unwrap();
                        if r.below(2) == 0 {
                            let i = r.below(data.len());
                            data[i] ^= 4;
                            std::fs::write(f, data).unwrap();
                        }
                        s.check().unwrap();
                    }
                }
            }
            if step % 20 == 19 {
                for s in &stores {
                    read_all(s).unwrap();
                    let q = format!("w{} w{} w0", r.below(30), r.below(100));
                    assert_eq!(
                        find(&s.view().unwrap().parts(), &q),
                        find_in_log(s, &q),
                        "seed {seed} step {step}"
                    );
                }
            }
        }
        settle(&stores[0]);
        assert!(merged);
        let (view, stats) = (stores[1].view().unwrap(), stores[1].stats().unwrap());
        assert!(view.segments.windows(2).all(|w| w[0].last < w[1].first));
        assert_eq!(stats.segments as usize, view.segments.len());
        assert_eq!(
            std::fs::read_dir(dir.path().join("index")).unwrap().count(),
            view.segments.len(),
            "no files left"
        );
        assert_eq!(stats.current as usize, live.len());
    }
}

#[test]
fn many_segments_become_few() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    for i in 0..2000 {
        s.save(&[said(format!("number {i} is w{} and that is all there is to it", i % 50))]).unwrap();
        if i % 7 == 0 {
            settle(&s);
        }
    }
    settle(&s);
    let sizes: Vec<usize> = s.view().unwrap().segments.iter().map(|s| s.segment.len()).collect();
    assert!(sizes.len() < 30, "{sizes:?}");
    assert_eq!(find(&s.view().unwrap().parts(), "w7 number"), find_in_log(&s, "w7 number"));
}

#[test]
fn a_new_model_makes_the_index_again() {
    let dir = tempfile::tempdir().unwrap();
    let old = open(dir.path());
    let all: Vec<New> = (0..100).map(|i| said(format!("thing {i} was here"))).collect();
    old.save(&all).unwrap();
    settle(&old);
    old.save(&all[..3]).unwrap();
    read_all(&old).unwrap();
    let new = Store::open(dir.path(), Codes { version: 2, ..CODES }).unwrap();
    assert_eq!((new.stats().unwrap().unread, new.view().unwrap().passages()), (103, 0));
    assert!(matches!(old.view(), Err(Error::Changed)));
    assert!(matches!(old.done(&[(1, vec![])]), Err(Error::Changed)));
    assert!(matches!(Store::open(dir.path(), CODES), Err(Error::Newer)));
    settle(&new);
    assert_eq!(find(&new.view().unwrap().parts(), "thing"), find_in_log(&new, "thing"));
}

#[test]
fn what_is_not_a_store_is_left_alone() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("file");
    std::fs::write(&file, "hello").unwrap();
    assert!(matches!(Store::open(&file, CODES), Err(Error::NotAStore(_))));
    let odd = dir.path().join("odd");
    std::fs::create_dir(&odd).unwrap();
    std::fs::write(odd.join("log.db"), "this is not a database, it is only a text file").unwrap();
    assert!(matches!(Store::open(&odd, CODES), Err(Error::NotAStore(_))));
    assert!(std::fs::read(odd.join("log.db")).unwrap().starts_with(b"this is"));
    let other = dir.path().join("other");
    std::fs::create_dir(&other).unwrap();
    rusqlite::Connection::open(other.join("log.db"))
        .unwrap()
        .execute_batch("CREATE TABLE notes (a)")
        .unwrap();
    assert!(matches!(Store::open(&other, CODES), Err(Error::NotAStore(_))));
}

/// Not a test of its own: the program that the next two tests start and kill.
#[test]
fn child() {
    let Some(folder) = std::env::var_os("WAX_TEST_CHILD") else { return };
    let s = open(Path::new(&folder));
    let name = std::process::id();
    let mut r = Rng(name as u64);
    let mut mine = Vec::new();
    for i in 0.. {
        let text = format!("child {name} item {i} w{}", r.below(40));
        let id = s.save(&[said(text.clone())]).unwrap()[0];
        println!("saved {id} {text}");
        mine.push(id);
        if r.below(6) == 0 {
            let id = mine.swap_remove(r.below(mine.len()));
            println!("forgetting {id}");
            assert!(s.forget(&[id]).is_ok());
            println!("forgot {id}");
        }
        if r.below(4) == 0 {
            read_all(&s).unwrap();
            s.tidy().unwrap();
        }
    }
}

struct Told {
    saved: BTreeMap<String, String>,
    forgot: BTreeSet<String>,
    maybe: BTreeSet<String>,
}
/// Runs children on one store, kills them after a moment, and gives back what they said they did.
fn run_and_kill(folder: &Path, children: usize, after: Duration) -> Told {
    let exe = std::env::current_exe().unwrap();
    let started: Vec<_> = (0..children)
        .map(|_| {
            let mut c = Command::new(&exe)
                .args(["--exact", "tests::child", "--nocapture", "--test-threads=1"])
                .env("WAX_TEST_CHILD", folder)
                .stdout(Stdio::piped())
                .stderr(Stdio::inherit())
                .spawn()
                .unwrap();
            let out = c.stdout.take().unwrap();
            (
                c,
                std::thread::spawn(move || {
                    BufReader::new(out).lines().map_while(|l| l.ok()).collect::<Vec<_>>()
                }),
            )
        })
        .collect();
    std::thread::sleep(after);
    let mut told = Told { saved: BTreeMap::new(), forgot: BTreeSet::new(), maybe: BTreeSet::new() };
    for (mut c, lines) in started {
        assert!(c.try_wait().unwrap().is_none(), "the child stopped by itself");
        c.kill().unwrap();
        c.wait().unwrap();
        for l in lines.join().unwrap() {
            // The test runner puts the name of the test in front of the first line.
            let mut w = l.trim_start_matches("test tests::child ... ").splitn(3, ' ');
            match (w.next(), w.next(), w.next()) {
                (Some("saved"), Some(id), Some(text)) if id.len() == 36 => {
                    told.saved.insert(id.into(), text.into());
                }
                (Some("forgetting"), Some(id), _) => _ = told.maybe.insert(id.into()),
                (Some("forgot"), Some(id), _) => _ = told.forgot.insert(id.into()),
                _ => {}
            }
        }
    }
    told
}

#[test]
fn a_kill_at_any_moment_loses_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let (mut r, mut saved) = (Rng(1), 0);
    let end = Instant::now() + Duration::from_secs(20);
    for round in 0..60 {
        if Instant::now() > end {
            break;
        }
        let told = run_and_kill(dir.path(), 1 + round % 3, Duration::from_millis(30 + r.below(250) as u64));
        saved += told.saved.len();
        let s = open(dir.path());
        for (id, text) in &told.saved {
            let e = s.entry(id.parse().unwrap()).unwrap().expect("a confirmed save is there");
            match (told.forgot.contains(id), told.maybe.contains(id)) {
                (true, _) => assert_eq!(e.text, None),
                (_, true) => assert!(e.text.is_none() || e.text.as_ref() == Some(text)),
                _ => assert_eq!(e.text.as_ref(), Some(text)),
            }
        }
        let ok: String = s.reader().db.query_row("PRAGMA integrity_check", [], |r| r.get(0)).unwrap();
        assert_eq!(ok, "ok");
        assert_eq!(s.check().unwrap(), 0, "no index file is damaged by a kill");
        read_all(&s).unwrap();
        assert_eq!(find(&s.view().unwrap().parts(), "item w7"), find_in_log(&s, "item w7"));
        settle(&s);
        for id in &told.forgot {
            assert!(
                !holds(&on_disk(dir.path()), told.saved[id].as_bytes()),
                "a forgotten text is still on disk"
            );
        }
    }
    assert!(saved > 300, "only {saved} saves were tried");
}
