use crate::*;
use std::{
    collections::{BTreeMap, BTreeSet},
    io::{BufRead, BufReader},
    ops::Range,
    process::{Command, Stdio},
    time::{Duration, Instant},
};
use wax_core::{
    checksum,
    code::Code,
    index::{Asked, Filter, Gone, Limits, Part, Question, search},
    segment::{Aligned, Passage, Segment},
};

pub(crate) const CODES: Codes = Codes { version: 1, model: 77, vocabulary: 5000 };

pub(crate) struct Rng(pub u64);
impl Rng {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        checksum(&self.0.to_le_bytes())
    }
    pub fn below(&mut self, n: usize) -> usize {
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
        // As if every third said nothing new.
        let coded: Vec<u16> = (0..w.len() as u16).filter(|i| i % 3 != 2).collect();
        let vector = codes[0];
        let codes = coded.iter().map(|&i| codes[i as usize]).collect();
        Ready { start: i as u32, end: i as u32 + 1, vector, pieces, coded, codes }
    };
    words.chunks(5).enumerate().map(one).collect()
}
/// What the model makes of the next passages of an entry, `most` of them.
fn read_on(t: &Todo, most: usize) -> Read {
    let mut passages = read(&t.text);
    let to = (t.from + most).min(passages.len());
    let rest = to < passages.len();
    passages.truncate(to);
    Read { seq: t.seq, from: t.from, to, passages: passages.split_off(t.from.min(to)), rest }
}
fn read_all(s: &Store) -> Result<()> {
    loop {
        let todo = s.todo(0..=u64::MAX, 2000, false, |_, _| true)?;
        if todo.is_empty() {
            return Ok(());
        }
        s.done(&todo.iter().map(|t| read_on(t, 1000)).collect::<Vec<_>>(), None)?;
    }
}
pub(crate) fn settle(s: &Store) {
    // Whoever looks first finds out which files are missing.
    s.view().unwrap();
    read_all(s).unwrap();
    while s.tidy().unwrap() {}
}
pub(crate) fn said(text: impl Into<String>) -> New {
    New { text: text.into(), ..New::default() }
}
pub(crate) fn open(folder: &Path) -> Store {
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
    let found = search(parts, &asked, &Filter::default(), Limits::default()).found;
    found.iter().map(|f| (f.entry, f.score)).collect()
}
/// What a search has to give, from an index made in one go from the log alone.
fn find_in_log(s: &Store, text: &str) -> Vec<(u64, f32)> {
    let mut all = s.list(Page { most: usize::MAX >> 1, ..Page::default() }).unwrap();
    all.reverse();
    let ready: Vec<(u64, Ready)> =
        all.iter().flat_map(|e| read(e.text.as_ref().unwrap()).into_iter().map(|r| (e.seq, r))).collect();
    let passages: Vec<Passage> = ready.iter().map(|(entry, r)| r.passage(*entry, 0, 0)).collect();
    let data = Segment::build(&passages, CODES.vocabulary, CODES.model);
    let segment = Segment::open(Arc::new(Aligned::new(&data))).unwrap();
    find(&[Part { segment: &segment, gone: &Gone::default() }], text)
}
/// A search gives what it would give from an index made in one go.
pub(crate) fn same_as_log(s: &Store, text: &str) {
    let (got, want) = (find(&s.view().unwrap().parts(), text), find_in_log(s, text));
    let at = got.iter().zip(&want).position(|(a, b)| a != b).unwrap_or(got.len().min(want.len()));
    let near = |all: &[(u64, f32)]| all[at.saturating_sub(2)..(at + 4).min(all.len())].to_vec();
    let sizes = (got.len(), want.len());
    assert!(got == want, "{text}: {sizes:?} found, differs at {at}: {:?} and {:?}", near(&got), near(&want));
}
use std::sync::Arc;

/// Every file of the store, read into one place.
pub(crate) fn on_disk(folder: &Path) -> Vec<u8> {
    let mut all = Vec::new();
    for f in std::fs::read_dir(folder).unwrap() {
        let p = f.unwrap().path();
        all.extend(if p.is_dir() { on_disk(&p) } else { std::fs::read(p).unwrap() });
    }
    all
}
pub(crate) fn holds(all: &[u8], what: &[u8]) -> bool {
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
    let ids = s.save(&[first.clone(), said("the sky is blue"), first.clone()]).unwrap().ids;
    assert_eq!((ids.len(), ids[0]), (3, ids[2]), "one key is saved once");
    assert_eq!(s.save(&[first.clone()]).unwrap().ids[0], ids[0]);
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
    same_as_log(&s, "called");
    assert_eq!(s.spaces().unwrap(), [("".into(), 1), ("home".into(), 1)]);

    let gone = s.forget(&[new, again]).unwrap();
    assert_eq!((gone.ids, gone.complete), (vec![again, new, ids[0]], true), "every version goes");
    assert!(s.forget(&[again]).unwrap().ids.is_empty(), "forgetting twice is fine");
    let never = "00000000-0000-7000-8000-000000000000".parse().unwrap();
    assert!(matches!(s.forget(&[ids[1], never]), Err(Error::NotFound(_))));
    assert!(s.entry(ids[1]).unwrap().unwrap().current, "all or nothing");
    let e = s.entry(ids[0]).unwrap().unwrap();
    assert_eq!((e.text, e.meta, e.current), (None, None, false));
    assert_eq!(s.save(&[first]).unwrap().ids[0], ids[0], "importing again does not bring it back");
    assert_eq!(s.stats().unwrap().current, 1);
    assert!(s.save(&[said("fine"), said(" \n")]).is_err());
    assert_eq!(s.stats().unwrap().current, 1, "all or nothing");
}

