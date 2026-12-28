//! Several devices share a store through a folder that a service copies between them, in its own time.

use crate::{
    merge::Line,
    ranges::Ranges,
    tests::{Rng, holds, on_disk, open, said, same_as_log, settle},
    *,
};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs,
    path::{Path, PathBuf},
};
use tempfile::TempDir;
use wax_seal::Seal;

/// The files of a folder, by their names within it. Not those that are still being written.
fn files(at: &Path) -> BTreeMap<String, Vec<u8>> {
    let mut all = BTreeMap::new();
    for within in ["", "log", "devices"] {
        for f in fs::read_dir(at.join(within)).into_iter().flatten() {
            let f = f.unwrap();
            let name = f.file_name().into_string().unwrap();
            if f.path().is_file() && !name.starts_with('.') {
                all.insert(format!("{within}/{name}"), fs::read(f.path()).unwrap());
            }
        }
    }
    all
}

/// Everything readable in the files of a shared folder.
fn lines_in(at: &Path, code: &Code) -> Vec<(String, Line)> {
    let whose: serde_json::Value = serde_json::from_slice(&fs::read(at.join("wax.json")).unwrap()).unwrap();
    let id: Id = whose["id"].as_str().unwrap().parse().unwrap();
    let seal = Seal::new(code, &id.0);
    let mut all = Vec::new();
    for (name, sealed) in files(at).iter().filter(|(n, _)| n.starts_with("log/")) {
        let part: serde_json::Value = serde_json::from_slice(&seal.open(name, sealed).unwrap()).unwrap();
        let lines: Vec<Line> = serde_json::from_value(part["lines"].clone()).unwrap();
        all.extend(lines.into_iter().map(|l| (name.clone(), l)));
    }
    all
}

/// The text, whether it counts, the space, who said it, what it corrects, and whether it is a rule or could
/// be one.
type State = (Option<String>, bool, String, Who, Option<Id>, Option<bool>);

struct Phone {
    dir: TempDir,
    store: Option<Store>,
    /// What the service last saw in the folder of this device, and what it still has to bring there.
    seen: BTreeMap<String, Vec<u8>>,
    coming: BTreeMap<String, VecDeque<Option<Vec<u8>>>>,
}
impl Phone {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir_all(dir.path().join("cloud/log")).unwrap();
        fs::create_dir_all(dir.path().join("cloud/devices")).unwrap();
        let store = Some(open(&dir.path().join("store")));
        Self { dir, store, seen: BTreeMap::new(), coming: BTreeMap::new() }
    }
    fn cloud(&self) -> PathBuf {
        self.dir.path().join("cloud")
    }
    fn store(&self) -> &Store {
        self.store.as_ref().unwrap()
    }
    fn sync(&self) -> Synced {
        self.store().sync(false, &|| true).unwrap().unwrap()
    }
    /// All that the store says about every memory, in a form that has to be the same everywhere.
    fn state(&self) -> BTreeMap<Id, State> {
        let s = self.store();
        let look = Shelves::default();
        let rules: BTreeMap<Id, bool> = s
            .rules(&look, i64::MIN..i64::MAX, 9999)
            .unwrap()
            .iter()
            .map(|r| (r.entry.id, r.marked))
            .collect();
        let suggested: BTreeSet<Id> = s.suggestions(&look, 9999).unwrap().iter().map(|e| e.id).collect();
        let all = s.list(Page { ended: true, most: 99_999, ..Page::default() }).unwrap();
        let one = |e: Entry| {
            let rule = rules.get(&e.id).copied().or(suggested.contains(&e.id).then_some(false));
            (e.id, (e.text, e.current, e.space, e.who, e.replaces, rule))
        };
        all.into_iter().map(one).collect()
    }
}

/// Notes what changed in the folder of one device, so that it comes to the others.
fn upload(phones: &mut [Phone], from: usize) {
    let now = files(&phones[from].cloud());
    let before = std::mem::replace(&mut phones[from].seen, now.clone());
    let changed =
        now.iter().filter(|(n, what)| before.get(*n) != Some(what)).map(|(n, w)| (n, Some(w.clone())));
    let gone = before.keys().filter(|n| !now.contains_key(*n)).map(|n| (n, None));
    let news: Vec<(&String, Option<Vec<u8>>)> = changed.chain(gone).collect();
    for (i, p) in phones.iter_mut().enumerate().filter(|(i, _)| *i != from) {
        assert_ne!(i, from);
        for (name, what) in &news {
            p.coming.entry((*name).clone()).or_default().push_back(what.clone());
        }
    }
}
/// Brings one file that is on its way.
fn download(p: &mut Phone, rng: &mut Rng) -> bool {
    let names: Vec<String> = p.coming.keys().cloned().collect();
    if names.is_empty() {
        return false;
    }
    let name = &names[rng.below(names.len())];
    let news = p.coming.get_mut(name).unwrap();
    let what = news.pop_front().unwrap();
    if news.is_empty() {
        p.coming.remove(name);
    }
    let path = p.cloud().join(name.trim_start_matches('/'));
    match &what {
        Some(w) => {
            fs::write(&path, w).unwrap();
            p.seen.insert(name.clone(), w.clone());
        }
        // Now and then it brings back what another device has deleted.
        None if rng.below(8) == 0 => {}
        None => {
            let _ = fs::remove_file(&path);
            p.seen.remove(name);
        }
    }
    true
}

