//! The store and the model together, and the thread that keeps the index up to date.

use crate::Reader;
use std::{
    collections::HashSet,
    ops::RangeInclusive,
    path::Path,
    sync::{Arc, Condvar, Mutex, MutexGuard},
    thread::JoinHandle,
    time::{Duration, Instant},
};
use wax_store::{Entry, Error, Forgotten, Id, New, Page, Result, Stats, Store, Who};

/// Text the background thread takes on at once, in bytes. A search may have to wait for it.
const BATCH: usize = 1 << 15;
/// Text that a search reads itself at once. It leaves longer ones to the background thread.
const SHORT: usize = 1 << 14;

/// An open store of memories. Any number of threads may use it at once, and so may other programs.
///
/// Closing it does not wait for new texts to be read by the model. They are saved, and whichever
/// program opens the store next reads them.
pub struct Wax {
    pub(crate) shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
}

pub(crate) struct Shared {
    pub store: Store,
    pub reader: Arc<Reader>,
    pub threads: usize,
    state: Mutex<State>,
    changed: Condvar,
}

#[derive(Default)]
struct State {
    /// Entries that a thread of this program is reading now.
    taken: HashSet<u64>,
    /// How often a thread has finished such reading.
    finished: u64,
    /// Something was saved, or changed, since the background thread last looked.
    news: bool,
    closing: bool,
    /// Text that one thread reads in a second, in bytes, as far as known.
    speed: f64,
    /// What went wrong the last time the background thread did something, if it did.
    trouble: Option<String>,
}

impl Wax {
    /// Opens the store in `folder`, or makes one if there is none.
    pub fn open(folder: &Path, reader: Arc<Reader>) -> Result<Self> {
        let store = Store::open(folder, reader.codes())?;
        let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
        let state = Mutex::new(State { news: true, speed: 10e3, ..State::default() });
        let shared = Arc::new(Shared { store, reader, threads, state, changed: Condvar::new() });
        let worker = std::thread::Builder::new().name("wax".into()).spawn({
            let shared = shared.clone();
            move || shared.work()
        })?;
        Ok(Self { shared, worker: Some(worker) })
    }

    /// Saves one memory. It is on disk when this returns.
    pub fn remember(&self, new: New) -> Result<Id> {
        Ok(self.remember_all(&[new])?[0])
    }
    /// Saves many at once, all or none. Much quicker than one by one.
    pub fn remember_all(&self, all: &[New]) -> Result<Vec<Id>> {
        let ids = self.shared.store.save(all)?;
        self.shared.wake();
        Ok(ids)
    }
    /// Replaces the text of a memory. The old text stays in its history, but is no longer found.
    pub fn correct(&self, id: Id, text: &str, who: Who) -> Result<Id> {
        let id = self.shared.store.correct(id, text, who)?;
        self.shared.wake();
        Ok(id)
    }
    /// Erases memories and every older version of them, for good.
    pub fn forget(&self, ids: &[Id]) -> Result<Forgotten> {
        let done = self.shared.store.forget(ids)?;
        self.shared.wake();
        Ok(done)
    }

    pub fn get(&self, id: Id) -> Result<Option<Entry>> {
        self.shared.store.entry(id)
    }
    /// Every version of a memory, the oldest first.
    pub fn history(&self, id: Id) -> Result<Vec<Entry>> {
        self.shared.store.history(id)
    }
    /// The newest first.
    pub fn list(&self, page: Page) -> Result<Vec<Entry>> {
        self.shared.store.list(page)
    }
    /// The spaces in use and how many memories each holds, the largest first.
    pub fn spaces(&self) -> Result<Vec<(String, u64)>> {
        self.shared.store.spaces()
    }
    pub fn stats(&self) -> Result<Stats> {
        self.shared.store.stats()
    }
    /// Why the last work in the background failed, if it did. It is tried again.
    pub fn trouble(&self) -> Option<String> {
        self.shared.state().trouble.clone()
    }