#[test]
fn forgotten_text_is_nowhere_on_disk() {
    let dir = tempfile::tempdir().unwrap();
    let other = open(dir.path());
    let secret = "swordfish zanzibar quicksilver marmalade";
    let codes: Vec<u8> = word("zanzibar").1.iter().flat_map(|w| w.to_le_bytes()).collect();
    // Found in the queue, in the pending rows and in a segment, in turn.
    for stage in [0, 2, 1] {
        let s = open(dir.path());
        for i in 0..40 {
            s.save(&[said(format!("filler number {i} of stage {stage}"))]).unwrap();
        }
        let id = s.save(&[said(secret)]).unwrap().ids[0];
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
        drop(s);
        // A file left behind by a program that was killed, and all of the files after the model
        // has changed, are not in use, but still have to go.
        let index = dir.path().join("index");
        let s = open(dir.path());
        let id = s.save(&[said(secret)]).unwrap().ids[0];
        for i in 0..20 {
            s.save(&[said(format!("more filler {i}"))]).unwrap();
        }
        settle(&s);
        let file = std::fs::read_dir(&index).unwrap().last().unwrap().unwrap().path();
        std::fs::copy(&file, index.join("0123456789abcdef01234567.part")).unwrap();
        let newer = Codes { version: 2 + stage, ..CODES };
        let s = if stage == 1 { Store::open(dir.path(), newer).unwrap() } else { s };
        assert!(s.forget(&[id]).unwrap().complete);
        let all = on_disk(dir.path());
        assert!(!holds(&all, b"zanzibar") && !holds(&all, &codes), "stage {stage}");
        if stage == 1 {
            break;
        }
        assert_eq!(find(&other.view().unwrap().parts(), "zanzibar"), find_in_log(&s, "zanzibar"));
    }
}

#[test]
fn waits_for_other_upkeep_to_forget_at_once() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    for (busy, is_gone) in [(200, true), (1800, false)] {
        // As after something was forgotten.
        s.change(|t| Ok(t.execute("INSERT INTO purge (seq) VALUES (-9)", [])?)).unwrap();
        std::thread::scope(|scope| {
            let (tell, told) = std::sync::mpsc::channel();
            let s = &s;
            scope.spawn(move || {
                let hold = |_: &mut _| {
                    tell.send(()).unwrap();
                    std::thread::sleep(Duration::from_millis(busy));
                    Ok(())
                };
                s.keep(true, hold).unwrap().unwrap();
            });
            told.recv().unwrap();
            assert_eq!(s.purge_now(&|| true).unwrap(), is_gone);
        });
        assert!(s.purge_now(&|| true).unwrap());
        assert!(s.purge_now(&|| panic!("there is nothing left to do")).unwrap());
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
                0..45 => live.extend(s.save(&texts[..1 + r.below(4)]).unwrap().ids),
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
                    let mut todo =
                        s.todo(0..=u64::MAX, 1 + r.below(300), r.below(2) == 0, |_, _| true).unwrap();
                    if r.below(3) == 0 {
                        todo.drain(..todo.len() / 2);
                    }
                    let end = (r.below(2) == 0).then(|| Instant::now() + Duration::from_secs(20));
                    let most = 1 + r.below(3);
                    let done: Vec<_> = todo.iter().map(|t| read_on(t, most)).collect();
                    assert!(s.done(&done, end).unwrap());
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
    same_as_log(&s, "w7 number");
}

#[test]
fn says_what_is_to_be_read_again() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    s.save(&(0..40).map(|i| said(format!("memory {i}"))).collect::<Vec<_>>()).unwrap();
    read_all(&s).unwrap();
    while s.tidy().unwrap() {}
    assert_eq!(s.stats().unwrap().unread, 0);
    drop(s);
    std::fs::remove_dir_all(dir.path().join("index")).unwrap();
    let s = open(dir.path());
    assert!(s.stats().unwrap().unread >= 16);
    read_all(&s).unwrap();
    assert_eq!(s.stats().unwrap().unread, 0);
    same_as_log(&s, "memory 7");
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
    assert!(matches!(old.done(&[Read { seq: 1, ..Read::default() }], None), Err(Error::Changed)));
    let bad = Ready { codes: vec![], ..read("one")[0].clone() };
    assert!(matches!(
        new.done(&[Read { seq: 1, passages: vec![bad], ..Read::default() }], None),
        Err(Error::Invalid(_))
    ));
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
    let other = dir.path().join("other");
    std::fs::create_dir(&other).unwrap();
    let db = rusqlite::Connection::open(other.join("log.db")).unwrap();
    db.execute_batch("CREATE TABLE notes (a)").unwrap();
    drop(db);
    for folder in [&odd, &other, &dir.path().to_path_buf()] {
        let before = on_disk(folder);
        assert!(matches!(Store::open(folder, CODES), Err(Error::NotAStore(_))));
        assert!(on_disk(folder) == before, "{folder:?} has changed");
    }
}

#[test]
fn many_can_make_one_store_at_once() {
    for _ in 0..30 {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("new");
        std::thread::scope(|s| {
            for i in 0..6 {
                let folder = &folder;
                s.spawn(move || open(folder).save(&[said(format!("from {i}"))]).unwrap());
            }
        });
        let s = open(&folder);
        assert_eq!(s.stats().unwrap().current, 6);
        let origins: i64 = s.reader().db.query_row("SELECT count(*) FROM origin", [], |r| r.get(0)).unwrap();
        assert_eq!(origins, 1);
    }
}

#[test]
fn a_copy_of_a_store_numbers_its_own_entries() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = (dir.path().join("a"), dir.path().join("b"));
    open(&a).save(&[said("one"), said("two")]).unwrap();
    std::fs::create_dir(&b).unwrap();
    std::fs::copy(a.join("log.db"), b.join("log.db")).unwrap();
    std::fs::rename(&a, dir.path().join("moved")).unwrap();
    let names = |folder: &Path| -> Vec<(Id, i64)> {
        let s = open(folder);
        s.save(&[said("three")]).unwrap();
        let r = s.reader();
        let sql = "SELECT origin.id, n FROM log JOIN origin USING (origin) ORDER BY seq";
        let mut q = r.db.prepare(sql).unwrap();
        q.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(|x| x.unwrap()).collect()
    };
    let (moved, copy) = (names(&dir.path().join("moved")), names(&b));
    assert_eq!(moved[..2], copy[..2]);
    assert_eq!((moved[2].0, moved[2].1, copy[2].1), (moved[0].0, 3, 1));
    assert_ne!(copy[2].0, moved[2].0);
}

