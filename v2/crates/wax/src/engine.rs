//! The store and the model together, and the thread that keeps the index up to date.

use crate::{
    Reader, server,
    sharing::{FIRST, OFTEN, QUIET, SILENT, SOON},
    teams::{self, Membership},
};
use std::{
    collections::{HashMap, HashSet},
    ops::{Range, RangeInclusive},
    panic::{AssertUnwindSafe, catch_unwind},
    path::{Path, PathBuf},
    sync::{
        Arc, Condvar, Mutex, MutexGuard, Weak,
        atomic::{AtomicBool, Ordering},
    },
    thread::JoinHandle,
    time::{Duration, Instant},
};
use wax_store::{
    Entry, Error, Forgotten, Id, Moment, New, Page, Place, Result, Rule, Saved, Shelves, Stats, Store,
    Synced, Todo, Who,
};

const ALL: RangeInclusive<u64> = 0..=u64::MAX;
/// Text the background thread takes on at once, in bytes. A search may have to wait for it.
const BATCH: usize = 1 << 15;
/// Text that a search reads itself at once, and a text that others do not have to wait for.
const SHORT: usize = 1 << 14;
pub(crate) const MISTAKE: &str = "something is wrong in Wax itself; please report it";
/// In a browser there is one thread and one program. What is done in the background elsewhere is done
/// there by [`Wax::settle`], which is to be called whenever there is time.
pub(crate) const ALONE: bool = cfg!(target_family = "wasm");

/// An open store of memories. Any number of threads may use it at once, and so may other programs.
///
/// Closing it does not wait for new texts to be read by the model. They are saved, and whichever
/// program opens the store next reads them.
pub struct Wax {
    pub(crate) shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
}

pub(crate) struct Shared {
    /// Nothing after a pause, until somebody needs it again.
    store: Mutex<Option<Arc<Store>>>,
    place: Place,
    pub folder: PathBuf,
    /// How long to wait for another program that is writing, if not as long as usual.
    pub patience: Option<Duration>,
    /// Nobody may begin to use it. Those of the teams have the same one.
    paused: Arc<AtomicBool>,
    /// The user's own store, which is this one unless it is that of a team.
    pub above: Weak<Shared>,
    /// The team whose store this is, unless it is the user's own, which knows those of all teams.
    pub team: Option<Membership>,
    pub teams: Mutex<Vec<Arc<Wax>>>,
    /// Stores of teams that the user is just joining.
    pub entering: Mutex<Vec<Weak<Wax>>>,
    /// How far this store and that of each team had come when somebody last [looked](Self::follow) what has to go.
    pub followed: Mutex<HashMap<u64, (u64, u64)>>,
    pub reader: Arc<Reader>,
    pub threads: usize,
    state: Mutex<State>,
    changed: Condvar,
    /// The same as in the state, for looking at it often.
    closing: AtomicBool,
    seen: Mutex<Option<server::Seen>>,
}

struct State {
    /// Entries that a thread of this program is reading now.
    taken: HashSet<u64>,
    /// How often a thread has finished such reading.
    finished: u64,
    /// How many threads wait for everything to be read.
    waiting: usize,
    /// Something was saved, or changed, since the background thread last looked.
    news: bool,
    closing: bool,
    /// Text that one thread reads in a second, in bytes, as far as known.
    speed: f64,
    is_measured: bool,
    /// How many passages the model could not read.
    failed: usize,
    /// What went wrong the last time the background thread did something, if it did.
    trouble: Option<String>,
    /// What is wrong with the store of a team: why it cannot be opened, or if it is this one, why it cannot be used.
    team_trouble: Option<String>,
    /// The same for sharing with other devices.
    sharing_trouble: Option<String>,
    /// When the background thread last shared, and when it will next.
    shared: Option<Instant>,
    share: Instant,
    /// Something was not there yet the last time, or did not work.
    unfinished: bool,
    /// When something was last shared or saved.
    stirred: Instant,
    /// Whether a thread shares now. It does not keep the background thread from reading what is new.
    is_sharing: bool,
    sharer: Option<JoinHandle<()>>,
    /// When to tell servers again that this store is not shared through them any more, if some have not heard it.
    goodbye: Instant,
}

impl Wax {
    /// Opens the store in `folder`, or makes one if there is none.
    pub fn open(folder: &Path, reader: Arc<Reader>) -> Result<Self> {
        teams::is_own(folder)?;
        teams::clear(folder);
        Self::with(Store::open(folder, reader.codes())?, reader, None, Arc::default(), None, None)
    }