/// Starts sharing on the first and joins with the others.
fn shared(n: usize) -> (Vec<Phone>, Code) {
    let mut phones: Vec<Phone> = (0..n).map(|_| Phone::new()).collect();
    fs::remove_dir_all(phones[0].cloud()).unwrap();
    let code = phones[0].store().share(&phones[0].cloud(), "phone 0").unwrap().code;
    upload(&mut phones, 0);
    for (i, p) in phones.iter_mut().enumerate().skip(1) {
        while download(p, &mut Rng(1)) {}
        p.store().join(&p.cloud(), &code.to_string(), &format!("phone {i}")).unwrap();
    }
    (phones, code)
}

/// Syncs until nothing changes any more.
fn settle_all(phones: &mut [Phone], rng: &mut Rng) {
    for round in 0.. {
        assert!(round < 30, "it goes on and on");
        let mut news = false;
        for i in 0..phones.len() {
            while download(&mut phones[i], rng) {
                news = true;
            }
            phones[i].sync();
            upload(phones, i);
        }
        if !news && phones.iter().all(|p| p.coming.is_empty()) {
            return;
        }
    }
}

fn same_everywhere(phones: &[Phone], code: &Code) {
    let first = phones[0].state();
    for p in &phones[1..] {
        let other = p.state();
        assert_eq!(p.store().held().unwrap(), phones[0].store().held().unwrap());
        for (id, e) in &first {
            assert_eq!(other.get(id), Some(e), "{id}");
        }
        assert_eq!(first.len(), other.len());
    }
    for p in phones {
        let devices = p.store().devices().unwrap();
        assert_eq!(devices.len(), phones.len());
        assert!(devices[0].here && devices[1..].iter().all(|d| !d.here));
        assert!(devices.iter().all(|d| (d.behind, d.to_forget) == (0, 0)), "{devices:?}");
        // Every line is in the folder, and nothing that is forgotten.
        let mut there: BTreeMap<Id, Ranges> = BTreeMap::new();
        for (name, l) in lines_in(&p.cloud(), code) {
            there.entry(l.origin).or_default().add(l.n..=l.n);
            if l.has_text() {
                assert!(first[&l.id].0.is_some(), "{} is still in {name}", l.id);
            }
        }
        assert_eq!(there, p.store().held().unwrap());
        assert_eq!(files(&p.cloud()), files(&phones[0].cloud()));
    }
}