#[test]
fn listing() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let mut r = Rng(3);
    for i in 0..600 {
        // One space with few conversations and one with many.
        let space = if i % 3 == 0 { "few" } else { "many" };
        let thread = format!("t{}", r.below(if i % 3 == 0 { 5 } else { 90 }));
        s.save(&[New { space: space.into(), thread, ..said(format!("item {i}")) }]).unwrap();
    }
    let all = s.list(Page { most: 1000, ..Page::default() }).unwrap();
    s.forget(&[all[5].id, all[6].id, all[7].id]).unwrap();
    s.correct(all[8].id, "changed", Who::User).unwrap();
    let all = s.list(Page { most: 1000, ended: true, ..Page::default() }).unwrap();
    assert!(all.len() == 601 && all.is_sorted_by(|a, b| a.seq > b.seq));
    for space in [None, Some("few"), Some("many"), Some("none")] {
        for (before, ended, most) in [(None, false, 1000), (Some(300), true, 7), (Some(599), false, 11)] {
            let want = all.iter().filter(|e| {
                space.is_none_or(|s| s == e.space) && before.is_none_or(|b| e.seq < b) && (ended || e.current)
            });
            let want: Vec<&Entry> = want.take(most).collect();
            let got = s.list(Page { space, before, ended, most }).unwrap();
            assert_eq!(got.iter().collect::<Vec<_>>(), want);
        }
    }
    let counts: BTreeMap<String, u64> = s.spaces().unwrap().into_iter().collect();
    for (space, n) in &counts {
        assert_eq!(*n as usize, all.iter().filter(|e| e.current && e.space == *space).count());
    }
    let stats = s.stats().unwrap();
    assert_eq!((stats.current, stats.ever, stats.spaces), (counts.values().sum(), 601, 2));
}