    /// The same, for someone who would rather go without than wait long: whatever is done with the
    /// store fails if another program is writing all through `patience`.
    pub fn open_for(folder: &Path, reader: Arc<Reader>, patience: Duration) -> Result<Self> {
        teams::is_own(folder)?;
        let store = Store::open_for(folder, reader.codes(), patience)?;
        Self::with(store, reader, Some(patience), Arc::default(), None, None)
    }

    /// Opens the store of a team, or makes one.
    pub(crate) fn for_team(folder: &Path, own: &Shared, team: Membership) -> Result<Self> {
        let codes = own.reader.codes();
        let store = match own.patience {
            Some(patience) => Store::open_for(folder, codes, patience)?,
            None => Store::open(folder, codes)?,
        };
        let above = Some(own.above.clone());
        Self::with(store, own.reader.clone(), own.patience, own.paused.clone(), Some(team), above)
    }

    fn with(
        store: Store,
        reader: Arc<Reader>,
        patience: Option<Duration>,
        paused: Arc<AtomicBool>,
        team: Option<Membership>,
        above: Option<Weak<Shared>>,
    ) -> Result<Self> {
        let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
        let state = Mutex::new(State {
            taken: HashSet::new(),
            finished: 0,
            waiting: 0,
            news: true,
            closing: false,
            speed: 10e3,
            is_measured: false,
            failed: 0,
            trouble: None,
            team_trouble: None,
            sharing_trouble: None,
            shared: None,
            share: Instant::now() + FIRST,
            unfinished: false,
            stirred: Instant::now(),
            is_sharing: false,
            sharer: None,
            goodbye: Instant::now(),
        });
        let shared = Arc::new_cyclic(|this| Shared {
            place: store.place(),
            folder: store.folder().into(),
            patience,
            store: Mutex::new(Some(Arc::new(store))),
            paused,
            above: above.unwrap_or_else(|| this.clone()),
            team,
            teams: Mutex::default(),
            entering: Mutex::default(),
            followed: Mutex::default(),
            reader,
            threads,
            state,
            changed: Condvar::new(),
            closing: AtomicBool::new(false),
            seen: Mutex::new(None),
        });
        let work = || {
            let shared = shared.clone();
            std::thread::Builder::new().name("wax".into()).spawn(move || shared.work())
        };
        let worker = if ALONE { None } else { Some(work()?) };
        Ok(Self { shared, worker })
    }

    /// Saves one memory. It is on disk when this returns.
    pub fn remember(&self, new: New) -> Result<Id> {
        Ok(self.remember_all(&[new])?.ids[0])
    }
    /// Saves many at once, all or none. Much quicker than one by one.
    pub fn remember_all(&self, all: &[New]) -> Result<Saved> {
        if all.iter().any(|n| n.key.as_deref().is_some_and(teams::is_ours)) {
            return Err(Error::Invalid("only Wax itself makes keys that begin with shared: or team:"));
        }
        self.save(all)
    }
    pub(crate) fn save(&self, all: &[New]) -> Result<Saved> {
        let s = &self.shared;
        let saved = if s.team.is_some() {
            let noted = |n: &New| Ok(New { meta: s.notes(n.meta.as_deref())?, ..n.clone() });
            let mut saved = s.store()?.save(&all.iter().map(noted).collect::<Result<Vec<_>>>()?)?;
            saved.ids.iter_mut().for_each(|id| *id = s.masked(*id));
            saved
        } else {
            s.store()?.save(all)?
        };
        s.wake();
        Ok(saved)
    }
    /// Replaces the text of a memory. The old text stays in its history, but is no longer found. If it is in a team,
    /// this is for everybody in it, but if the user has [shared](Self::share_with) a copy, that stays as it is.
    pub fn correct(&self, id: Id, text: &str, who: Who) -> Result<Id> {
        let (home, there) = self.home_of(id)?.ok_or(Error::NotFound(id))?;
        // Who says so now, which may be somebody else than before.
        let notes = if home.team.is_some() {
            let before = home.store()?.entry(there)?.and_then(|e| home.dressed(e).meta);
            home.notes(before.as_deref())?
        } else {
            None
        };
        let new = home.store()?.correct_with(there, text, who, notes.as_deref());
        home.wake();
        new.map(|new| home.masked(new)).map_err(|e| match e {
            Error::NotFound(_) => Error::NotFound(id),
            e => e,
        })
    }
    /// Erases memories and every older version of them, for good, and the copies that the user has
    /// [shared](Self::share_with) with teams. What is in a team is erased for everybody in it.
    pub fn forget(&self, ids: &[Id]) -> Result<Forgotten> {
        self.forget_everywhere(ids)
    }