#[test]
fn devices_that_change_things_at_once_end_up_the_same() {
    for seed in 0..12 {
        let mut rng = Rng(seed);
        let (mut phones, code) = shared(2 + seed as usize % 3);
        let mut texts: BTreeMap<Id, String> = BTreeMap::new();
        let mut gone: BTreeSet<Id> = BTreeSet::new();
        for step in 0..250 {
            let i = rng.below(phones.len());
            let s = phones[i].store();
            let some = s.list(Page { most: 30, ..Page::default() }).unwrap();
            let one = (!some.is_empty()).then(|| some[rng.below(some.len())].clone());
            let who = [Who::User, Who::User, Who::Agent][rng.below(3)];
            let text = format!("Always say word{seed}x{step}x{i}y in the morning");
            match (rng.below(16), one) {
                (0..4, _) | (4..7, None) => {
                    let new = New {
                        who,
                        rule: rng.below(3) == 0,
                        key: (rng.below(4) == 0).then(|| format!("key {}", rng.below(12))),
                        space: ["", "wax"][rng.below(2)].into(),
                        thread: ["", "a", "b"][rng.below(3)].into(),
                        ..said(&text)
                    };
                    let saved = s.save(&[new]).unwrap();
                    if saved.new == 1 {
                        texts.insert(saved.ids[0], text);
                    }
                }
                (4, Some(e)) => {
                    texts.insert(s.correct(e.id, &text, who).unwrap(), text);
                }
                (5, Some(e)) => {
                    let id = s.set_rule(e.id, rng.below(2) == 0).unwrap();
                    texts.insert(id, e.text.unwrap());
                }
                (6, Some(e)) => gone.extend(s.forget(&[e.id]).unwrap().ids),
                (7..11, _) => {
                    // Sometimes it is stopped on the way.
                    let left = std::cell::Cell::new([99_999, 99_999, rng.below(20)][rng.below(3)]);
                    let done = s.sync(false, &|| left.replace(left.get().saturating_sub(1)) > 0);
                    assert!(matches!(done, Ok(Some(_)) | Err(Error::Paused)), "{done:?}");
                    upload(&mut phones, i);
                }
                (11, _) if rng.below(4) == 0 => {
                    settle(s);
                    phones[i].store = None;
                    phones[i].store = Some(open(&phones[i].dir.path().join("store")));
                }
                _ => {
                    for _ in 0..rng.below(12) {
                        download(&mut phones[i], &mut rng);
                    }
                }
            }
        }
        settle_all(&mut phones, &mut rng);
        same_everywhere(&phones, &code);
        let state = phones[0].state();
        assert_eq!(texts.keys().collect::<Vec<_>>(), state.keys().collect::<Vec<_>>());
        assert!(gone.iter().all(|id| state[id].0.is_none()));
        for (id, (text, ..)) in &state {
            assert!(text.is_none() || text.as_ref() == Some(&texts[id]));
        }
        // Of every memory there is at most one version that counts, and one unless it was forgotten.
        let s = phones[0].store();
        for id in state.keys() {
            let versions = s.history(*id).unwrap();
            let current = versions.iter().filter(|e| e.current).count();
            let erased = versions.iter().filter(|e| e.text.is_none()).count();
            assert!(current == 1 && erased == 0 || current == 0 && erased == versions.len(), "{versions:?}");
        }
        for p in &phones {
            settle(p.store());
            same_as_log(p.store(), "Always say morning");
            let disk = on_disk(p.dir.path());
            for (id, (text, ..)) in state.iter().filter(|(_, e)| e.0.is_none()) {
                // Texts that were accepted as a rule are in two entries.
                let left = state.iter().any(|(other, e)| e.0.is_some() && texts[other] == texts[id]);
                let word = texts[id].split(' ').nth(2).unwrap();
                assert!(left || !holds(&disk, word.as_bytes()), "{text:?} {word}");
            }
        }
        let parts = files(&phones[0].cloud()).keys().filter(|n| n.starts_with("log/")).count();
        assert!(parts < 40, "{parts} files");
    }
}

fn texts(p: &Phone) -> Vec<String> {
    let all = p.store().list(Page { most: 9999, ..Page::default() }).unwrap();
    all.into_iter().rev().map(|e| e.text.unwrap()).collect()
}
fn save(p: &Phone, text: &str) -> Id {
    p.store().save(&[said(text)]).unwrap().ids[0]
}
fn parts(p: &Phone) -> Vec<String> {
    files(&p.cloud()).into_keys().filter(|n| n.starts_with("log/")).collect()
}

#[test]
fn a_forget_says_which_devices_it_has_reached() {
    let mut rng = Rng(1);
    let (mut phones, code) = shared(2);
    let id = save(&phones[0], "the secret is 1234");
    save(&phones[0], "the boat is blue");
    settle_all(&mut phones, &mut rng);
    assert_eq!(texts(&phones[1]), ["the secret is 1234", "the boat is blue"]);

    phones[0].store().forget(&[id]).unwrap();
    let there = |p: &Phone| lines_in(&p.cloud(), &code).iter().any(|(_, l)| l.id == id && l.has_text());
    assert!(there(&phones[0]));
    let done = phones[0].sync();
    // It is out of the folder at once, though the other device has done nothing yet.
    assert!(done.clean && !there(&phones[0]));
    assert_eq!(done.devices.iter().map(|d| d.to_forget).collect::<Vec<_>>(), [0, 1]);
    assert_eq!(texts(&phones[1]).len(), 2);
    upload(&mut phones, 0);
    while download(&mut phones[1], &mut rng) {}
    let done = phones[1].sync();
    assert_eq!((done.new, done.erased, done.clean), (0, 1, true));
    assert!(!holds(&on_disk(phones[1].dir.path()), b"1234"));
    upload(&mut phones, 1);
    while download(&mut phones[0], &mut rng) {}
    let devices = phones[0].store().devices().unwrap();
    assert_eq!(
        devices.iter().map(|d| (&*d.name, d.here, d.to_forget)).collect::<Vec<_>>(),
        [("phone 0", true, 0), ("phone 1", false, 0)]
    );
}

