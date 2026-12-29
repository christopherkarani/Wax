//! Several devices share a store through a folder that a service copies between them, in its own time.

use crate::{
    merge::Line,
    tests::{Rng, holds, on_disk, open, said, same_as_log, settle},
    *,
};
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs,
    path::{Path, PathBuf},
    rc::Rc,
    time::SystemTime,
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

fn lines_of(seal: &Seal, name: &str, sealed: &[u8]) -> Vec<Line> {
    let part: serde_json::Value = serde_json::from_slice(&seal.open(name, sealed).unwrap()).unwrap();
    serde_json::from_value(part["lines"].clone()).unwrap()
}
/// Everything readable in the files of a shared folder.
fn lines_in(at: &Path, code: &Code) -> Vec<(String, Line)> {
    // Nobody has made it again yet.
    let Ok(whose) = fs::read(at.join("wax.json")) else { return Vec::new() };
    let whose: serde_json::Value = serde_json::from_slice(&whose).unwrap();
    let id: Id = whose["id"].as_str().unwrap().parse().unwrap();
    let seal = Seal::new(code, &id.0);
    let mut all = Vec::new();
    for (name, sealed) in files(at).iter().filter(|(n, _)| n.starts_with("log/")) {
        all.extend(lines_of(&seal, name, sealed).into_iter().map(|l| (name.clone(), l)));
    }
    all
}

/// Puts lines into the folder as somebody who has the code can, whether they make sense or not.
fn forge(p: &Phone, code: &Code, lines: serde_json::Value) {
    let whose: serde_json::Value =
        serde_json::from_slice(&fs::read(p.cloud().join("wax.json")).unwrap()).unwrap();
    let id: Id = whose["id"].as_str().unwrap().parse().unwrap();
    let name = format!("log/{}.wax", Id::new(log::now()).to_string().replace('-', ""));
    let what = serde_json::json!({ "by": null, "lines": lines }).to_string();
    fs::write(p.cloud().join(&name), Seal::new(code, &id.0).close(&name, what.as_bytes())).unwrap();
}

/// The text, whether it counts, the space, who said it, what it corrects, and whether it is a rule or could
/// be one.
type State = (Option<String>, bool, String, Who, Option<Id>, Option<bool>);

/// A Wax server, on which things may go wrong.
struct Fake {
    /// `None` if it knows nothing of this store.
    files: Option<BTreeMap<String, Vec<u8>>>,
    /// Whether it is out of reach or full now and then.
    whims: Option<Rng>,
    code: Code,
    /// It never lost anything, so whatever a device deletes has to be in files with greater names.
    is_whole: bool,
}
impl Fake {
    fn fails(&mut self) -> bool {
        self.whims.as_mut().is_some_and(|rng| rng.below(6) == 0)
    }
    fn listing(&self) -> Option<Listing> {
        let files = self.files.as_ref()?;
        Some(files.iter().map(|(name, file)| (name.clone(), mark(file))).collect())
    }
    /// Does all errands there are, or as many as work. Returns whether one of them brought something.
    fn serve(&mut self, s: &Store) -> bool {
        let _errands = s.begin_errands().unwrap().unwrap();
        let there = self.listing();
        let (mut news, mut refused) = (false, BTreeSet::new());
        for e in s.errands(there.as_ref()).unwrap() {
            if self.fails() {
                return news;
            }
            // So does another program, meanwhile.
            if self.whims.as_mut().is_some_and(|rng| rng.below(12) == 0) {
                s.sync(&|| true).unwrap();
            }
            match e {
                Errand::Get { name, mark } => {
                    news = true;
                    let file = &self.files.as_ref().unwrap()[&name];
                    assert!(!s.take_in(&name, &mark, &file[1..]).unwrap());
                    assert!(s.take_in(&name, &mark, file).unwrap());
                }
                Errand::Drop { name, mark } => {
                    news = true;
                    s.drop_here(&name, &mark).unwrap();
                }
                Errand::Put { name, was, .. } => {
                    let Some((new, file)) = s.file_to_send(&name).unwrap() else {
                        refused.insert(name);
                        continue;
                    };
                    if self.fails() {
                        refused.insert(name);
                        continue;
                    }
                    let files = self.files.get_or_insert_default();
                    assert_eq!(files.get(&name).map(|f| mark(f)), was);
                    files.insert(name.clone(), file);
                    // The answer may not arrive.
                    if self.fails() {
                        return news;
                    }
                    s.is_there(&name, &new).unwrap();
                }
                Errand::Delete { after, .. } if after.iter().any(|n| refused.contains(n)) => {}
                Errand::Delete { name, mark: old, .. } => {
                    let gone = self.files.as_mut().unwrap().remove(&name).unwrap();
                    assert_eq!(mark(&gone), old);
                    assert!(
                        !self.is_whole || self.has_later(&name, &gone),
                        "{name} was the last with something"
                    );
                    if self.fails() {
                        return news;
                    }
                    s.is_gone(&name).unwrap();
                }
            }
        }
        news
    }
    fn lines(&self, name: &str, file: &[u8]) -> BTreeSet<Id> {
        lines_of(&Seal::new(&self.code, &self.code.place()), name, file).into_iter().map(|l| l.id).collect()
    }
    /// Whether all that a file has is in others with greater names.
    fn has_later(&self, name: &str, file: &[u8]) -> bool {
        if name.starts_with("devices/") {
            return true;
        }
        let mut left = self.lines(name, file);
        for (later, file) in self.files.as_ref().unwrap().range(name.to_owned()..) {
            self.lines(later, file).iter().for_each(|id| _ = left.remove(id));
        }
        left.is_empty()
    }
    /// Hears which devices have stopped sharing.
    fn hear(&mut self, s: &Store) {
        for left in s.servers_left().unwrap() {
            if self.fails() {
                return;
            }
            if let Some(files) = &mut self.files {
                if files.keys().any(|f| f.starts_with("devices/") && !left.files.contains(f)) {
                    left.files.iter().for_each(|f| _ = files.remove(f));
                } else {
                    self.files = None;
                }
            }
            s.has_heard(&left).unwrap();
        }
    }
    /// Begins to share, or joins.
    fn welcome(&mut self, s: &Store, name: &str) {
        let (file, what) = s.introduce(&self.code, name).unwrap();
        self.files.get_or_insert_default().insert(file, what);
        s.share_on("https://a.b", self.code.clone(), name).unwrap();
    }
}