    /// What the user asked for from now on, such as "always run the tests first", the newest first.
    /// Wax finds it in the user's own words by itself, but only if they are English.
    ///
    /// Nothing that is in a team is a rule of the user. Asked of the store of a [team](Self::team), this gives what
    /// its members said that sounds like one.
    pub fn rules(&self, look: &Shelves) -> Result<Vec<Rule>> {
        let s = &self.shared;
        let all = s.store()?.rules(look, i64::MIN..i64::MAX, usize::MAX)?;
        Ok(all.into_iter().map(|r| Rule { entry: s.dressed(r.entry), ..r }).collect())
    }
    /// The user says that something is a rule, all of it, or that nothing in it is one. If somebody else
    /// had said it, the user now says it too, in its place, and this gives back the new id. If it is in a team, that
    /// stays as it is, and the user's own store has it as well from then on.
    pub fn set_rule(&self, id: Id, rule: bool) -> Result<Id> {
        let (home, there) = self.home_of(id)?.ok_or(Error::NotFound(id))?;
        let id = if Arc::ptr_eq(&home, &self.shared) {
            home.masked(home.store()?.set_rule(there, rule)?)
        } else {
            self.set_team_rule(&home, there, rule)?
        };
        self.shared.wake();
        Ok(id)
    }
    /// What others say that the user wants from now on, such as an agent that heard it or somebody in a team, the
    /// newest first. None of it is a rule until the user [says so](Self::set_rule).
    pub fn suggestions(&self, look: &Shelves) -> Result<Vec<Entry>> {
        let mut all = self.shared.store()?.suggestions(look, usize::MAX)?;
        all.extend(self.suggested_by_teams(look)?);
        Ok(all)
    }

    pub fn get(&self, id: Id) -> Result<Option<Entry>> {
        let Some((home, there)) = self.home_of(id)? else { return Ok(None) };
        Ok(home.store()?.entry(there)?.map(|e| home.dressed(e)))
    }
    /// The memory with this number, its [`seq`](Entry::seq), unless it was forgotten.
    pub fn numbered(&self, seq: u64) -> Result<Option<Entry>> {
        let store = self.shared.store()?;
        if let Some(seq) = self.shared.seq(seq) {
            return Ok(store.entries(&[seq])?.pop().map(|e| self.shared.dressed(e)));
        }
        for t in self.shared.teams() {
            if t.shared.seq(seq).is_some() {
                return t.numbered(seq);
            }
        }
        Ok(None)
    }
    /// Every version of a memory, the oldest first.
    pub fn history(&self, id: Id) -> Result<Vec<Entry>> {
        let Some((home, there)) = self.home_of(id)? else { return Ok(Vec::new()) };
        Ok(home.all_dressed(home.store()?.history(there)?))
    }
    /// The newest first. What is in a team is not among them, but in its [own store](Self::team).
    pub fn list(&self, page: Page) -> Result<Vec<Entry>> {
        let s = &self.shared;
        let before = page.before.map(|b| s.seq(b).unwrap_or(if b > s.first() { u64::MAX } else { 0 }));
        Ok(s.all_dressed(s.store()?.list(Page { before, ..page })?))
    }
    /// The spaces in use and how many memories each holds, the largest first.
    pub fn spaces(&self) -> Result<Vec<(String, u64)>> {
        self.shared.store()?.spaces()
    }
    pub fn stats(&self) -> Result<Stats> {
        self.shared.store()?.stats()
    }
    /// What the clock and the calendar of this computer show at these times.
    pub fn moments(&self, at: &[i64]) -> Result<Vec<Option<Moment>>> {
        self.shared.store()?.calendar(at, None)
    }
    /// The first moment of a day on this computer, written as `2026-12-28`, and the first after it.
    pub fn day(&self, day: &str) -> Result<Range<i64>> {
        self.shared.store()?.day(day)
    }
    /// Why the last work in the background failed, if it did. It is tried again.
    pub fn trouble(&self) -> Option<String> {
        let s = self.shared.state();
        let unread = || (s.failed > 0).then(|| format!("the model could not read {} passages", s.failed));
        let own = s.trouble.clone().or_else(unread).or_else(|| s.team_trouble.clone());
        drop(s);
        own.or_else(|| self.shared.known_teams().iter().find_map(|t| t.trouble()))
    }