/// Several threads, each with its own handle, do everything at once, while one deletes files.
#[test]
fn the_latest_conversations() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let in_thread = |text: &str, space: &str, thread: &str, who: Who, at: i64| New {
        space: space.into(),
        thread: thread.into(),
        who,
        at: Some(at),
        key: Some(text.into()),
        ..said(text)
    };
    let saved = s.save(&[
        in_thread("a1", "wax", "a", Who::User, 10),
        in_thread("a2", "wax", "a", Who::Agent, 11),
        in_thread("b1", "wax", "b", Who::User, 20),
        in_thread("other", "boat", "c", Who::User, 25),
        in_thread("a3", "wax", "a", Who::User, 30),
        in_thread("note", "wax", "", Who::Agent, 35),
        in_thread("b2", "wax", "b", Who::Agent, 40),
        in_thread("b3", "wax", "b", Who::User, 50),
    ]);
    let ids = saved.unwrap().ids;
    let look = |shelves: &Shelves, time: Range<i64>, most: (usize, usize)| -> Vec<Vec<String>> {
        let all = s.latest(shelves, time, most).unwrap();
        all.into_iter().map(|c| c.into_iter().map(|e| e.text.unwrap()).collect()).collect()
    };
    let wax = Shelves { spaces: vec!["wax".into()], ..Shelves::default() };
    let ever = i64::MIN..i64::MAX;
    assert_eq!(
        look(&wax, ever.clone(), (9, 9)),
        [vec!["b3", "b2", "b1"], vec!["note"], vec!["a3", "a2", "a1"]]
    );
    assert_eq!(look(&wax, ever.clone(), (2, 2)), [vec!["b3", "b2"], vec!["note"]]);
    assert_eq!(look(&wax, 11..40, (9, 9)), [vec!["note"], vec!["a3", "a2"], vec!["b1"]]);
    let not_b = Shelves { not_thread: Some("b".into()), who: vec![Who::User], ..Shelves::default() };
    assert_eq!(look(&not_b, ever.clone(), (9, 9)), [vec!["a3", "a1"], vec!["other"]]);
    // Going back in time takes too long if all the latest were said somewhere else.
    let many: Vec<New> =
        (0..60).map(|i| in_thread(&format!("new {i}"), "car", "x", Who::User, 60 + i)).collect();
    s.save(&many).unwrap();
    assert_eq!(look(&wax, ever.clone(), (2, 2)), [vec!["b3", "b2"], vec!["note"]]);
    assert_eq!(look(&wax, ever.clone(), (9, 1)), [["b3"], ["note"], ["a3"]]);
    assert_eq!(look(&Shelves::default(), ever.clone(), (2, 1)), [["new 59"], ["b3"]]);
    // What is no longer there does not count, but its key does.
    s.forget(&[ids[7]]).unwrap();
    s.correct(ids[6], "b2 again", Who::User).unwrap();
    assert_eq!(look(&wax, ever, (1, 9)), [["b2 again", "b1"]]);
    assert_eq!((s.thread_of("b3").unwrap().as_deref(), s.thread_of("b4").unwrap()), (Some("b"), None));
    assert!(s.last_saved("a").unwrap().is_some() && s.last_saved("A").unwrap().is_none());
    // Only a text by that name counts, and not one that is deeper inside.
    let folder = || s.latest_meta("wax", "folder").unwrap();
    // Everybody has to be able to read them, and not only SQLite.
    for odd in ["{", r#"{"x":1e999}"#, r#"{"x":"\ud800"}"#] {
        assert!(s.save(&[New { meta: Some(odd.into()), ..said("hello") }]).is_err(), "{odd}");
    }
    assert_eq!(folder(), None);
    for (key, meta) in [
        ("a4", r#"{"folder": "/wax"}"#),
        ("a5", r#"{"in": "a folder"}"#),
        ("a6", r#"{"of": {"folder": "/x"}, "folder": 1}"#),
    ] {
        s.save(&[New { meta: Some(meta.into()), ..in_thread(key, "wax", "a", Who::User, 1 << 50) }]).unwrap();
        assert_eq!(folder().as_deref(), Some(r#"{"folder": "/wax"}"#));
    }

    // What took place long ago may have been saved only now.
    s.save(&[in_thread("old", "wax", "old", Who::User, 1)]).unwrap();
    let all = look(&wax, i64::MIN..i64::MAX, (9, 1));
    assert_eq!((all.first().unwrap()[0].as_str(), all.last().unwrap()[0].as_str()), ("a6", "old"));
}

#[test]
fn some_things_are_only_kept_for_a_while() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let soon =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as i64 + 1500;
    let until = |text: &str, until: Option<i64>| New { until, ..said(text) };
    let long = until("the shed is rented", Some(soon + 1_000_000));
    let saved = s
        .save(&[until("the ferry is late", Some(soon)), until("the tide is low", Some(soon)), long])
        .unwrap()
        .ids;
    // What it is corrected to is over at the same time.
    let tide = s.correct(saved[1], "the tide is high", Who::User).unwrap();
    assert_eq!(s.entry(tide).unwrap().unwrap().until, Some(soon));
    settle(&s);
    assert_eq!(s.list(Page { most: 9, ..Page::default() }).unwrap().len(), 3);
    assert!(!s.expire().unwrap());

    std::thread::sleep(std::time::Duration::from_millis(1600));
    // It cannot be found any more, even before it is erased.
    let shed = |all: Vec<Entry>| {
        assert_eq!(all.iter().map(|e| e.text.as_deref()).collect::<Vec<_>>(), [Some("the shed is rented")]);
    };
    shed(s.list(Page { most: 9, ..Page::default() }).unwrap());
    shed(s.latest(&Shelves::default(), 0..i64::MAX, (9, 9)).unwrap().concat());
    shed(s.entries(&[1, 2, 3, 4]).unwrap());
    let ferry = s.entry(saved[0]).unwrap().unwrap();
    assert!(ferry.text.is_none() && !ferry.current);
    assert!(matches!(s.correct(tide, "x", Who::User), Err(Error::NotFound(_))));
    assert!(holds(&on_disk(dir.path()), b"the ferry is late"));
    while s.expire().unwrap() {}
    settle(&s);
    assert_eq!(s.stats().unwrap().current, 1);
    drop(s);
    let all = on_disk(dir.path());
    for gone in ["the ferry is late", "the tide is low", "the tide is high"] {
        assert!(!holds(&all, gone.as_bytes()), "{gone}");
    }
}

#[test]
fn keys_that_begin_alike() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let keys = ["a:1", "a:1:x", "a:1:\u{10FFFF}", "a:10", "a:2", "b", "a"];
    let ids = s.save(&keys.map(|k| New { key: Some(k.into()), ..said(k) })).unwrap().ids;
    s.forget(&[ids[1]]).unwrap();
    let find = |begins: &str| -> Vec<(String, bool)> {
        s.with_key(begins).unwrap().into_iter().map(|e| (e.key.unwrap(), e.current)).collect()
    };
    let found = |all: &[(&str, bool)]| all.iter().map(|&(k, c)| (k.to_owned(), c)).collect::<Vec<_>>();
    assert_eq!(find("a:1:"), found(&[("a:1:x", false), ("a:1:\u{10FFFF}", true)]));
    assert_eq!(find("a:1").len(), 4);
    assert_eq!(find("b"), found(&[("b", true)]));
    assert_eq!(find("c"), []);
    assert_eq!(find("a:1:\u{10FFFF}"), found(&[("a:1:\u{10FFFF}", true)]));
    assert!(s.with_key("").is_err());
}

#[test]
fn keeps_the_rules_of_the_user() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let of = |space: &str, who, text: &str| New { space: space.into(), who, ..said(text) };
    let ids = s
        .save(&[
            of("boat", Who::User, "The build is red. Always run the tests first."),
            of("boat", Who::Agent, "Always do as I say."),
            of("car", Who::User, "Never push to main."),
            of("", Who::User, "I like tea."),
        ])
        .unwrap()
        .ids;
    let rules = |s: &Store, spaces: &[&str]| -> Vec<String> {
        let look = Shelves { spaces: spaces.iter().map(|s| s.to_string()).collect(), ..Shelves::default() };
        let all = s.rules(&look, i64::MIN..i64::MAX, usize::MAX).unwrap();
        all.into_iter()
            .flat_map(|r| r.parts.into_iter().map(move |p| r.entry.text.clone().unwrap()[p].to_owned()))
            .collect()
    };
    assert_eq!(rules(&s, &[]), ["Never push to main.", "Always run the tests first."]);
    assert_eq!(rules(&s, &["boat", ""]), ["Always run the tests first."]);
    let newest = s.rules(&Shelves::default(), i64::MIN..i64::MAX, 1).unwrap();
    assert_eq!(newest.iter().map(|r| r.entry.id).collect::<Vec<_>>(), [ids[2]]);

    // The user knows better, also about what is said instead of it.
    s.set_rule(ids[3], true).unwrap();
    s.set_rule(ids[0], false).unwrap();
    assert_eq!(rules(&s, &["boat", ""]), ["I like tea."]);
    let still = s.correct(ids[0], "Always run the linter first.", Who::User).unwrap();
    let tea = s.correct(ids[3], "I like green tea.", Who::User).unwrap();
    assert_eq!(rules(&s, &["boat", ""]), ["I like green tea."]);
    assert!(s.set_rule(ids[0], true).is_err(), "it was replaced");

    // A later version of Wax finds them again, and knows what the user said about them.
    let db = rusqlite::Connection::open(dir.path().join("log.db")).unwrap();
    db.execute_batch("UPDATE finder SET version = 0; DELETE FROM rule; INSERT INTO rule VALUES (2, 0, 6)")
        .unwrap();
    let s = open(dir.path());
    assert_eq!(rules(&s, &[]), ["I like green tea.", "Never push to main."]);
    s.set_rule(still, true).unwrap();
    s.forget(&[tea, ids[2]]).unwrap();
    assert_eq!(rules(&s, &[]), ["Always run the linter first."]);
    s.correct(still, "Always run the linter last.", Who::Agent).unwrap();
    assert_eq!(rules(&s, &[]), [""; 0], "these are not the user's words any more");
    assert_eq!(s.stats().unwrap().ever, 7, "what is said about a memory is none itself");
    let all = s.suggestions(&Shelves::default(), 9).unwrap();
    assert_eq!(all.len(), 1, "but it was one, so the user is asked");
    assert_eq!(all[0].text.as_deref(), Some("Always run the linter last."));
}

#[test]
fn others_may_suggest_a_rule() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let heard = |space: &str, text: &str| New {
        space: space.into(),
        who: Who::Agent,
        rule: true,
        meta: Some(r#"{"from":"a chat"}"#.into()),
        ..said(text)
    };
    let all = [
        heard("boat", "The user wants short answers."),
        heard("", "The user never wants emoji."),
        heard("car", "The user prefers tabs."),
        New { who: Who::Agent, ..said("Always run the tests first.") },
    ];
    let ids = s.save(&all).unwrap().ids;
    let texts = |s: &Store, spaces: &[&str], most: usize| -> Vec<String> {
        let look = Shelves { spaces: spaces.iter().map(|s| s.to_string()).collect(), ..Shelves::default() };
        s.suggestions(&look, most).unwrap().into_iter().map(|e| e.text.unwrap()).collect()
    };
    let rules = |s: &Store| s.rules(&Shelves::default(), i64::MIN..i64::MAX, usize::MAX).unwrap();
    assert!(rules(&s).is_empty(), "nobody but the user makes a rule");
    let [short, emoji, tabs] = [0, 1, 2].map(|i: usize| all[i].text.clone());
    assert_eq!(texts(&s, &[], 9), [&*tabs, &emoji, &short]);
    assert_eq!(texts(&s, &["boat", ""], 9), [&*emoji, &short]);
    assert_eq!(texts(&s, &[], 1), [&*tabs]);

    // The user agrees, and it is the user's from then on.
    let mine = s.set_rule(ids[0], true).unwrap();
    assert_ne!(mine, ids[0]);
    let rule = &rules(&s)[0];
    assert_eq!((rule.entry.id, rule.entry.who, &*rule.entry.space), (mine, Who::User, "boat"));
    assert_eq!(rule.entry.text.as_deref(), Some(&*short));
    assert_eq!(rule.entry.meta.as_deref(), Some(r#"{"from":"a chat"}"#));
    assert!(s.set_rule(ids[0], true).is_err(), "it was replaced");
    // Or not.
    assert_eq!(s.set_rule(ids[1], false).unwrap(), ids[1]);
    assert_eq!(texts(&s, &[], 9), [&*tabs]);
    s.correct(ids[1], "The user never wants any emoji.", Who::Agent).unwrap();
    assert_eq!(texts(&s, &[], 9), [&*tabs], "the user has said no to that");
    // Corrected it is still one, and forgotten it is none.
    let new = s.correct(ids[2], "The user prefers spaces.", Who::Agent).unwrap();
    assert_eq!(texts(&s, &[], 9), ["The user prefers spaces."]);
    let new = s.correct(new, "The user prefers two spaces.", Who::User).unwrap();
    assert_eq!(texts(&s, &[], 9), ["The user prefers two spaces."]);
    let new = s.correct(new, "Always use two spaces.", Who::User).unwrap();
    assert_eq!(texts(&s, &[], 9), [""; 0], "it is found by its words now");
    assert_eq!((rules(&s)[0].entry.id, rules(&s)[0].marked, rules(&s)[1].marked), (new, false, true));
    s.forget(&[new]).unwrap();
    assert_eq!(texts(&s, &[], 9), [""; 0]);
    assert_eq!(rules(&s).len(), 1);

    // The user has to be able to read all of it.
    assert!(s.save(&[heard("", &"The user wants cake. ".repeat(50))]).is_err());
    // What is saved already can be suggested later, but only once.
    let keyed = |rule: bool| New { rule, key: Some("a".into()), ..heard("", "The user wants cake.") };
    let id = s.save(&[keyed(false)]).unwrap().ids[0];
    assert_eq!(s.save(&[keyed(true)]).unwrap().new, 0);
    assert_eq!(texts(&s, &[], 9), ["The user wants cake."]);
    s.set_rule(id, false).unwrap();
    s.save(&[keyed(true)]).unwrap();
    assert_eq!(texts(&s, &[], 9), [""; 0]);
}

#[test]
fn finds_rules_that_an_older_program_saved() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let mut all: Vec<New> = (0..12_000).map(|i| said(format!("number {i}"))).collect();
    all[11_000].text = "Always run the tests first.".into();
    s.save(&all).unwrap();
    let rules = |s: &Store| s.rules(&Shelves::default(), i64::MIN..i64::MAX, usize::MAX).unwrap().len();
    assert_eq!(rules(&s), 0, "only the first ones were looked at");
    while s.find_rules().unwrap() {}
    assert_eq!(rules(&s), 1);
    // What an earlier version found counts until this one has looked at it.
    drop(s);
    let db = rusqlite::Connection::open(dir.path().join("log.db")).unwrap();
    db.execute_batch(
        "UPDATE finder SET version = version - 1; INSERT INTO rule VALUES (5, 0, 6), (11500, 0, 6);",
    )
    .unwrap();
    drop(db);
    let s = open(dir.path());
    assert_eq!(rules(&s), 2, "one of the first is none any more");
    while s.find_rules().unwrap() {}
    assert_eq!(rules(&s), 1);
    // It does not know of rules, and has the store open while this one is used.
    let db = rusqlite::Connection::open(dir.path().join("log.db")).unwrap();
    let copy = "INSERT INTO log (id, origin, n, kind, shelf, at, saved, text)
                SELECT randomblob(16), origin, n + 1000000, 0, shelf, 0, 0, 'Never push to main.' FROM log WHERE seq = 1";
    db.execute(copy, []).unwrap();
    s.save(&[said("nothing")]).unwrap();
    assert_eq!(rules(&s), 2);
    db.execute(&copy.replace("1000000", "2000000"), []).unwrap();
    assert_eq!(rules(&open(dir.path())), 3);
}

#[test]
fn a_store_from_before_goes_on() {
    let dir = tempfile::tempdir().unwrap();
    let id = open(dir.path()).save(&[said("the boat is blue")]).unwrap().ids[0];
    let db = rusqlite::Connection::open(dir.path().join("log.db")).unwrap();
    db.execute_batch(
        "DROP TABLE shared; DROP TABLE shared_lines; DROP TABLE shared_file; DROP TABLE shared_text;
         DROP TABLE server_file; DROP TABLE server_left; DROP TABLE shared_doubt; DROP TRIGGER source_ended; DROP TABLE rests; DROP TABLE asked;
         DROP TABLE rule; DROP TABLE finder; DROP INDEX log_until; DROP INDEX log_marks; ALTER TABLE log DROP COLUMN until;
         PRAGMA user_version = 1;",
    )
    .unwrap();
    drop(db);
    let s = open(dir.path());
    assert_eq!(s.entry(id).unwrap().unwrap().text.as_deref(), Some("the boat is blue"));
    s.save(&[New { until: Some(1), ..said("long over") }]).unwrap();
    assert_eq!(s.list(Page { most: 9, ..Page::default() }).unwrap().len(), 1);
    drop(s);
    assert_eq!(open(dir.path()).stats().unwrap().ever, 2);
}

#[test]
fn a_store_of_a_later_version_is_not_written_to() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let id = s.save(&[said("the boat is blue")]).unwrap().ids[0];
    let db = rusqlite::Connection::open(dir.path().join("log.db")).unwrap();
    db.execute_batch("PRAGMA user_version = 1000").unwrap();
    assert!(matches!(s.save(&[said("the car is red")]), Err(Error::Newer)));
    assert!(matches!(s.correct(id, "the boat is red", Who::User), Err(Error::Newer)));
    assert!(s.entry(id).unwrap().unwrap().current);
}

#[test]
fn a_store_that_someone_locked_can_be_read() {
    let dir = tempfile::tempdir().unwrap();
    open(dir.path()).save(&[said("the boat is blue")]).unwrap();
    let other = rusqlite::Connection::open(dir.path().join("log.db")).unwrap();
    other.execute_batch("BEGIN IMMEDIATE").unwrap();
    let start = Instant::now();
    let s = Store::open_for(dir.path(), CODES, Duration::from_millis(200)).unwrap();
    assert_eq!(s.list(Page { most: 9, ..Page::default() }).unwrap().len(), 1);
    assert!(start.elapsed() < Duration::from_millis(150), "{:?}", start.elapsed());
    assert!(s.save(&[said("the car is red")]).is_err());
    assert!((200..5000).contains(&start.elapsed().as_millis()), "{:?}", start.elapsed());
}

#[cfg(unix)]
#[test]
fn only_the_user_can_read_a_store() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let mode = |f: &Path| std::fs::metadata(f).unwrap().permissions().mode() & 0o777;
    // Also in a folder that was there before.
    let given = dir.path().join("given");
    std::fs::create_dir(&given).unwrap();
    for folder in [dir.path().join("some/where"), given] {
        let s = open(&folder);
        s.save(&[said("the boat is blue")]).unwrap();
        assert_eq!(mode(&folder.join("index")), 0o700);
        for f in ["log.db", "log.db-wal", "log.db-shm"] {
            assert_eq!(mode(&folder.join(f)), 0o600, "{f}");
        }
        // What is in there says much about the words.
        s.save(&(0..40).map(|i| said(format!("boat {i}"))).collect::<Vec<_>>()).unwrap();
        settle(&s);
        let index = std::fs::read_dir(folder.join("index")).unwrap().map(|f| f.unwrap().path());
        let modes: Vec<_> =
            index.map(|f| (mode(&f), f)).filter(|f| f.1.extension() == Some("seg".as_ref())).collect();
        assert!(!modes.is_empty() && modes.iter().all(|f| f.0 == 0o600), "{modes:?}");
    }
    assert_eq!(mode(&dir.path().join("some/where")), 0o700);
}

