//! The same memories on several devices, through a folder that some service keeps the same on all of
//! them, such as iCloud Drive, Dropbox or Syncthing. Everything in it is encrypted.

use crate::{Id, Result, Wax};
use std::{
    path::Path,
    time::{Duration, Instant},
};
use wax_store::{Device, Error, Sharing, Synced};

/// Programs look this often whether there is something to share, in the store or in the folder.
pub(crate) const SOON: Duration = Duration::from_secs(10);
/// And try again this often if something did not work or was not there yet.
pub(crate) const OFTEN: Duration = Duration::from_secs(60);
/// Not before a program has run for this long. Most of those that are done sooner have nothing to share,
/// and somebody waits for them.
pub(crate) const FIRST: Duration = Duration::from_secs(3);

impl Wax {
    /// Shares the store through a folder that is empty or not there yet. Every other device needs the
    /// folder and the code that this gives back to [join](Self::join).
    ///
    /// From then on, whichever program has the store open for more than a moment shares by itself what
    /// is new.
    pub fn share(&self, folder: &Path, name: &str) -> Result<Sharing> {
        let sharing = self.shared.store()?.share(folder, name)?;
        self.shared.share_now();
        Ok(sharing)
    }

    /// Makes this store and one that is shared through a folder already the same. Both keep all they have.
    pub fn join(&self, folder: &Path, code: &str, name: &str) -> Result<Sharing> {
        let sharing = self.shared.store()?.join(folder, code, name)?;
        self.shared.share_now();
        Ok(sharing)
    }

    /// The folder through which this store is shared, if it is.
    pub fn sharing(&self) -> Result<Option<Sharing>> {
        self.shared.store()?.sharing()
    }

    /// The devices that share this store, as far as is known here, this one first. Each says how much of
    /// what is here it does not have yet, and how much it has yet to forget.
    pub fn devices(&self) -> Result<Vec<Device>> {
        self.shared.store()?.devices()
    }

    /// Stops sharing. The memories stay here, on the other devices and in the folder.
    pub fn stop_sharing(&self) -> Result<()> {
        self.shared.store()?.stop_sharing()
    }

    /// Takes a device off the list, such as one that is lost. It keeps its memories and the code.
    pub fn remove_device(&self, id: Id) -> Result<()> {
        self.shared.store()?.remove_device(id)
    }

    /// Shares what is new now, and for as long as `most`. Then `None`, and the next time goes on from
    /// there. Whoever is in a `hurry` does not wait for files that a service has yet to bring.
    pub fn sync(&self, most: Duration, hurry: bool) -> Result<Option<Synced>> {
        let end = Instant::now() + most;
        let nap = || std::thread::sleep(Duration::from_millis(50));
        let mut before: Option<Synced> = None;
        loop {
            // Another program may be at it. It may not have seen what was saved last.
            let mut done = match self.shared.sync(Some(end)) {
                Ok(None) if Instant::now() < end => {
                    nap();
                    continue;
                }
                Err(Error::Paused) if Instant::now() >= end => return Ok(before),
                Ok(Some(done)) => done,
                other => return other,
            };
            if let Some(b) = &before {
                (done.new, done.sent, done.erased) =
                    (done.new + b.new, done.sent + b.sent, done.erased + b.erased);
            }
            // The service may bring more. If it cannot, that ends soon as well.
            let stuck = before.as_ref().is_some_and(|b| b.unreadable == done.unreadable);
            if hurry || done.unreadable == 0 || stuck {
                return Ok(Some(done));
            }
            while self.shared.store()?.is_waiting() {
                if Instant::now() >= end || self.shared.is_paused() {
                    return Ok(Some(done));
                }
                nap();
            }
            before = Some(done);
        }
    }

    /// Why sharing by itself failed the last time, if it did.
    pub fn sharing_trouble(&self) -> Option<String> {
        self.shared.sharing_trouble()
    }
}