    /// Waits until the model has read everything that was saved so far and the index is tidy, or
    /// until the time is up. Returns whether it got there.
    pub fn settle(&self, most: Duration) -> Result<bool> {
        let done = self.settle_some(most);
        if ALONE {
            self.shared.state().trouble = done.as_ref().err().map(Error::to_string);
        }
        done
    }
    fn settle_some(&self, most: Duration) -> Result<bool> {
        let end = Instant::now() + most;
        let late = || Instant::now() > end;
        if ALONE {
            while self.shared.store()?.expire()? || self.shared.store()?.find_rules()? {
                if late() {
                    return Ok(false);
                }
            }
        }
        if !self.shared.read_all(end)? {
            return Ok(false);
        }
        while self.shared.store()?.tidy()? {
            if late() {
                return Ok(false);
            }
        }
        let mut whole = true;
        self.shared.each_team(|t, _| {
            whole &= t.settle(end.saturating_duration_since(Instant::now()))?;
            Ok(())
        })?;
        if ALONE {
            self.shared.follow()?;
        }
        Ok(whole)
    }

    /// Stops everything that is done with the store, and returns once no file of it is open. Until
    /// [`resume`](Self::resume) whatever is asked of it fails with [`Error::Paused`]. Returns false if
    /// that was called meanwhile, so that the store is not paused.
    ///
    /// This is for iOS, which ends an app that goes to sleep while it has locked a file that it shares
    /// with others.
    pub fn pause(&self) -> bool {
        self.begin_pause();
        self.wait_for_pause()
    }
    /// The same, but does not wait, so that no other call can come before it.
    pub fn begin_pause(&self) {
        self.shared.paused.store(true, Ordering::SeqCst);
        self.shared.changed.notify_all();
        // Not if one is being opened now, which others need not wait for. It finds out by itself.
        if let Ok(teams) = self.shared.teams.try_lock() {
            teams.iter().for_each(|t| t.shared.changed.notify_all());
        }
    }
    /// Waits until no file of the store is open. Returns false if it is not paused, or not any more.
    pub fn wait_for_pause(&self) -> bool {
        while self.shared.is_paused() {
            if self.shared.close() && self.shared.known_teams().iter().all(|t| t.shared.close()) {
                return true;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        false
    }
    /// Goes on after [`pause`](Self::pause).
    pub fn resume(&self) {
        self.shared.paused.store(false, Ordering::SeqCst);
        self.shared.wake();
        self.shared.known_teams().iter().for_each(|t| t.shared.wake());
    }

    /// Reads every index file in full and makes damaged ones again. Returns how many were damaged.
    pub fn check(&self) -> Result<usize> {
        let mut bad = self.shared.store()?.check()?;
        self.shared.wake();
        // All of them, whatever is wrong with one.
        let mut lost = Ok(());
        for t in self.shared.teams() {
            match t.check() {
                Ok(n) => bad += n,
                Err(e) => lost = Err(e),
            }
        }
        lost.map(|()| bad)
    }
}

impl Wax {
    /// Has the threads stop, without waiting for them.
    fn close(&self) {
        self.shared.closing.store(true, Ordering::Relaxed);
        self.shared.state().closing = true;
        self.shared.changed.notify_all();
    }
}

impl Drop for Wax {
    fn drop(&mut self) {
        self.close();
        for t in self.shared.known_teams() {
            // Unless somebody else has it too.
            if Arc::strong_count(&t) <= 2 {
                t.close();
            }
        }
        if let Some(w) = self.worker.take() {
            // It stops after the passages it is busy with.
            let _ = w.join();
        }
        let sharer = self.shared.state().sharer.take();
        if let Some(s) = sharer {
            let _ = s.join();
        }
    }
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
    /// The store, unless it is paused. A pause waits until this is dropped.
    pub fn store(&self) -> Result<Arc<Store>> {
        let mut store = self.store.lock().unwrap_or_else(|e| e.into_inner());
        match &*store {
            _ if self.is_paused() => Err(Error::Paused),
            Some(s) => Ok(s.clone()),
            None => Ok(store.insert(Arc::new(self.place.open()?)).clone()),
        }
    }
    /// Closes the store if nobody uses it, and returns whether it is closed.
    fn close(&self) -> bool {
        let mut store = self.store.lock().unwrap_or_else(|e| e.into_inner());
        if store.as_ref().is_some_and(|s| Arc::strong_count(s) == 1) {
            // Nobody else can get it while this is locked.
            *store = None;
        }
        store.is_none()
    }
    pub fn is_paused(&self) -> bool {
        self.paused.load(Ordering::SeqCst)
    }
    /// Whether to put down what takes long.
    fn stops(&self) -> bool {
        self.closing.load(Ordering::Relaxed) || self.is_paused()
    }
    pub fn wake(&self) {
        let mut s = self.state();
        (s.news, s.stirred) = (true, Instant::now());
        // Not after every single memory.
        let soon = s.shared.map_or(s.share, |t| t + SOON);
        s.share = s.share.min(soon);
        drop(s);
        self.changed.notify_all();
    }
    pub fn share_now(&self) {
        let mut s = self.state();
        (s.news, s.share) = (true, Instant::now());
        drop(s);
        self.changed.notify_all();
    }
    /// What is wrong with the store of a team, or that nothing is.
    pub fn note_trouble(&self, trouble: Option<String>) {
        self.state().team_trouble = trouble;
    }
    /// Whether the store of a team could not be opened the last time.
    pub fn lacks_a_team(&self) -> bool {
        self.team.is_none() && self.state().team_trouble.is_some()
    }
    pub fn sharing_trouble(&self) -> Option<String> {
        self.state().sharing_trouble.clone()
    }

    /// Shares what is new, for as long as there is time.
    pub fn sync(&self, end: Option<Instant>) -> Result<Option<Synced>> {
        let done = self.store()?.sync(&|| self.may_go_on(end))?;
        if let Some(d) = &done {
            let mut s = self.state();
            s.sharing_trouble = None;
            s.news |= d.new + d.erased > 0;
            drop(s);
            self.changed.notify_all();
        }
        Ok(done)
    }

    /// Shares by itself, if it is time and the store is shared. That goes on beside this.
    fn share_some(self: &Arc<Self>) -> Result<()> {
        let mut s = self.state();
        if self.stops() || s.share > Instant::now() || s.is_sharing {
            return Ok(());
        }
        s.share = Instant::now() + SOON;
        drop(s);
        let store = self.store()?;
        if store.sharing()?.is_none() && store.servers_left()?.is_empty() {
            return Ok(());
        }
        drop(store);
        #[cfg(not(target_family = "wasm"))]
        {
            let shared = self.clone();
            let share = move || {
                let done = catch_unwind(AssertUnwindSafe(|| crate::net::now(shared.share_and_note())));
                let mut s = shared.state();
                if done.is_err() {
                    s.sharing_trouble = Some(MISTAKE.into());
                }
                s.is_sharing = false;
                drop(s);
                // The other thread waits for this before it looks when to share again.
                shared.changed.notify_all();
            };
            let sharer = std::thread::Builder::new().name("wax sharing".into());
            let mut s = self.state();
            s.sharer = Some(sharer.spawn(share)?);
            s.is_sharing = true;
        }
        Ok(())
    }

    /// The same in a browser, where this is to be called now and then.
    #[cfg(target_family = "wasm")]
    pub async fn share_if_due(&self, hurry: bool) -> Result<()> {
        if !hurry && self.state().share > Instant::now() {
            return Ok(());
        }
        let store = self.store()?;
        if store.sharing()?.is_some() || !store.servers_left()?.is_empty() {
            drop(store);
            self.share_and_note().await;
        }
        Ok(())
    }

    async fn share_and_note(&self) {
        let done = self.share_what_is_new().await;
        let (is_done, is_shared, on_server) = self
            .store()
            .and_then(|store| {
                let sharing = store.sharing()?;
                let on_server = sharing.as_ref().is_some_and(|s| s.server.is_some());
                // Whether all that was there is here now, and the other way round.
                Ok((done.is_ok() && store.is_in_step(), sharing.is_some(), on_server))
            })
            .unwrap_or((false, true, false));
        let mut s = self.state();
        let now = Instant::now();
        if let Err(Error::Paused) = done {
            // At once when it goes on.
            s.share = now;
            return;
        }
        if let Ok(true) = done {
            s.stirred = now;
        }
        // To see whether something came is quick. To try again what did not work is not. The first time, a file may
        // just have been on its way. And a server has many to answer.
        let is_quiet = on_server && now - s.stirred > QUIET;
        let again = match () {
            // Only a server that has yet to hear that this is over.
            () if !is_shared => QUIET,
            () if (is_done || !s.unfinished) && !is_quiet => SOON,
            () => OFTEN,
        };
        (s.shared, s.share, s.unfinished) = (Some(now), now + again, !is_done);
        s.sharing_trouble = done.err().map(|e| e.to_string());
    }

    /// Whether there is time for more.
    fn may_go_on(&self, end: Option<Instant>) -> bool {
        !self.stops() && end.is_none_or(|e| Instant::now() < e)
    }

    /// Tells servers that this store is not shared through them any more. Returns whether all have heard it.
    pub async fn tell_servers(&self, end: Option<Instant>) -> Result<bool> {
        let store = self.store()?;
        if store.servers_left()?.is_empty() {
            return Ok(true);
        }
        let Some(_errands) = store.begin_errands()? else { return Ok(false) };
        let mut done = Ok(true);
        for left in store.servers_left()? {
            // One that is gone does not keep the others from hearing it.
            let most = Instant::now() + SILENT;
            let end = end.map_or(most, |e| e.min(most));
            let client = server::Client { server: left.server.clone(), go: &|| self.may_go_on(Some(end)) };
            match client.say_goodbye(&left.files).await {
                Ok(()) => store.has_heard(&left)?,
                Err(Error::Paused) if self.stops() => return Err(Error::Paused),
                Err(Error::Paused) => done = done.and(Ok(false)),
                Err(e) => done = done.and(Err(e)),
            }
        }
        done
    }

    /// Returns whether there was anything.
    async fn share_what_is_new(&self) -> Result<bool> {
        let done = if self.store()?.sharing()?.is_some() { self.share_both_ways().await } else { Ok(false) };
        // After that, because one that is out of reach takes a while. Nor does it have to be asked every time.
        if self.state().goodbye <= Instant::now() {
            let told = self.tell_servers(None).await;
            if !matches!(told, Ok(true) | Err(Error::Paused)) {
                self.state().goodbye = Instant::now() + QUIET;
            }
            if self.store()?.sharing()?.is_none() {
                told?;
            }
        }
        done
    }
    async fn share_both_ways(&self) -> Result<bool> {
        let done = self.run_errands(None).await;
        // Even if that did not work: a server may be full until it hears what was forgotten.
        if self.store()?.has_news()? {
            self.sync(None)?;
            self.run_errands(None).await?;
            return Ok(true);
        }
        Ok(done?.is_some_and(|count| count > 0))
    }

    /// Like [`sync`](Self::sync), and a server gets and gives what is new before this returns. `None` if another
    /// program is at one or the other.
    pub async fn sync_with_server(&self, end: Option<Instant>) -> Result<Option<Synced>> {
        match self.run_errands(end).await {
            Ok(None) => return Ok(None),
            Err(Error::Paused) => return Err(Error::Paused),
            // If it did not work, that shows again below.
            _ => {}
        }
        let done = self.sync(end)?;
        let is_sent = done.is_some() && self.run_errands(end).await?.is_some();
        Ok(done.filter(|_| is_sent))
    }

    /// Makes the folder in the store the same as the one on the server, and says how much there was to do. `None` if
    /// another program is at it.
    async fn run_errands(&self, end: Option<Instant>) -> Result<Option<usize>> {
        // As long as this is there, a pause waits. That is never long, because nothing here waits for the server
        // when there is a pause.
        let store = self.store()?;
        server::run_errands(&store, &self.seen, &|| self.may_go_on(end)).await
    }

    fn work(self: &Arc<Self>) {
        let mut wait = Duration::from_secs(1);
        loop {
            {
                let mut s = self.state();
                while !s.closing && (!s.news || self.is_paused()) {
                    // Look now and then anyway, for what other programs left to do, or other devices.
                    let wait = if self.is_paused() || s.is_sharing {
                        OFTEN
                    } else {
                        s.share.saturating_duration_since(Instant::now())
                    };
                    let (now, late) = self.changed.wait_timeout(s, wait).unwrap_or_else(|e| e.into_inner());
                    s = now;
                    if late.timed_out() && !self.is_paused() {
                        break;
                    }
                }
                if s.closing {
                    return;
                }
                s.news = false;
            }
            let result =
                catch_unwind(AssertUnwindSafe(|| self.do_all())).unwrap_or(Err(Error::Invalid(MISTAKE)));
            let mut s = self.state();
            if let Err(Error::Paused) = result {
                s.news = true;
                continue;
            }
            s.trouble = result.as_ref().err().map(Error::to_string);
            if result.is_err() {
                // Such as a full disk. Try again later, less and less often.
                s.news = true;
                let _ = self.changed.wait_timeout_while(s, wait, |s| !s.closing);
                wait = (wait * 2).min(Duration::from_secs(300));
            } else {
                wait = Duration::from_secs(1);
            }
        }
    }

    fn do_all(self: &Arc<Self>) -> Result<()> {
        let mut over = true;
        while over && !self.stops() {
            over = self.store()?.expire()?;
        }
        let mut more = true;
        while more && !self.stops() {
            more = self.store()?.find_rules()?;
        }
        // This also opens the stores of teams that another program has joined, which then share by themselves.
        self.follow()?;
        while !self.stops() {
            // Not only once all is read. That can take hours after an import, and others wait for what was forgotten.
            self.share_some()?;
            // Half of the cores, so that the rest of the computer stays quick, unless someone waits.
            let half = self.state().waiting == 0;
            let threads = if half { self.threads.div_ceil(2) } else { self.threads };
            // Others are told that it is being read by locking a file.
            let store = self.store()?;
            let read = match store.reading()? {
                Some(_reading) => {
                    let mut any = false;
                    self.read_some(ALL, BATCH, false, threads, None, |long| {
                        // Nobody should have to wait for a short text because of a long one.
                        let take = !any || long <= SHORT;
                        any |= take;
                        take
                    })?
                }
                None => {
                    // Another program is reading the same ones. See in a moment what it has left.
                    let s = self.state();
                    let pause = Duration::from_millis(200);
                    let _ = self.changed.wait_timeout_while(s, pause, |s| !s.closing);
                    self.store()?.unread(ALL, 1, false, |_, _| true)? > 0
                }
            };
            if !self.store()?.tidy()? && !read {
                return Ok(());
            }
        }
        Ok(())
    }

    /// Has the model read some new texts in `range` that no other thread is reading, of those that
    /// `take` says yes to, given their length. Returns whether there were any.
    fn read_some(
        &self,
        range: RangeInclusive<u64>,
        bytes: usize,
        newest: bool,
        threads: usize,
        end: Option<Instant>,
        mut take: impl FnMut(usize) -> bool,
    ) -> Result<bool> {
        // Until what was read is saved.
        let store = self.store()?;
        let mine = Claim::take(self, |taken| {
            store.todo(range, bytes, newest, |seq, long| !taken.contains(&seq) && take(long))
        })?;
        let Some(mine) = mine else { return Ok(false) };
        let start = Instant::now();
        let late = || end.is_some_and(|e| Instant::now() > e);
        let read = self.reader.read(&mine.todo, threads, || self.stops() || late());
        let passages = read.iter().flat_map(|r| &r.read.passages);
        let size: usize = passages.map(|p| (p.end - p.start) as usize).sum();
        {
            let mut s = self.state();
            s.failed += read.iter().map(|r| r.failed).sum::<usize>();
            if size > 1000 {
                let threads = threads.min(read.iter().map(|r| r.read.passages.len()).sum());
                let speed = size as f64 / start.elapsed().as_secs_f64().max(1e-6) / threads as f64;
                // A computer that is busy now is so at once, and somebody may be waiting.
                s.speed = if speed < s.speed { speed } else { s.speed + (speed - s.speed) / 4.0 };
                s.is_measured = true;
            }
        }
        let read: Vec<_> = read.into_iter().map(|r| r.read).collect();
        store.done(&read, end)?;
        Ok(true)
    }

    /// How much text a search can read in some time, in bytes.
    fn possible(&self, time: Duration) -> usize {
        (self.state().speed * self.threads as f64 * time.as_secs_f64()) as usize
    }

    /// Waits until everything saved before now can be found. Returns whether that was in time.
    pub fn read_all(&self, end: Instant) -> Result<bool> {
        let range = 0..=self.store()?.last()?;
        // Reading here as well would do the same work twice when several programs wait.
        self.state().waiting += 1;
        let _waiting = OnDrop(|| self.state().waiting -= 1);
        loop {
            let finished = self.state().finished;
            if self.store()?.unread(range.clone(), 1, false, |_, _| true)? == 0 {
                return Ok(true);
            }
            let left = end.saturating_duration_since(Instant::now());
            if ALONE && !left.is_zero() {
                let some = self.possible(left).clamp(1, BATCH);
                self.read_some(range.clone(), some, false, self.threads, Some(end), |_| true)?;
            } else if !self.wait(finished, end) {
                return Ok(false);
            }
        }
    }

    /// Waits a moment for others to read something. Returns false once it is too late, or if there is
    /// nobody else.
    fn wait(&self, finished: u64, end: Instant) -> bool {
        if ALONE {
            return false;
        }
        let left = end.saturating_duration_since(Instant::now());
        let mut s = self.state();
        if s.taken.is_empty() {
            // It came from another program, so the background thread does not know of it.
            s.news = true;
            self.changed.notify_all();
        }
        // Another program may be the one that is reading it, and cannot tell us.
        let moment = left.min(Duration::from_millis(50));
        let _ = self.changed.wait_timeout_while(s, moment, |s| s.finished == finished);
        !left.is_zero()
    }

    /// Makes sure that as much as possible of what was saved before now can be found, and returns
    /// whether that is everything. Does not wait for texts over `longest`. If there is far too much
    /// to be done in time, it does not try, but reads only the newest.
    pub fn catch_up(&self, longest: usize, patience: Duration) -> Result<bool> {
        let end = Instant::now() + patience;
        let last = self.store()?.last()?;
        let possible = self.possible(patience);
        let wanted = |_, long| long <= longest;
        if self.store()?.unread(0..=last, possible.saturating_add(1), false, wanted)? <= possible {
            self.read_these(0..=last, longest, end)?;
        } else if possible > 0 {
            let mut first = last + 1;
            self.store()?.unread(0..=last, SHORT.min(possible), true, |seq, long| {
                first = if long <= longest { seq } else { first };
                long <= longest
            })?;
            self.read_these(first..=last, longest, end)?;
        }
        Ok(self.store()?.unread(0..=last, 1, true, |_, _| true)? == 0)
    }

    fn read_these(&self, range: RangeInclusive<u64>, longest: usize, end: Instant) -> Result<bool> {
        loop {
            let finished = self.state().finished;
            // A few at a time, to look at the clock in between, and nothing that takes too long.
            let able = self.possible(end.saturating_duration_since(Instant::now()));
            // And very few before anybody knows how fast this is.
            let most = if self.state().is_measured { SHORT } else { SHORT / 8 };
            let (few, longest_now) = ((able / 4).clamp(1, most), able.min(longest).min(1 << 16));
            if able > 0
                && self.read_some(range.clone(), few, true, self.threads, Some(end), |l| l <= longest_now)?
            {
                continue;
            }
            // Whatever is left is being read by another thread, or takes too long to read here.
            if self.store()?.unread(range.clone(), 1, true, |_, long| long <= longest)? == 0 {
                return Ok(true);
            }
            if !self.wait(finished, end) {
                return Ok(false);
            }
        }
    }
}

/// Does something when dropped, however that comes about.
struct OnDrop<F: FnMut()>(F);
impl<F: FnMut()> Drop for OnDrop<F> {
    fn drop(&mut self) {
        (self.0)();
    }
}

/// Texts that this thread is reading. Given back when dropped, whatever happens.
struct Claim<'a> {
    shared: &'a Shared,
    todo: Vec<Todo>,
}
impl<'a> Claim<'a> {
    fn take(
        shared: &'a Shared,
        find: impl FnOnce(&HashSet<u64>) -> Result<Vec<Todo>>,
    ) -> Result<Option<Self>> {
        let mut s = shared.state();
        let todo = find(&s.taken)?;
        s.taken.extend(todo.iter().map(|t| t.seq));
        if todo.is_empty() {
            // Dropping a claim takes the lock, and wakes the others for nothing.
            return Ok(None);
        }
        Ok(Some(Self { shared, todo }))
    }
}
impl Drop for Claim<'_> {
    fn drop(&mut self) {
        let mut s = self.shared.state();
        self.todo.iter().for_each(|t| _ = s.taken.remove(&t.seq));
        s.finished += 1;
        drop(s);
        self.shared.changed.notify_all();
    }
}