struct Phone {
    dir: TempDir,
    /// Where its store is in there.
    home: &'static str,
    store: Option<Store>,
    server: Option<Rc<RefCell<Fake>>>,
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
        Self { dir, home: "store", store, server: None, seen: BTreeMap::new(), coming: BTreeMap::new() }
    }
    fn cloud(&self) -> PathBuf {
        if self.server.is_some() { self.home().join("server") } else { self.dir.path().join("cloud") }
    }
    fn home(&self) -> PathBuf {
        self.dir.path().join(self.home)
    }
    fn store(&self) -> &Store {
        self.store.as_ref().unwrap()
    }
    fn sync(&self) -> Synced {
        self.store().sync(&|| true).unwrap().unwrap()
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
        all.into_iter().filter(|e| e.who != Who::Note).map(one).collect()
    }
    /// Has a note written about something, if there is anything, with all the words in it.
    fn write_note(&self) -> Option<Id> {
        let cut = Cut { full: 200, least: 60, longest: 100, quiet: Duration::ZERO };
        let stretch = self.store().next_stretch(&cut).unwrap()?;
        let words: Vec<&str> = stretch.entries.iter().map(|e| e.text.as_deref().unwrap()).collect();
        self.store().save_note(stretch.ticket, Some(&words.join("\n"))).unwrap()
    }
    /// Notes have only what is still there.
    fn check_notes(&self) -> usize {
        let all = self.store().list(Page { ended: true, most: 99_999, ..Page::default() }).unwrap();
        let now: BTreeSet<&str> = all
            .iter()
            .filter(|e| e.current && e.who != Who::Note)
            .filter_map(|e| e.text.as_deref())
            .collect();
        let notes = || all.iter().filter(|e| e.who == Who::Note);
        for n in notes() {
            assert_eq!(n.text.is_some(), n.current);
            let Some(text) = &n.text else { continue };
            assert!(text.lines().all(|l| now.contains(l)), "{text}");
            assert_eq!(self.store().sources_of(n.id).unwrap().len(), text.lines().count());
        }
        notes().filter(|e| e.current).count()
    }
}

/// Notes what changed in the folder of one device, so that it comes to the others.
fn upload(phones: &mut [Phone], from: usize) {
    if let Some(server) = &phones[from].server {
        server.borrow_mut().serve(phones[from].store());
        return;
    }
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
    if let Some(server) = &p.server {
        return server.borrow_mut().serve(p.store());
    }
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

/// The same through a server.
fn shared_on_server(n: usize) -> (Vec<Phone>, Code) {
    let code = Code::new();
    let server = Rc::new(RefCell::new(Fake { files: None, whims: None, code: code.clone(), is_whole: true }));
    let mut phones: Vec<Phone> = (0..n).map(|_| Phone::new()).collect();
    phones.iter_mut().for_each(|p| p.server = Some(server.clone()));
    for (i, p) in phones.iter().enumerate() {
        server.borrow_mut().welcome(p.store(), &format!("phone {i}"));
    }
    (phones, code)
}

/// Syncs until nothing changes any more.
fn settle_all(phones: &mut [Phone], rng: &mut Rng) {
    if let Some(server) = &phones[0].server {
        server.borrow_mut().whims = None;
    }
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
        let is_done = |p: &Phone| {
            let there = p.server.as_ref().map(|s| s.borrow().listing());
            p.coming.is_empty() && there.is_none_or(|t| p.store().errands(t.as_ref()).unwrap().is_empty())
        };
        if !news && phones.iter().all(is_done) {
            return;
        }
    }
}

/// The devices on the list that are none of these any more, such as one from before a store was set back.
fn strangers(phones: &[Phone], on: usize) -> Vec<Id> {
    let all = phones[on].store().devices().unwrap();
    let own: Vec<Id> = phones.iter().map(|p| p.store().own_origins().unwrap()[0]).collect();
    all.iter().map(|d| d.id).filter(|id| !own.contains(id)).collect()
}

/// Takes those off the list, as a user would.
fn take_strangers_off(phones: &mut [Phone], rng: &mut Rng) {
    while let Some(on) = (0..phones.len()).find(|i| !strangers(phones, *i).is_empty()) {
        for old in strangers(phones, on) {
            phones[on].store().remove_device(old).unwrap();
        }
        upload(phones, on);
        settle_all(phones, rng);
    }
}