#[test]
fn a_store_that_is_set_back_loses_nothing() {
    let mut rng = Rng(2);
    let (mut phones, code) = shared(2);
    save(&phones[0], "one");
    settle_all(&mut phones, &mut rng);
    // Like a snapshot of a whole computer: the same file, with what it held some time ago.
    let log = phones[0].dir.path().join("store/log.db");
    let set_back = |p: &mut Phone, to: Option<Vec<u8>>| {
        p.store = None;
        let before = fs::read(&log).unwrap();
        if let Some(to) = to {
            fs::write(&log, to).unwrap();
        }
        p.store = Some(open(&p.dir.path().join("store")));
        before
    };
    let then = set_back(&mut phones[0], None);
    for text in ["two", "three"] {
        save(&phones[0], text);
        phones[0].sync();
    }
    set_back(&mut phones[0], Some(then));
    assert_eq!(texts(&phones[0]), ["one"]);
    let ids = ["four", "five", "six"].map(|t| save(&phones[0], t));
    phones[0].store().forget(&[ids[1]]).unwrap();
    upload(&mut phones, 0);
    settle_all(&mut phones, &mut rng);
    same_everywhere(&phones, &code);
    let mut all = texts(&phones[1]);
    all.sort_unstable();
    assert_eq!(all, ["four", "one", "six", "three", "two"]);
    save(&phones[0], "seven");
    settle_all(&mut phones, &mut rng);
    same_everywhere(&phones, &code);
}

#[test]
fn a_folder_that_loses_its_files_gets_them_again() {
    let mut rng = Rng(3);
    let (mut phones, code) = shared(3);
    for i in 0..9 {
        save(&phones[i % 3], &format!("memory {i}"));
        settle_all(&mut phones, &mut rng);
    }
    for i in 0..3 {
        fs::remove_dir_all(phones[i].cloud().join("log")).unwrap();
        fs::create_dir(phones[i].cloud().join("log")).unwrap();
        upload(&mut phones, i);
    }
    settle_all(&mut phones, &mut rng);
    same_everywhere(&phones, &code);
    assert_eq!(texts(&phones[2]).len(), 9);

    // The lines of a device that is gone come from whoever has them.
    let lost = phones.pop().unwrap().store().devices().unwrap()[0].id;
    phones[0].store().remove_device(lost).unwrap();
    fs::remove_dir_all(phones[0].cloud().join("log")).unwrap();
    fs::create_dir(phones[0].cloud().join("log")).unwrap();
    upload(&mut phones, 0);
    settle_all(&mut phones, &mut rng);
    same_everywhere(&phones, &code);
    assert!(phones[0].store().remove_device(phones[0].store().devices().unwrap()[0].id).is_err());
}

#[test]
fn many_small_files_become_few() {
    let mut rng = Rng(4);
    let (mut phones, code) = shared(2);
    for i in 0..100 {
        save(&phones[0], &format!("memory {i}"));
        phones[0].sync();
        assert!(parts(&phones[0]).len() <= 24, "{}", parts(&phones[0]).len());
    }
    let long = "a long text ".repeat(20_000);
    save(&phones[0], &long);
    for i in 0..100 {
        save(&phones[0], &format!("a longer text {i} ").repeat(300));
        phones[0].sync();
    }
    // A full one is 64 kB here.
    let sizes: Vec<usize> = files(&phones[0].cloud()).values().map(Vec::len).collect();
    assert!(sizes.len() < 40 && sizes.iter().filter(|&&s| s > 100_000).count() == 1, "{sizes:?}");
    upload(&mut phones, 0);
    settle_all(&mut phones, &mut rng);
    same_everywhere(&phones, &code);
    assert_eq!(texts(&phones[1]).len(), 201);
}

#[test]
fn a_conversation_stays_in_order_when_its_files_do_not() {
    let (mut phones, _) = shared(2);
    for text in ["one", "two", "three"] {
        save(&phones[0], text);
        phones[0].sync();
    }
    upload(&mut phones, 0);
    let (mut first, mut rest): (Vec<_>, Vec<_>) =
        parts(&phones[0]).into_iter().map(|n| (n, ())).partition(|_| true);
    rest.append(&mut first.split_off(1));
    let bring = |p: &Phone, names: &[(String, ())]| {
        for (n, ()) in names {
            fs::copy(phones[0].cloud().join(n), p.cloud().join(n)).unwrap();
        }
    };
    bring(&phones[1], &rest);
    let done = phones[1].sync();
    assert_eq!((done.new, done.waiting), (0, 2));
    bring(&phones[1], &first);
    let done = phones[1].sync();
    assert_eq!((done.new, done.waiting), (3, 0));
    assert_eq!(texts(&phones[1]), ["one", "two", "three"]);
}