    /// Waits until the model has read everything that was saved so far and the index is tidy, or
    /// until the time is up. Returns whether it got there.
    pub fn settle(&self, most: Duration) -> Result<bool> {
        let end = Instant::now() + most;
        if !self.shared.read_all(usize::MAX, end)? {
            return Ok(false);
        }
        while self.shared.store.tidy()? {
            if Instant::now() > end {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// Reads every index file in full and makes damaged ones again. Returns how many were damaged.
    pub fn check(&self) -> Result<usize> {
        let bad = self.shared.store.check()?;
        self.shared.wake();
        Ok(bad)
    }
}

impl Drop for Wax {
    fn drop(&mut self) {
        self.shared.state().closing = true;
        self.shared.changed.notify_all();
        if let Some(w) = self.worker.take() {
            // It stops after the texts it is busy with.
            let _ = w.join();
        }
    }
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
    fn wake(&self) {
        self.state().news = true;
        self.changed.notify_all();
    }

    fn work(&self) {
        // Half of the cores, so that the rest of the computer stays quick.
        let threads = (self.threads / 2).max(1);
        let mut wait = Duration::from_secs(1);
        loop {
            {
                let mut s = self.state();
                while !s.news && !s.closing {
                    // Look now and then anyway, for what other programs left to do.
                    let (now, late) = self
                        .changed
                        .wait_timeout(s, Duration::from_secs(60))
                        .unwrap_or_else(|e| e.into_inner());
                    s = now;
                    if late.timed_out() {
                        break;
                    }
                }
                if s.closing {
                    return;
                }
                s.news = false;
            }
            let result = self.do_all(threads);
            let mut s = self.state();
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

    fn do_all(&self, threads: usize) -> Result<()> {
        while !self.state().closing {
            let read = self.read_some(BATCH, false, threads, |_, _| true)?;
            if !self.store.tidy()? && !read {
                return Ok(());
            }
        }
        Ok(())
    }

    /// Has the model read some new texts that no other thread is reading, of the entries that
    /// `take` says yes to. Returns whether there were any.
    fn read_some(
        &self,
        bytes: usize,
        newest: bool,
        threads: usize,
        take: impl Fn(u64, usize) -> bool,
    ) -> Result<bool> {
        let mine = Claim::take(self, |taken| {
            self.store.todo(bytes, newest, |seq, long| take(seq, long) && !taken.contains(&seq))
        })?;
        if mine.todo.is_empty() {
            return Ok(false);
        }
        let texts: Vec<&str> = mine.todo.iter().map(|t| t.text.as_str()).collect();
        let size: usize = texts.iter().map(|t| t.len()).sum();
        let start = Instant::now();
        let ready = self.reader.read(&texts, threads);
        if size > 1000 {
            let speed = size as f64 / start.elapsed().as_secs_f64().max(1e-6) / threads as f64;
            let mut s = self.state();
            s.speed += (speed - s.speed) / 4.0;
        }
        let done: Vec<_> = mine.todo.iter().map(|t| t.seq).zip(ready).collect();
        self.store.done(&done)?;
        Ok(true)
    }

    /// How much text a search can read in some time, in bytes.
    fn possible(&self, time: Duration) -> usize {
        (self.state().speed * self.threads as f64 * time.as_secs_f64()) as usize
    }

    /// Makes sure that everything saved before now, except texts over `longest`, can be found.
    /// Returns whether that was done in time.
    pub fn read_all(&self, longest: usize, end: Instant) -> Result<bool> {
        self.read_these(0..=self.store.last()?, longest, end)
    }

    /// The same for a search. If there is far too much to be done in time, it does not try, but
    /// reads only the newest.
    pub fn catch_up(&self, longest: usize, patience: Duration) -> Result<bool> {
        let end = Instant::now() + patience;
        let last = self.store.last()?;
        let possible = self.possible(patience);
        let wanted = |seq, long| seq <= last && long <= longest;
        if self.store.unread(possible.saturating_add(1), false, wanted)? <= possible {
            return self.read_these(0..=last, longest, end);
        }
        let mut first = last + 1;
        self.store.unread(SHORT.min(possible), true, |seq, long| {
            let take = seq <= last && long <= SHORT;
            first = if take { seq } else { first };
            take
        })?;
        self.read_these(first..=last, SHORT, end)?;
        Ok(false)
    }

    fn read_these(&self, entries: RangeInclusive<u64>, longest: usize, end: Instant) -> Result<bool> {
        let wanted = |seq, long| entries.contains(&seq) && long <= longest;
        loop {
            let finished = self.state().finished;
            // A few at a time, to look at the clock in between.
            let few = self.possible(end.saturating_duration_since(Instant::now()) / 4).clamp(1, SHORT);
            if self.read_some(few, true, self.threads, |seq, long| wanted(seq, long) && long <= SHORT)? {
                if Instant::now() > end {
                    return Ok(false);
                }
                continue;
            }
            // Whatever is left is being read by another thread, or is too long to wait for.
            if self.store.unread(1, true, wanted)? == 0 {
                return Ok(true);
            }
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(false);
            }
            let mut s = self.state();
            if s.taken.is_empty() {
                // It came from another program, so the background thread does not know of it.
                s.news = true;
                self.changed.notify_all();
            }
            // Another program may be the one that is reading it, and cannot tell us.
            let wait = left.min(Duration::from_millis(50));
            let _ = self.changed.wait_timeout_while(s, wait, |s| s.finished == finished);
        }
    }
}

/// Texts that this thread is reading. Given back when dropped, whatever happens.
struct Claim<'a> {
    shared: &'a Shared,
    todo: Vec<wax_store::Todo>,
}
impl<'a> Claim<'a> {
    fn take(
        shared: &'a Shared,
        find: impl FnOnce(&HashSet<u64>) -> Result<Vec<wax_store::Todo>>,
    ) -> Result<Self> {
        let mut s = shared.state();
        let todo = find(&s.taken)?;
        s.taken.extend(todo.iter().map(|t| t.seq));
        Ok(Self { shared, todo })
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