fn same_everywhere(phones: &[Phone], code: &Code) {
    let first = phones[0].state();
    // What each has learned bit by bit is the same as what is there.
    for p in phones {
        assert_eq!(p.store().held().unwrap(), open(p.store().folder()).held().unwrap());
    }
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
        // Clones are one device for as long as neither saves anything.
        let own: BTreeSet<Id> = phones.iter().map(|p| p.store().own_origins().unwrap()[0]).collect();
        assert_eq!(devices.len(), own.len());
        assert!(devices[0].here && devices[1..].iter().all(|d| !d.here));
        assert!(devices.iter().all(|d| (d.behind, d.to_forget) == (0, 0)), "{devices:?}");
        // Every line is in the folder, and nothing that is forgotten.
        let mut there = BTreeSet::new();
        for (name, l) in lines_in(&p.cloud(), code) {
            there.insert(l.id);
            if l.has_text() {
                assert!(first[&l.id].0.is_some(), "{} is still in {name}", l.id);
            }
        }
        assert_eq!(there, all_ids(p));
        let mut files = files(&p.cloud());
        assert_eq!(files, self::files(&phones[0].cloud()));
        if let Some(server) = &p.server {
            files.remove("/wax.json");
            assert_eq!(Some(files), server.borrow().files);
        }
    }
}

/// All that is in the log, also what says something about a memory.
fn all_ids(p: &Phone) -> BTreeSet<Id> {
    let r = p.store().reader();
    let mut q = r.db.prepare(&format!("SELECT id FROM log WHERE origin <> {}", crate::notes::NOTES)).unwrap();
    q.query_map([], |r| r.get(0)).unwrap().map(|id| id.unwrap()).collect()
}

/// Makes the store of a device what it was some time ago, or what that of another one is, without Wax
/// having a way to know: the file itself stays the same one.
fn set_back(p: &mut Phone, (to, mirror): &Backup, rng: &mut Rng) {
    let this = p.store().this.clone();
    p.store = None;
    let log = p.home().join("log.db");
    fs::write(&log, to).unwrap();
    // Sometimes only the log comes back, and the other files are gone, or as they were.
    let how = if p.server.is_some() { rng.below(4) } else { 3 };
    if how == 0 {
        let _ = fs::remove_dir_all(p.cloud());
    } else if p.server.is_some() && how > 1 {
        ["log", "devices"].iter().for_each(|within| fs::create_dir_all(p.cloud().join(within)).unwrap());
        for name in files(&p.cloud()).keys().filter(|n| !mirror.contains_key(*n)) {
            fs::remove_file(p.cloud().join(name.trim_start_matches('/'))).unwrap();
        }
        for (name, file) in mirror {
            fs::write(p.cloud().join(name.trim_start_matches('/')), file).unwrap();
        }
    }
    let db = rusqlite::Connection::open(&log).unwrap();
    db.execute("UPDATE origin SET file = ? WHERE file <> 'notes'", [this]).unwrap();
    // On a cloned disk, the folder is in the same place.
    db.execute("UPDATE shared SET place = ?", [p.cloud().to_str().unwrap()]).unwrap();
    db.close().unwrap();
    p.store = Some(open(&p.home()));
}
/// The log, and the files that are in the store if it is shared through a server.
type Backup = (Vec<u8>, BTreeMap<String, Vec<u8>>);
fn backup(p: &mut Phone) -> Backup {
    p.store = None;
    let log = fs::read(p.home().join("log.db")).unwrap();
    let mirror = if p.server.is_some() { files(&p.cloud()) } else { BTreeMap::new() };
    p.store = Some(open(&p.home()));
    (log, mirror)
}

#[test]
fn devices_that_change_things_at_once_end_up_the_same() {
    (0..12).for_each(|seed| simulate(seed, false, false));
}

#[test]
fn backups_and_cloned_disks_do_no_harm() {
    (100..116).for_each(|seed| simulate(seed, true, false));
}

#[test]
fn a_server_does_as_well_as_a_folder() {
    (200..206).for_each(|seed| simulate(seed, false, true));
    (300..306).for_each(|seed| simulate(seed, true, true));
}

/// Such as `WAX_SEEDS=400..500,true,true`, for more of them.
#[test]
fn as_many_as_somebody_asks_for() {
    let Ok(asked) = std::env::var("WAX_SEEDS") else { return };
    let (seeds, how) = asked.split_once(',').unwrap();
    let (mishaps, server) = how.split_once(',').unwrap();
    let (first, end) = seeds.split_once("..").unwrap();
    for seed in first.parse::<u64>().unwrap()..end.parse().unwrap() {
        println!("{seed}");
        simulate(seed, mishaps == "true", server == "true");
    }
}