#[test]
fn what_is_not_right_is_noticed() {
    let (phones, code) = shared(2);
    let (a, b) = (phones[0].store(), phones[1].store());
    assert_eq!(
        a.sharing().unwrap().unwrap(),
        Sharing { folder: phones[0].cloud(), code: code.clone(), name: "phone 0".into() }
    );
    // Not a second time, not among other things, and not with a wrong code.
    let why = |r: Result<Sharing>| r.unwrap_err().to_string();
    assert!(why(b.share(&phones[0].cloud(), "x")).contains("already"));
    assert!(why(b.share(phones[0].dir.path(), "x")).contains("something else"));
    assert!(why(b.join(&phones[0].cloud(), &Code::new().to_string(), "x")).contains("another folder"));
    assert!(why(b.join(&phones[0].cloud(), "1234", "x")).contains("mistake"));
    assert!(why(b.join(phones[0].dir.path(), &code.to_string(), "x")).contains("no store"));

    // A file that is damaged, or still on its way, is left alone and read later.
    save(&phones[0], "the boat is blue");
    phones[0].sync();
    let part = &parts(&phones[0])[0];
    let whole = fs::read(phones[0].cloud().join(part)).unwrap();
    for half in [&whole[..100], &whole[..0], &[&whole[1..], &[0]].concat()] {
        fs::write(phones[1].cloud().join(part), half).unwrap();
        let done = phones[1].sync();
        assert_eq!((done.new, done.unreadable), (0, 1));
    }
    // Neither is one under the name of another.
    fs::remove_file(phones[1].cloud().join(part)).unwrap();
    fs::write(phones[1].cloud().join(format!("log/{}.wax", "0".repeat(32))), &whole).unwrap();
    assert_eq!(phones[1].sync().unreadable, 1);
    fs::write(phones[1].cloud().join(part), &whole).unwrap();
    assert_eq!(phones[1].sync().new, 1);

    // The disk with the folder is not there.
    let away = phones[1].dir.path().join("away");
    fs::rename(phones[1].cloud(), &away).unwrap();
    assert!(b.sync(false, &|| true).unwrap_err().to_string().contains("not there"));
    fs::rename(&away, phones[1].cloud()).unwrap();
    assert_eq!(phones[1].sync().unreadable, 1);

    b.stop_sharing().unwrap();
    assert_eq!((b.sharing().unwrap(), texts(&phones[1]).len()), (None, 1));
    assert!(b.sync(false, &|| true).is_err());
    assert_eq!(files(&phones[1].cloud()).keys().filter(|n| n.starts_with("devices/")).count(), 0);
}

#[test]
fn a_copied_store_and_the_original_share_what_they_have() {
    let mut rng = Rng(5);
    let mut phones = vec![Phone::new(), Phone::new()];
    let [one, two] = ["one", "two"].map(|t| save(&phones[0], t));
    phones[1].store = None;
    phones[0].store = None;
    for f in ["store/log.db", "store/lock"] {
        fs::copy(phones[0].dir.path().join(f), phones[1].dir.path().join(f)).unwrap();
    }
    for p in &mut phones {
        p.store = Some(open(&p.dir.path().join("store")));
    }
    // Both correct the same memory, and one of them forgets the other.
    phones[0].store().correct(one, "one, as I know it", Who::User).unwrap();
    let later = phones[1].store().correct(one, "one, as you know it", Who::User).unwrap();
    phones[0].store().correct(two, "two again", Who::User).unwrap();
    phones[1].store().forget(&[two]).unwrap();
    save(&phones[1], "three");
    fs::remove_dir_all(phones[0].cloud()).unwrap();
    let code = phones[0].store().share(&phones[0].cloud(), "phone 0").unwrap().code;
    phones[0].sync();
    upload(&mut phones, 0);
    while download(&mut phones[1], &mut rng) {}
    phones[1].store().join(&phones[1].cloud(), &code.to_string(), "phone 1").unwrap();
    settle_all(&mut phones, &mut rng);
    same_everywhere(&phones, &code);
    let mut all = texts(&phones[0]);
    all.sort_unstable();
    assert_eq!(all, ["one, as you know it", "three"]);
    let history = phones[0].store().history(later).unwrap();
    assert_eq!(history.iter().map(|e| e.current).collect::<Vec<_>>(), [false, false, true]);
}