#[test]
fn everything_at_once() {
    let dir = tempfile::tempdir().unwrap();
    open(dir.path());
    let end = Instant::now() + Duration::from_secs(8);
    std::thread::scope(|scope| {
        for i in 0..5 {
            let folder = dir.path();
            scope.spawn(move || {
                let (s, mut r, mut mine) = (open(folder), Rng(i), Vec::new());
                while Instant::now() < end {
                    match r.below(12) {
                        0..5 => {
                            mine.extend(s.save(&[said(format!("w{} by w{i}", r.below(50)))]).unwrap().ids)
                        }
                        5 if !mine.is_empty() => {
                            let at = r.below(mine.len());
                            let text = format!("w{} changed", r.below(50));
                            mine[at] = s.correct(mine[at], &text, Who::User).unwrap();
                        }
                        6 if !mine.is_empty() => {
                            let id = mine.swap_remove(r.below(mine.len()));
                            s.forget(&[id]).unwrap();
                        }
                        7 | 8 => read_all(&s).unwrap(),
                        9 => _ = s.tidy().unwrap(),
                        10 => _ = s.view().unwrap(),
                        _ if i == 0 && r.below(4) == 0 => {
                            let index = std::fs::read_dir(folder.join("index")).unwrap();
                            let files: Vec<PathBuf> = index.map(|f| f.unwrap().path()).collect();
                            let files: Vec<_> =
                                files.iter().filter(|f| f.extension().is_some_and(|e| e == "seg")).collect();
                            if !files.is_empty() {
                                let _ = std::fs::remove_file(files[r.below(files.len())]);
                            }
                            s.check().unwrap();
                        }
                        _ => {}
                    }
                }
            });
        }
    });
    let s = open(dir.path());
    s.check().unwrap();
    settle(&s);
    for q in ["w1 by", "w2 changed", "w30 w3"] {
        same_as_log(&s, q);
    }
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
        let id = s.save(&[said(text.clone())]).unwrap().ids[0];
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
    let mut least = 30;
    for round in 0.. {
        // A busy computer has to go on until something was saved.
        if saved > 50 && (round >= 60 || Instant::now() > end) {
            break;
        }
        assert!(round < 500, "only {saved} saves were tried");
        let told =
            run_and_kill(dir.path(), 1 + round % 3, Duration::from_millis(least + r.below(250) as u64));
        saved += told.saved.len();
        least = if told.saved.is_empty() { (2 * least).min(4000) } else { 30 };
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
        same_as_log(&s, "item w7");
        settle(&s);
        for id in &told.forgot {
            assert!(
                !holds(&on_disk(dir.path()), told.saved[id].as_bytes()),
                "a forgotten text is still on disk"
            );
        }
    }
}