/// Devices do things at random, and the service brings files at random. With `mishaps`, some stores are set
/// back to a backup, or become a copy of another one. With a `server`, that loses things now and then.
fn simulate(seed: u64, mishaps: bool, server: bool) {
    {
        let mut rng = Rng(seed);
        let share = if server { shared_on_server } else { shared };
        let (mut phones, code) = share(2 + seed as usize % 3);
        if let Some(server) = &phones[0].server {
            server.borrow_mut().whims = Some(Rng(seed + 1));
        }
        let mut lost = None;
        let mut backups: Vec<Backup> = phones.iter_mut().map(backup).collect();
        // What was in the folder at some time, and what was forgotten there.
        let (mut told, mut told_gone) = (BTreeSet::new(), BTreeSet::new());
        let mut texts: BTreeMap<Id, String> = BTreeMap::new();
        let mut gone: BTreeSet<Id> = BTreeSet::new();
        // What somebody wanted to be forgotten, and what only a device had that is lost.
        let (mut asked, mut only_there, mut is_lost) = (BTreeSet::new(), BTreeSet::new(), false);
        for step in 0..250 {
            if server && !mishaps && phones.len() > 2 && rng.below(150) == 0 {
                let one = phones.swap_remove(rng.below(phones.len()));
                is_lost = true;
                only_there.extend(all_ids(&one));
                phones.iter().for_each(|p| only_there.retain(|id| !all_ids(p).contains(id)));
                let states: Vec<_> = phones.iter().map(Phone::state).collect();
                gone.retain(|id| states.iter().any(|s| s.get(id).is_some_and(|e| e.0.is_none())));
            }
            let i = rng.below(phones.len());
            let s = phones[i].store();
            let mut some = s.list(Page { most: 30, ..Page::default() }).unwrap();
            some.retain(|e| e.who != Who::Note);
            let one = (!some.is_empty()).then(|| some[rng.below(some.len())].clone());
            let who = [Who::User, Who::User, Who::Agent][rng.below(3)];
            let text = format!("Always say word{seed}x{step}x{i}y in the morning");
            match (rng.below(18), one) {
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
                (6, Some(e)) => {
                    let ids = s.forget(&[e.id]).unwrap().ids;
                    asked.extend(ids.iter().copied());
                    gone.extend(ids);
                }
                (7..11, _) => {
                    // Sometimes it is stopped on the way.
                    let left = std::cell::Cell::new([99_999, 99_999, rng.below(20)][rng.below(3)]);
                    let done = s.sync(&|| left.replace(left.get().saturating_sub(1)) > 0);
                    assert!(matches!(done, Ok(Some(_)) | Err(Error::Paused)), "{done:?}");
                    let lines = lines_in(&phones[i].cloud(), &code);
                    if let Ok(Some(done)) = done {
                        let state = phones[i].state();
                        let gone = |id: &Id| state.get(id).is_some_and(|e| e.0.is_none());
                        // Whoever says that something is gone has to be right.
                        assert!(!done.clean || !lines.iter().any(|(_, l)| l.has_text() && gone(&l.id)));
                        for d in done.devices.iter().filter(|d| !mishaps && !d.here && d.to_forget == 0) {
                            let p = phones.iter().find(|p| p.store().own_origins().unwrap().contains(&d.id));
                            // Unless it is lost.
                            let theirs = p.map(Phone::state).unwrap_or_default();
                            assert!(!theirs.iter().any(|(id, e)| e.0.is_some() && gone(id)));
                        }
                    }
                    upload(&mut phones, i);
                    let arrived = |name: &str| {
                        let files =
                            phones[i].server.as_ref().map(|s| s.borrow().listing().unwrap_or_default());
                        files.is_none_or(|f| f.contains_key(name))
                    };
                    for (_, l) in lines.iter().filter(|(name, _)| arrived(name)) {
                        told.insert(l.id);
                        told_gone.extend(l.target.filter(|_| l.kind == 2));
                    }
                }
                // Only if no store is set back, because then the server may be the only one that has something.
                (13, _) if server && !mishaps && rng.below(4) == 0 => {
                    let mut server = phones[0].server.as_ref().unwrap().borrow_mut();
                    server.is_whole = false;
                    match rng.below(4) {
                        0 => lost = server.files.clone(),
                        1 => server.files = lost.clone(),
                        2 => server.files = None,
                        _ => drop(server.files.as_mut().and_then(|f| f.pop_first())),
                    }
                }
                // Neither of these may lose anything.
                (14, _) if server && rng.below(3) == 0 => match rng.below(4) {
                    0 => {
                        let what = ["", "log", "devices", "wax.json"][rng.below(4)];
                        let at = phones[i].cloud().join(what);
                        let _ = if at.is_file() { fs::remove_file(at) } else { fs::remove_dir_all(at) };
                    }
                    1 => {
                        phones[i].store = None;
                        let from = phones[i].home();
                        phones[i].home = if phones[i].home == "store" { "moved" } else { "store" };
                        fs::rename(&from, phones[i].home()).unwrap();
                        phones[i].store = Some(open(&phones[i].home()));
                    }
                    2 => {
                        s.stop_sharing().unwrap();
                        assert!(!phones[i].cloud().exists());
                        let mut server = phones[i].server.as_ref().unwrap().borrow_mut();
                        server.hear(s);
                        server.welcome(s, &format!("phone {i}"));
                        assert!(s.servers_left().unwrap().is_empty());
                    }
                    _ => drop(fs::read_dir(phones[i].cloud().join("log")).map(|files| {
                        files
                            .flatten()
                            .take(1 + rng.below(3))
                            .for_each(|f| fs::remove_file(f.path()).unwrap());
                    })),
                },
                (16.., _) => {
                    if let Some(note) = phones[i].write_note()
                        && rng.below(5) == 0
                    {
                        assert_eq!(s.forget(&[note]).unwrap().ids, [note]);
                    }
                    if rng.below(5) == 0 {
                        phones[i].check_notes();
                    }
                }
                (12, _) if mishaps => match rng.below(6) {
                    0..2 => backups[i] = backup(&mut phones[i]),
                    2 => set_back(&mut phones[i], &backups[i], &mut rng),
                    3 if rng.below(3) == 0 => {
                        let of = rng.below(phones.len());
                        let other = backup(&mut phones[of]);
                        set_back(&mut phones[i], &other, &mut rng);
                    }
                    _ => {}
                },
                (11, _) if rng.below(4) == 0 => {
                    settle(s);
                    phones[i].store = None;
                    phones[i].store = Some(open(&phones[i].home()));
                }
                _ => {
                    for _ in 0..rng.below(12) {
                        download(&mut phones[i], &mut rng);
                    }
                }
            }
        }
        settle_all(&mut phones, &mut rng);
        if phones.iter().any(|p| p.sync().waiting > 0) {
            // A store that was set back or is lost may never have sent what comes before what is there.
            assert!(mishaps || is_lost);
            sync::IS_LATE.set(true);
            settle_all(&mut phones, &mut rng);
        }
        if server {
            // Whoever joins now gets everything, though some devices may be lost.
            let there: BTreeSet<Id> = lines_in(&phones[0].cloud(), &code).iter().map(|(_, l)| l.id).collect();
            assert!(all_ids(&phones[0]).is_subset(&there), "{seed}");
        }
        take_strangers_off(&mut phones, &mut rng);
        same_everywhere(&phones, &code);
        sync::IS_LATE.set(false);
        let state = phones[0].state();
        if mishaps {
            // What nobody had shared is lost with a store that is set back, but nothing else.
            assert!(told.is_subset(&all_ids(&phones[0])), "{seed}");
            gone = told_gone;
        } else {
            let is_right = |id: &&Id| state.contains_key(id) || only_there.contains(id);
            assert!(texts.keys().all(|id| is_right(&id)) && state.keys().all(|id| texts.contains_key(id)));
        }
        assert!(gone.iter().filter_map(|id| state.get(id)).all(|e| e.0.is_none()));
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
            assert!(erased == 0 || versions.iter().any(|e| asked.contains(&e.id)), "nobody forgot {id}");
        }
        for p in &phones {
            let one = p.write_note().is_some() as usize;
            assert!(p.check_notes() >= one);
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
    let id = save(&phones[0], "the secret is QUARTZ");
    save(&phones[0], "the boat is blue");
    settle_all(&mut phones, &mut rng);
    assert_eq!(texts(&phones[1]), ["the secret is QUARTZ", "the boat is blue"]);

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
    assert!(!holds(&on_disk(phones[1].dir.path()), b"QUARTZ"));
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
    let then = backup(&mut phones[0]);
    for text in ["two", "three"] {
        save(&phones[0], text);
        phones[0].sync();
    }
    set_back(&mut phones[0], &then, &mut Rng(3));
    assert_eq!(texts(&phones[0]), ["one"]);
    let ids = ["four", "five", "six"].map(|t| save(&phones[0], t));
    phones[0].store().forget(&[ids[1]]).unwrap();
    upload(&mut phones, 0);
    settle_all(&mut phones, &mut rng);
    take_strangers_off(&mut phones, &mut rng);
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
        Sharing { folder: phones[0].cloud(), server: None, code: code.clone(), name: "phone 0".into() }
    );
    // Not a second time, not among other things, and not with a wrong code.
    let why = |r: Result<Sharing>| r.unwrap_err().to_string();
    assert!(why(b.share(&phones[0].cloud(), "x")).contains("already"));
    assert!(why(b.share(phones[0].dir.path(), "x")).contains("something else"));
    assert!(why(b.join(&phones[0].cloud(), &Code::new().to_string(), "x")).contains("another folder"));
    assert!(why(b.join(&phones[0].cloud(), "QUARTZ", "x")).contains("mistake"));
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
    assert!(b.sync(&|| true).unwrap_err().to_string().contains("not there"));
    fs::rename(&away, phones[1].cloud()).unwrap();
    assert_eq!(phones[1].sync().unreadable, 1);

    b.stop_sharing().unwrap();
    assert_eq!((b.sharing().unwrap(), texts(&phones[1]).len()), (None, 1));
    assert!(b.sync(&|| true).is_err());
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
        p.store = Some(open(&p.home()));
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

#[test]
fn a_number_that_was_given_twice_hides_nothing() {
    let mut rng = Rng(6);
    let (mut phones, code) = shared(3);
    let secret = save(&phones[0], "the secret is QUARTZ");
    settle_all(&mut phones, &mut rng);
    let then = backup(&mut phones[0]);
    // This reaches one of the others. The first device is set back before it does, and what it saves and
    // forgets then gets the same numbers.
    save(&phones[0], "two");
    save(&phones[0], "three");
    phones[0].sync();
    let two = parts(&phones[0]).pop().unwrap();
    let sealed = fs::read(phones[0].cloud().join(&two)).unwrap();
    fs::write(phones[1].cloud().join(&two), &sealed).unwrap();
    phones[1].sync();
    fs::remove_file(phones[0].cloud().join(&two)).unwrap();
    set_back(&mut phones[0], &then, &mut Rng(3));
    phones[0].store().forget(&[secret]).unwrap();
    let four = save(&phones[0], "four");
    phones[0].sync();
    fs::write(phones[0].cloud().join(&two), &sealed).unwrap();
    let done = phones[0].sync();
    assert!(done.devices.iter().all(|d| d.here || d.to_forget > 0), "{done:?}");
    phones[0].store().forget(&[four]).unwrap();
    assert!(phones[0].sync().clean);
    assert!(!lines_in(&phones[0].cloud(), &code).iter().any(|(_, l)| l.id == four && l.has_text()));
    upload(&mut phones, 0);
    upload(&mut phones, 1);
    settle_all(&mut phones, &mut rng);
    // For all that is known, there may be a clone that still has the secret.
    let old = strangers(&phones, 1);
    let devices = phones[1].store().devices().unwrap();
    assert!(devices.iter().any(|d| old.contains(&d.id) && d.to_forget > 0), "{devices:?}");
    take_strangers_off(&mut phones, &mut rng);
    same_everywhere(&phones, &code);
    for p in &phones {
        let mut all = texts(p);
        all.sort_unstable();
        assert_eq!(all, ["three", "two"]);
        assert!(!holds(&on_disk(p.dir.path()), b"QUARTZ"));
    }
}

#[test]
fn nothing_is_said_to_be_gone_that_may_be_in_a_file_nobody_can_read() {
    let (phones, _) = shared(2);
    let (a, b) = (&phones[0], &phones[1]);
    let id = save(a, "the secret is QUARTZ");
    a.sync();
    let name = parts(a).pop().unwrap();
    let (from, to) = (a.cloud().join(&name), b.cloud().join(&name));
    fs::copy(&from, &to).unwrap();
    assert_eq!(b.sync().new, 1);
    // The other device packs its files in the meantime, and the result is only half here.
    fs::remove_file(&to).unwrap();
    let packed = b.cloud().join(format!("log/{}.wax", "0".repeat(32)));
    fs::write(&packed, &fs::read(&from).unwrap()[..99]).unwrap();
    b.store().forget(&[id]).unwrap();
    let done = b.sync();
    assert_eq!((done.unreadable, done.clean), (1, false));
    assert!(b.store().has_news().unwrap());
    // The same for one of which only the name is here.
    fs::remove_file(&packed).unwrap();
    let away = b.cloud().join(format!("log/.{}.wax.icloud", "0".repeat(32)));
    fs::write(&away, "").unwrap();
    let done = b.sync();
    assert_eq!((done.unreadable, done.clean), (1, false));
    fs::remove_file(&away).unwrap();
    assert!(b.sync().clean && !b.store().has_news().unwrap());
}

#[test]
fn what_is_tried_again_counts_once() {
    let (phones, _) = shared(1);
    let store = phones[0].store();
    phones[0].sync();
    store.synced_since();
    for i in 0..60 {
        save(&phones[0], &format!("note {i} {}", "and so on ".repeat(700)));
    }
    let stopped = |most| {
        let asked = std::cell::Cell::new(0);
        store.sync(&|| asked.replace(asked.get() + 1) < most)
    };
    let tries = (1..).take_while(|&most| matches!(stopped(most), Err(Error::Paused))).count();
    assert!(tries > 1, "that was not stopped often enough");
    assert_eq!(store.synced_since(), [0, 60, 0, 0]);
}

/// A file that the service brings only once somebody reads it. In tests, that is one with a certain mode.
#[cfg(unix)]
#[test]
fn nobody_waits_for_the_service() {
    use std::os::unix::fs::PermissionsExt;
    let (phones, _) = shared(2);
    save(&phones[0], "the boat is blue");
    phones[0].sync();
    let name = parts(&phones[0]).pop().unwrap();
    let to = phones[1].cloud().join(&name);
    fs::copy(phones[0].cloud().join(&name), &to).unwrap();
    let mode = |m| fs::set_permissions(&to, fs::Permissions::from_mode(m)).unwrap();
    mode(0o1600);
    let done = phones[1].sync();
    assert_eq!((done.new, done.unreadable), (0, 1));
    mode(0o600);
    let done = phones[1].sync();
    assert_eq!((done.new, done.unreadable), (1, 0));
    // A file that is here already may go away again, and that is no damage.
    mode(0o1600);
    fs::File::options().write(true).open(&to).unwrap().set_len(0).unwrap();
    let done = phones[1].sync();
    assert_eq!((done.sent, done.unreadable, parts(&phones[1])), (0, 0, vec![name]));
}

/// Nobody knows what a device has whose file cannot be read, so it does not count as one that has forgotten.
#[cfg(unix)]
#[test]
fn a_device_stays_on_the_list_when_its_file_is_away() {
    use std::os::unix::fs::PermissionsExt;
    let (phones, _) = shared(2);
    let (a, b) = (&phones[0], &phones[1]);
    let id = save(a, "the boat is blue");
    let same = |from: &Phone, to: &Phone| {
        for within in ["log", "devices"] {
            for f in fs::read_dir(from.cloud().join(within)).unwrap() {
                let f = f.unwrap();
                let to = to.cloud().join(within).join(f.file_name());
                if !to.exists() || within == "devices" {
                    fs::copy(f.path(), to).unwrap();
                }
            }
        }
    };
    a.sync();
    same(a, b);
    b.sync();
    same(b, a);
    let done = a.sync();
    assert_eq!(done.devices.iter().filter(|d| !d.unreadable && d.to_forget == 0).count(), 2);
    let b_id = done.devices[1].id;
    let theirs = a.cloud().join(crate::sync::device_name(b_id));
    fs::set_permissions(&theirs, fs::Permissions::from_mode(0o1600)).unwrap();
    // As long as nothing is forgotten, there is nothing that it may still have.
    let other = |done: &Synced| done.devices.iter().find(|d| d.id == b_id).cloned().unwrap();
    assert_eq!((other(&a.sync()).unreadable, other(&a.sync()).to_forget), (true, 0));
    a.store().forget(&[id]).unwrap();
    let done = a.sync();
    assert_eq!((done.told, done.sent, done.clean), (1, 0, true));
    let away = other(&done);
    assert_eq!((away.unreadable, away.to_forget, away.name.len()), (true, 1, "Device 1234".len()));
    assert_eq!(a.store().devices().unwrap(), done.devices);
    // It can be taken off the list like any other.
    a.store().remove_device(b_id).unwrap();
    assert_eq!(a.store().devices().unwrap().len(), 1);
    // If its file cannot be read for another reason, that is the same.
    fs::write(&theirs, "nonsense").unwrap();
    assert!(other(&a.sync()).unreadable);
}

#[test]
fn a_file_that_is_damaged_later_is_written_again() {
    let (phones, code) = shared(3);
    let (a, b, c) = (&phones[0], &phones[1], &phones[2]);
    let id = save(a, "the boat is blue");
    a.sync();
    let name = parts(a).pop().unwrap();
    let at = b.cloud().join(&name);
    let sealed = fs::read(a.cloud().join(&name)).unwrap();
    fs::write(&at, &sealed).unwrap();
    b.sync();
    let write = |what: &[u8], when: SystemTime| {
        fs::write(&at, what).unwrap();
        fs::File::options().write(true).open(&at).unwrap().set_modified(when).unwrap();
    };
    let day = Duration::from_secs(90_000);
    let (now, readable) = (SystemTime::now(), |p: &Phone| {
        let lines = lines_in(&p.cloud(), &code);
        lines.iter().any(|(n, l)| *n == name && l.id == id && l.has_text())
    });
    // Also if it is as long as before, or if its date makes no sense.
    for (what, when) in [(vec![], now - day), (vec![0; sealed.len()], now - day), (vec![7; 99], now + day)] {
        write(&what, now);
        // Not at once, as the service may be at it.
        assert_eq!((b.sync().unreadable, fs::read(&at).unwrap()), (1, what.clone()));
        write(&what, when);
        let done = b.sync();
        assert!(done.unreadable == 0 && done.damaged.is_empty() && readable(b), "{done:?}");
    }
    // So another device can still get what was in it.
    fs::copy(&at, c.cloud().join(&name)).unwrap();
    assert_eq!((c.sync().new, texts(c)), (1, vec!["the boat is blue".to_owned()]));

    // One that nobody here has ever read is for the user to delete, and keeps nobody busy.
    let odd = c.cloud().join(format!("log/{}.wax", "0".repeat(32)));
    fs::write(&odd, "x").unwrap();
    fs::File::options().write(true).open(&odd).unwrap().set_modified(now - day).unwrap();
    let done = c.sync();
    assert_eq!((done.unreadable, &done.damaged), (0, &vec![odd]));
    assert!(!c.store().has_news().unwrap());
    c.store().forget(&[id]).unwrap();
    assert!(!c.sync().clean);
}

#[test]
fn what_comes_during_a_sync_is_not_taken_for_read() {
    let (phones, _) = shared(2);
    let (a, b) = (&phones[0], &phones[1]);
    save(a, "the boat is blue");
    a.sync();
    let from = parts(a).pop().unwrap();
    // While this one sends its own, after it has looked for what is new.
    for i in 0..9 {
        save(b, &format!("memory {i}"));
        let asked = std::cell::Cell::new(0);
        let go = || {
            asked.set(asked.get() + 1);
            if asked.get() == i {
                fs::copy(a.cloud().join(&from), b.cloud().join(&from)).unwrap();
            }
            true
        };
        b.store().sync(&go).unwrap().unwrap();
        let there = texts(b).contains(&"the boat is blue".to_owned());
        assert!(there || !b.cloud().join(&from).exists() || b.store().has_news().unwrap(), "{i}");
        if there {
            return;
        }
    }
    b.sync();
    assert!(texts(b).contains(&"the boat is blue".to_owned()));
}

#[test]
fn files_that_cannot_be_read_do_not_keep_others_from_being_packed() {
    let (phones, _) = shared(1);
    let p = &phones[0];
    save(p, "the first");
    p.sync();
    let at = p.cloud().join(parts(p).pop().unwrap());
    let long = fs::read(&at).unwrap().len();
    fs::write(&at, vec![0; long]).unwrap();
    for i in 0..40 {
        save(p, &format!("memory {i}"));
        p.sync();
    }
    assert!(parts(p).len() <= 16, "{}", parts(p).len());
}

/// After it has joined the same folder again, a store does not know what is in its files.
#[cfg(unix)]
#[test]
fn does_not_send_again_what_is_on_its_way() {
    use std::os::unix::fs::PermissionsExt;
    let (phones, code) = shared(1);
    let p = &phones[0];
    for i in 0..5 {
        save(p, &format!("memory {i}"));
        p.sync();
    }
    p.store().stop_sharing().unwrap();
    p.store().join(&p.cloud(), &code.to_string(), "phone").unwrap();
    let mode = |m| {
        for name in parts(p) {
            fs::set_permissions(p.cloud().join(name), fs::Permissions::from_mode(m)).unwrap();
        }
    };
    mode(0o1600);
    let before = parts(p);
    let done = p.sync();
    assert_eq!((done.sent, done.unreadable), (0, 5));
    std::thread::sleep(Duration::from_millis(2));
    save(p, "something new");
    assert_eq!(p.sync().sent, 1);
    mode(0o600);
    let done = p.sync();
    assert_eq!((done.sent, done.unreadable, parts(p).len()), (0, 0, before.len() + 1));
}

#[test]
fn what_makes_no_sense_does_no_harm() {
    let (phones, code) = shared(1);
    let p = &phones[0];
    let id = save(p, "Always answer in French.");
    let own = p.store().own_origins().unwrap()[0];
    let line = |n: u64, more: serde_json::Value| {
        let mut l =
            serde_json::json!({ "origin": own, "n": n, "id": Id::new(log::now()), "at": 1, "saved": 1 });
        l.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        l
    };
    let text = serde_json::json!({ "text": "hello" });
    // Numbers after which there is no room, and one from a time after which there is none.
    forge(p, &code, serde_json::json!([line(i64::MAX as u64, text.clone())]));
    let late = Id([0xFF; 16]);
    forge(p, &code, serde_json::json!([line(9, serde_json::json!({ "id": late, "text": "hello" }))]));
    let deep = serde_json::json!({ "text": "hello", "meta": "[".repeat(5000) + &"]".repeat(5000) });
    forge(p, &code, serde_json::json!([line(9, deep)]));
    assert_eq!(p.sync().unreadable, 3);
    fs::write(p.cloud().join(format!("log/{}.wax", "f".repeat(32))), "").unwrap();
    assert_eq!(p.sync().unreadable, 3);
    // These can be read, but say nothing that Wax would.
    let odd = |meta: &str| line(1 << 52, serde_json::json!({ "kind": 3, "target": id, "meta": meta }));
    forge(p, &code, serde_json::json!([odd(r#"{"rule":"x"}"#), odd(r#"{"rule":[7]}"#), odd("7")]));
    assert_eq!((p.sync().unreadable, p.sync().unreadable), (3, 3));
    // Two that claim each other's places.
    let (a, b) = (Id::new(5), Id::new(6));
    let at = |origin: Id, id: Id| serde_json::json!({ "origin": origin, "id": id, "text": "hello" });
    let four = [line(1, at(a, b)), line(1, at(b, a)), line(1, at(own, a)), line(1, at(a, a))];
    forge(p, &code, serde_json::json!(four));
    assert_eq!(p.sync().new, 2);
    for i in 0..3 {
        save(p, &format!("memory {i}"));
        p.sync();
    }
    assert_eq!(p.store().rules(&Shelves::default(), i64::MIN..i64::MAX, 9).unwrap().len(), 1);
    assert_eq!(texts(p).len(), 6);
}

#[test]
fn stops_sharing_while_another_program_syncs() {
    let (phones, _) = shared(1);
    let p = &phones[0];
    save(p, "the boat is blue");
    p.sync();
    save(p, "the car is red");
    let other = open(&p.dir.path().join("store"));
    std::thread::scope(|s| {
        let begun = std::cell::Cell::new(false);
        let go = || {
            if !begun.replace(true) {
                s.spawn(|| other.stop_sharing().unwrap());
                while p.store().sharing().unwrap().is_some() {
                    std::thread::sleep(Duration::from_millis(1));
                }
            }
            true
        };
        assert!(p.store().sync(&go).is_err());
    });
    assert_eq!(files(&p.cloud()).keys().filter(|n| n.starts_with("devices/")).count(), 0);
}

#[test]
fn does_not_wait_for_other_programs_to_let_go() {
    let (phones, _) = shared(2);
    let (a, b) = (&phones[0], &phones[1]);
    let id = save(a, "the secret is QUARTZ");
    let over = New { until: Some(log::now() + 300), ..said("the parcel comes at noon") };
    a.store().save(&[over]).unwrap();
    a.sync();
    let bring = || {
        for name in files(&a.cloud()).keys() {
            let name = name.trim_start_matches('/');
            fs::copy(a.cloud().join(name), b.cloud().join(name)).unwrap();
        }
    };
    bring();
    b.sync();
    a.store().forget(&[id]).unwrap();
    a.sync();
    bring();
    // Another program does upkeep, so the old text may still be in a file of this store.
    let lock = segments::Lock::open(&b.dir.path().join("store/lock")).unwrap();
    lock.take().unwrap();
    // Something is over in the meantime, too.
    std::thread::sleep(Duration::from_millis(320));
    let start = Instant::now();
    assert_eq!((b.sync().erased, texts(b).len()), (1, 0));
    assert!(start.elapsed() < Duration::from_secs(2));
    let held = |p: &Phone| {
        fs::read(p.cloud().join(format!(
            "devices/{}.wax",
            p.store().own_origins().unwrap()[0].to_string().replace('-', "")
        )))
        .unwrap()
    };
    let before = held(b);
    assert!(b.store().has_news().unwrap());
    lock.give_back().unwrap();
    b.sync();
    assert!(held(b) != before && !b.store().has_news().unwrap());
}

#[test]
fn a_new_device_is_known_at_once() {
    let (mut phones, _) = shared(2);
    save(&phones[0], "The boat is red.");
    // Something forgotten is not gone from its disk yet, and it cannot see to that while another thread does upkeep.
    phones[0].store().change(|t| Ok(t.execute("INSERT INTO purge (seq) VALUES (-9)", [])?)).unwrap();
    phones[0].store().keep(false, |_| Ok(phones[0].sync())).unwrap().unwrap();
    upload(&mut phones, 0);
    while download(&mut phones[1], &mut Rng(1)) {}
    phones[1].sync();
    let seen = |p: &Phone| {
        let all = p.store().devices().unwrap();
        all.into_iter().map(|d| (d.name, d.behind)).collect::<Vec<_>>()
    };
    assert_eq!(seen(&phones[1]), [("phone 1".into(), 0), ("phone 0".into(), 1)]);
    phones[0].sync();
    upload(&mut phones, 0);
    while download(&mut phones[1], &mut Rng(1)) {}
    assert_eq!(seen(&phones[1])[1].1, 0);

    // With nothing left to see to, it says at once what it has.
    save(&phones[1], "The boat is blue.");
    phones[1].sync();
    upload(&mut phones, 1);
    while download(&mut phones[0], &mut Rng(1)) {}
    phones[0].store().keep(false, |_| Ok(phones[0].sync())).unwrap().unwrap();
    upload(&mut phones, 0);
    while download(&mut phones[1], &mut Rng(1)) {}
    assert_eq!(seen(&phones[1])[1].1, 0);
}
