//! The store and the model together, and the thread that keeps the index up to date.

use crate::Reader;
use std::{
    collections::HashSet,
    path::Path,
    sync::{Arc, Condvar, Mutex, MutexGuard},
    thread::JoinHandle,
    time::{Duration, Instant},
};
use wax_store::{Entry, Error, Forgotten, Id, New, Page, Result, Stats, Store, Who};

/// Text the background thread takes on at once, in bytes.
const BATCH: usize = 1 << 18;
/// A search reads new texts itself, but not ones longer than this.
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
    /// Something was saved, or changed, since the background thread last looked.
    news: bool,
    closing: bool,
    /// What went wrong the last time the background thread did something, if it did.
    trouble: Option<String>,
}

impl Wax {
    /// Opens the store in `folder`, or makes one if there is none.
    pub fn open(folder: &Path, reader: Arc<Reader>) -> Result<Self> {
        let store = Store::open(folder, reader.codes())?;
        let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
        let state = Mutex::new(State { news: true, ..State::default() });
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
        if !self.shared.catch_up(usize::MAX, end)? {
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
            let read = self.read_some(BATCH, usize::MAX, threads)?;
            if !self.store.tidy()? && !read {
                return Ok(());
            }
        }
        Ok(())
    }

    /// Has the model read some new texts that no other thread is reading. Returns whether there
    /// were any.
    fn read_some(&self, bytes: usize, longest: usize, threads: usize) -> Result<bool> {
        let mine = Claim::take(self, |taken| {
            self.store.todo(bytes, |seq, long| long <= longest && !taken.contains(&seq))
        })?;
        if mine.todo.is_empty() {
            return Ok(false);
        }
        let texts: Vec<&str> = mine.todo.iter().map(|t| t.text.as_str()).collect();
        let ready = self.reader.read(&texts, threads);
        let done: Vec<_> = mine.todo.iter().map(|t| t.seq).zip(ready).collect();
        self.store.done(&done)?;
        Ok(true)
    }

    /// Makes sure that everything saved so far, except very long texts, can be found. Returns
    /// whether that was done in time.
    pub fn catch_up(&self, longest: usize, end: Instant) -> Result<bool> {
        loop {
            // A few at a time, to look at the clock in between.
            if self.read_some(SHORT, longest.min(SHORT), self.threads)? {
                if Instant::now() > end {
                    return Ok(false);
                }
                continue;
            }
            // Whatever is left is being read by another thread, or is too long to wait for.
            let left = self.store.todo(1, |_, long| long <= longest)?;
            if left.is_empty() {
                return Ok(true);
            }
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(false);
            }
            let s = self.state();
            if s.taken.is_empty() && !s.news {
                continue;
            }
            // Another program may be the one that is reading it, and cannot tell us.
            let _ = self.changed.wait_timeout(s, left.min(Duration::from_millis(50)));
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
        drop(s);
        self.shared.changed.notify_all();
    }
}