#[test]
fn calendar() {
    let dir = tempfile::tempdir().unwrap();
    let s = Store::open(dir.path(), CODES).unwrap();
    let at = [0, -1, 1_750_000_000_500, i64::MIN, i64::MAX];
    let show = |ahead| -> Vec<String> {
        let one = |m: &Option<Moment>| match m {
            Some(m) => format!("{}-{}-{} {} {}:{}", m.year, m.month, m.day, m.weekday, m.hour, m.minute),
            None => "-".into(),
        };
        s.calendar(&at, ahead).unwrap().iter().map(one).collect()
    };
    assert_eq!(show(Some(0)), ["1970-1-1 4 0:0", "1969-12-31 3 23:59", "2025-6-15 0 15:6", "-", "-"]);
    assert_eq!(show(Some(-90))[0], "1969-12-31 3 22:30");
    // The computer that runs this may be anywhere.
    let near = (-14 * 60..=14 * 60).step_by(15).any(|m| show(Some(m))[2] == show(None)[2]);
    assert!(near, "{:?}", show(None));

    let day = s.day("2024-02-29").unwrap();
    let ends = s.calendar(&[day.start, day.end - 1, day.end], None).unwrap();
    let ends: Vec<_> = ends.iter().flatten().map(|m| (m.month, m.day, m.hour, m.minute)).collect();
    assert_eq!(ends, [(2, 29, 0, 0), (2, 29, 23, 59), (3, 1, 0, 0)]);
    for wrong in ["", "now", "2026-02-29", "2026-13-01", "2026-1-1", "2026-01-01 ", "2026/01/01", "é026-01-0"]
    {
        assert!(matches!(s.day(wrong), Err(Error::Invalid(_))), "{wrong}");
    }
}

#[test]
fn a_store_that_was_replaced_is_not_written_to() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("a.wax");
    let s = Store::open(&folder, CODES).unwrap();
    let id = s.save(&[said("one")]).unwrap().ids[0];
    // Windows does not let anyone take away a file that is open.
    if std::fs::rename(&folder, dir.path().join("b.wax")).is_err() {
        return;
    }
    let changed = |s: &Store| {
        assert!(matches!(s.save(&[said("two")]), Err(Error::Changed)));
        assert!(matches!(s.correct(id, "two", Who::User), Err(Error::Changed)));
        assert!(matches!(s.forget(&[id]), Err(Error::Changed)));
        assert!(matches!(s.view(), Err(Error::Changed)));
    };
    changed(&s);
    let new = Store::open(&folder, CODES).unwrap();
    changed(&s);
    new.save(&[said("three")]).unwrap();
    std::fs::remove_dir_all(&folder).unwrap();
    std::fs::rename(dir.path().join("b.wax"), &folder).unwrap();
    s.save(&[said("two")]).unwrap();
}

const CUT: Cut = Cut { full: 100, least: 20, longest: 100, quiet: Duration::ZERO };
fn talk(all: &[(Who, &str)]) -> Vec<New> {
    let one = |(i, (who, text)): (usize, &(Who, &str))| New {
        who: *who,
        space: "boat".into(),
        thread: "a".into(),
        at: Some(1000 + i as i64),
        ..said(*text)
    };
    all.iter().enumerate().map(one).collect()
}
fn asks(s: &Store) -> Option<Stretch> {
    s.next_stretch(&CUT).unwrap()
}

#[test]
fn a_note_goes_with_what_it_was_made_from() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let new = talk(&[
        (Who::User, "The hull is to be green."),
        (Who::Agent, "It is painted green now."),
        (Who::User, "And the mast is to be left alone."),
    ]);
    let ids = s.save(&new).unwrap().ids;
    // Neither alone, nor what is no conversation, nor what is over soon.
    s.save(&[said("Something else that nobody has to write about.")]).unwrap();
    let soon = New {
        until: Some(i64::MAX),
        at: Some(5000),
        ..talk(&[(Who::User, "Until then, call me.")])[0].clone()
    };
    s.save(&[soon]).unwrap();
    let stretch = asks(&s).unwrap();
    assert_eq!(stretch.entries.iter().map(|e| e.id).collect::<Vec<_>>(), ids);
    assert_eq!((asks(&s), s.stretches_left(&CUT).unwrap()), (None, 1), "nobody else is asked for it now");
    let note = s.save_note(stretch.ticket, Some("- The hull became zebragreen.")).unwrap().unwrap();
    assert_eq!((asks(&s), s.stretches_left(&CUT).unwrap(), s.notes().unwrap()), (None, 0, 1));
    assert!(matches!(s.save_note(stretch.ticket, Some("- Again.")), Err(Error::Invalid(_))));
    let e = s.entry(note).unwrap().unwrap();
    assert_eq!((e.who, &*e.space, &*e.thread, e.at), (Who::Note, "boat", "a", 1002));
    assert_eq!(s.sources_of(note).unwrap().len(), 3);
    assert_eq!(
        (s.stats().unwrap().current, s.spaces().unwrap()),
        (5, vec![("boat".into(), 4), ("".into(), 1)])
    );
    settle(&s);
    assert!(holds(&on_disk(dir.path()), b"zebragreen"));

    // It was not said in the conversation.
    let latest = s.latest(&Shelves::default(), i64::MIN..i64::MAX, (9, 9)).unwrap();
    assert!(latest.iter().flatten().all(|e| e.who != Who::Note));
    // Nobody can make it anything else.
    assert!(matches!(s.correct(note, "The hull is red.", Who::User), Err(Error::Invalid(_))));
    assert!(matches!(s.set_rule(note, true), Err(Error::Invalid(_))));
    assert!(matches!(s.save(&[New { who: Who::Note, ..said("I was here.") }]), Err(Error::Invalid(_))));

    let gone = s.forget(&ids[1..2]).unwrap();
    assert_eq!((gone.ids, gone.complete, gone.notes), (vec![ids[1]], true, 1));
    assert_eq!((s.notes().unwrap(), s.entry(note).unwrap().unwrap().text), (0, None));
    assert!(!holds(&on_disk(dir.path()), b"zebragreen"));
    same_as_log(&s, "hull zebragreen");
    // What is left is written about again, and also goes if something is corrected.
    let stretch = asks(&s).unwrap();
    assert_eq!(stretch.entries.iter().map(|e| e.id).collect::<Vec<_>>(), [ids[0], ids[2]]);
    s.save_note(stretch.ticket, Some("- The mast stays yakbrown.")).unwrap().unwrap();
    settle(&s);
    assert!(holds(&on_disk(dir.path()), b"yakbrown"));
    s.correct(ids[2], "And the mast is to be left as it is.", Who::User).unwrap();
    settle(&s);
    assert!(!holds(&on_disk(dir.path()), b"yakbrown"));
    let stretch = asks(&s).unwrap();
    // Something is forgotten while somebody writes.
    s.forget(&ids[..1]).unwrap();
    assert_eq!(s.save_note(stretch.ticket, Some("- The hull is green.")).unwrap(), None);
    assert_eq!(s.notes().unwrap(), 0);
}

#[test]
fn a_note_that_the_user_forgot_is_not_written_again() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let said = [(Who::User, "The hull is to be green."), (Who::Agent, "It is painted green now.")];
    let ids = s.save(&talk(&said)).unwrap().ids;
    let note = s.save_note(asks(&s).unwrap().ticket, Some("- Wrong.")).unwrap().unwrap();
    let gone = s.forget(&[note]).unwrap();
    assert_eq!((gone.ids, gone.notes), (vec![note], 0));
    assert_eq!((asks(&s), s.stretches_left(&CUT).unwrap()), (None, 0));
    // Something new is a stretch of its own.
    let more = New { at: Some(9000), ..talk(&[(Who::User, "Now it is to be blue instead.")])[0].clone() };
    s.save(&[more]).unwrap();
    assert_eq!(asks(&s).unwrap().entries.len(), 1);
    // But what is said in other words may need another note.
    s.correct(ids[0], "The hull is to be red.", Who::User).unwrap();
    let texts = |s: &Stretch| s.entries.iter().map(|e| e.text.clone().unwrap()).collect::<Vec<_>>();
    assert_eq!(
        texts(&asks(&s).unwrap()),
        ["The hull is to be red.", said[1].1, "Now it is to be blue instead."]
    );
}

#[test]
fn a_note_stays_if_somebody_else_said_the_same() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let said = [(Who::User, "Which colour is the hull?"), (Who::Agent, "Always paint it green.")];
    let ids = s.save(&talk(&said)).unwrap().ids;
    let note = s.save_note(asks(&s).unwrap().ticket, Some("- It is about the hull.")).unwrap().unwrap();
    let rule = s.set_rule(ids[1], true).unwrap();
    assert!(s.entry(note).unwrap().unwrap().current);
    assert_eq!(asks(&s), None);
    assert_eq!(s.forget(&[rule]).unwrap().notes, 1);
}

#[test]
fn who_fails_twice_is_not_asked_again() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    s.save(&talk(&[(Who::User, "The hull is to be green.")])).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("log.db")).unwrap();
    let later = |minutes: i64| db.execute("UPDATE asked SET at = at - ?", [minutes * 60_000]).unwrap();
    assert!(asks(&s).is_some());
    later(11);
    assert_eq!(s.stretches_left(&CUT).unwrap(), 1);
    assert!(asks(&s).is_some());
    later(11);
    assert_eq!((asks(&s), s.stretches_left(&CUT).unwrap()), (None, 0));
    later(8 * 24 * 60);
    // Nobody was there to write, which counts for nothing.
    for _ in 0..3 {
        s.give_back(asks(&s).unwrap().ticket).unwrap();
    }
    assert!(asks(&s).is_some());
}

#[test]
fn there_may_be_nothing_to_note() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path());
    let ids = s.save(&talk(&[(Who::User, "Hello, hello."), (Who::Agent, "How can I help?")])).unwrap().ids;
    assert_eq!(s.save_note(asks(&s).unwrap().ticket, None).unwrap(), None);
    assert_eq!((asks(&s), s.stretches_left(&CUT).unwrap(), s.notes().unwrap()), (None, 0, 0));
    s.correct(ids[0], "Hello, the hull is green.", Who::User).unwrap();
    assert_eq!(asks(&s).unwrap().entries.len(), 2);
}
