//! The same memories on several devices, through a folder that some service keeps the same on all of
//! them, such as iCloud Drive, Dropbox or Syncthing, or through a Wax server. Everything there is encrypted.

#[cfg(not(target_family = "wasm"))]
use crate::net::now;
use crate::{
    Id, Result, Wax,
    server::{Client, Listed, Put},
};
use std::{
    path::Path,
    time::{Duration, Instant},
};
use wax_store::{Code, Device, Error, Listing, Server, Sharing, Synced};

/// Programs look this often whether there is something to share, in the store or in the folder.
pub(crate) const SOON: Duration = Duration::from_secs(10);
/// And try again this often if something did not work or was not there yet.
pub(crate) const OFTEN: Duration = Duration::from_secs(60);
/// A server is asked only that often once nothing has happened for this long.
pub(crate) const QUIET: Duration = Duration::from_secs(600);
/// How long one server may take to hear that this store is not shared through it any more.
pub(crate) const SILENT: Duration = Duration::from_secs(20);
/// Not before a program has run for this long. Most of those that are done sooner have nothing to share,
/// and somebody waits for them.
pub(crate) const FIRST: Duration = Duration::from_secs(3);

/// If the service has brought nothing for so long, it is stuck.
const STUCK: Duration = Duration::from_secs(20);

/// Waits for files that the service was asked for, for as long as that leads to something.
struct Patience {
    end: Instant,
    brought: u64,
    stuck: Instant,
}
impl Patience {
    fn new(end: Instant) -> Self {
        Self { end, brought: 0, stuck: Instant::now() + STUCK }
    }
    /// Waits for a moment. Returns false if there is nothing to wait for.
    fn is_worth_it(&mut self, wax: &Wax) -> Result<bool> {
        let store = wax.shared.store()?;
        let (now, brought) = (Instant::now(), store.brought());
        if brought != self.brought {
            (self.brought, self.stuck) = (brought, now + STUCK);
        }
        if !store.is_waiting() || now >= self.end.min(self.stuck) || wax.shared.is_paused() {
            return Ok(false);
        }
        drop(store);
        std::thread::sleep(Duration::from_millis(50));
        Ok(true)
    }
}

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
        let mut patience = Patience::new(Instant::now() + STUCK);
        let sharing = loop {
            match self.shared.store()?.join(folder, code, name) {
                Err(Error::Folder(..)) if patience.is_worth_it(self)? => {}
                done => break done?,
            }
        };
        self.shared.share_now();
        Ok(sharing)
    }

    /// Shares the store through a Wax server. Every other device needs the address and the code that this gives
    /// back to [join](Self::join_on). If the server wants a key, it goes in front: `https://key@wax.example.com`.
    #[cfg(not(target_family = "wasm"))]
    pub fn share_on(&self, address: &str, name: &str) -> Result<Sharing> {
        now(self.begin_on(address, name))
    }
    pub(crate) async fn begin_on(&self, address: &str, name: &str) -> Result<Sharing> {
        let code = Code::new();
        let server = Server::new(address, &code)?;
        let done = self.ask_server(&server, async |client| {
            let Listed::Unknown { may_begin: true, .. } = client.list(None).await? else {
                return Err(Error::Server(
                    client.server.address.clone(),
                    "it wants its key to be in front of the address, like https://key@wax.example.com".into(),
                ));
            };
            self.go_on_server(client, address, &code, name, None).await
        });
        let done = done.await;
        if done.is_err() {
            // Nobody else has this code. What did not seem to get there may do so later.
            let _ = self.ask_server(&server, async |client| client.clear(None).await).await;
        }
        done
    }

    /// Makes this store and one that is shared through a Wax server already the same. Both keep all they have.
    #[cfg(not(target_family = "wasm"))]
    pub fn join_on(&self, address: &str, code: &str, name: &str) -> Result<Sharing> {
        now(self.enter_on(address, code, name))
    }
    pub(crate) async fn enter_on(&self, address: &str, code: &str, name: &str) -> Result<Sharing> {
        let code = Code::parse(code).ok_or(Error::Invalid("there is a mistake in the code"))?;
        let server = Server::new(address, &code)?;
        let done = self.ask_server(&server, async |client| {
            let Listed::Now { files, .. } = client.list(None).await? else {
                return Err(Error::Invalid("nothing is shared through this server with this code"));
            };
            self.go_on_server(client, address, &code, name, Some(&files)).await
        });
        done.await
    }

    /// Asks a server something for which the user waits.
    async fn ask_server<T>(&self, server: &Server, ask: impl AsyncFnOnce(&Client) -> Result<T>) -> Result<T> {
        let end = Instant::now() + STUCK;
        let go = || Instant::now() < end && !self.shared.is_paused();
        match ask(&Client { server: server.clone(), go: &go }).await {
            Err(Error::Paused) if !self.shared.is_paused() => {
                Err(Error::Server(server.address.clone(), "it does not answer".into()))
            }
            done => done,
        }
    }

    /// Shares through a server that has these `files`, once it knows that this device is there.
    async fn go_on_server(
        &self,
        client: &Client<'_>,
        address: &str,
        code: &Code,
        name: &str,
        files: Option<&Listing>,
    ) -> Result<Sharing> {
        let store = self.shared.store()?;
        // Not if only its name or address changes.
        if store.server()?.is_none_or(|s| s.place != client.server.place) {
            let trouble = |why: &str| Error::Server(client.server.address.clone(), why.into());
            // Somebody may be telling it right now that this device does not share any more.
            let left = loop {
                match store.comes_back(&client.server)? {
                    Some(left) => break left,
                    None if !(client.go)() => return Err(trouble("too much is going on there")),
                    None => std::thread::sleep(Duration::from_millis(50)),
                }
            };
            let introduce = async || {
                let (file, what) = store.introduce(code, name)?;
                let was = files.and_then(|f| f.get(&file));
                match client.put(&file, was.map(String::as_str), false, what).await? {
                    Put::Done => Ok(()),
                    Put::Full(why) => Err(why),
                    Put::Other => {
                        Err(trouble("another program has just begun to share this store through it"))
                    }
                }
            };
            if let Err(e) = introduce().await {
                left.iter().try_for_each(|l| store.still_leaves(l))?;
                return Err(e);
            }
        }
        let sharing = store.share_on(address, code.clone(), name)?;
        self.shared.share_now();
        Ok(sharing)
    }

    /// The folder or the server through which this store is shared, if it is.
    pub fn sharing(&self) -> Result<Option<Sharing>> {
        self.shared.store()?.sharing()
    }

    /// The devices that share this store, as far as is known here, this one first. Each says how much of
    /// what is here it does not have yet, and how much it has yet to forget.
    pub fn devices(&self) -> Result<Vec<Device>> {
        self.shared.store()?.devices()
    }

    /// Stops sharing. The memories stay here, on the other devices and in the folder. A server deletes its files
    /// if there is no other device.
    ///
    /// False if the server has yet to hear of it, because it is out of reach. Whichever program has the store open
    /// then tells it later.
    #[cfg(not(target_family = "wasm"))]
    pub fn stop_sharing(&self) -> Result<bool> {
        now(self.leave())
    }
    pub(crate) async fn leave(&self) -> Result<bool> {
        self.shared.store()?.stop_sharing()?;
        let told = self.shared.tell_servers(Some(Instant::now() + STUCK)).await;
        self.shared.share_now();
        Ok(told.unwrap_or(false))
    }

    /// Tells servers that this store is not shared through them any more, if some have not heard it yet. Returns
    /// whether all have.
    #[cfg(not(target_family = "wasm"))]
    pub fn tell_servers(&self, most: Duration) -> Result<bool> {
        now(self.shared.tell_servers(Some(Instant::now() + most)))
    }

    /// Takes a device off the list, such as one that is lost. It keeps its memories and the code.
    pub fn remove_device(&self, id: Id) -> Result<()> {
        self.shared.store()?.remove_device(id)
    }

    /// Shares what is new now, and for as long as `most`. Then `None`, and the next time goes on from
    /// there. Whoever is in a `hurry` does not wait for files that a service has yet to bring.
    ///
    /// The numbers are of all that was shared since this last returned some, by itself or not. Otherwise
    /// they would depend on who was quicker.
    #[cfg(not(target_family = "wasm"))]
    pub fn sync(&self, most: Duration, hurry: bool) -> Result<Option<Synced>> {
        now(self.sync_all(most, hurry))
    }
    pub(crate) async fn sync_all(&self, most: Duration, hurry: bool) -> Result<Option<Synced>> {
        let done = self.sync_this(most, hurry).await;
        // What another device has forgotten may be in a team too, and the user may have accepted what is gone from one.
        if let Some(own) = self.shared.own() {
            own.follow()?;
        }
        done
    }
    async fn sync_this(&self, most: Duration, hurry: bool) -> Result<Option<Synced>> {
        let end = Instant::now() + most;
        let nap = || std::thread::sleep(Duration::from_millis(50));
        let mut before: Option<Synced> = None;
        let mut patience = Patience::new(end);
        let counted = |mut done: Synced| {
            if let Ok(store) = self.shared.store() {
                [done.new, done.sent, done.erased, done.told] = store.synced_since();
            }
            Ok(Some(done))
        };
        loop {
            // Another program may be at it. It may not have seen what was saved last.
            let done = match self.shared.sync_with_server(Some(end)).await {
                Ok(None) if Instant::now() < end => {
                    nap();
                    continue;
                }
                Err(Error::Paused) if Instant::now() >= end => return before.map_or(Ok(None), counted),
                Err(Error::Folder(..)) if !hurry && patience.is_worth_it(self)? => continue,
                Ok(Some(done)) => done,
                other => return other,
            };
            // The service may bring more. If it cannot, that ends soon as well.
            let stuck = before.as_ref().is_some_and(|b| b.unreadable == done.unreadable);
            if hurry || done.unreadable == 0 || stuck {
                return counted(done);
            }
            while patience.is_worth_it(self)? {}
            if self.shared.store()?.is_waiting() || Instant::now() >= end {
                return counted(done);
            }
            before = Some(done);
        }
    }

    /// Shares by itself, if it is time for that, or in a `hurry`. A page has to call this every few seconds.
    #[cfg(target_family = "wasm")]
    pub async fn share_if_due(&self, hurry: bool) -> Result<()> {
        let done = self.shared.share_if_due(hurry).await;
        for t in self.shared.teams() {
            // One that is out of reach must not keep the others from sharing. It has its own trouble.
            let _ = t.shared.share_if_due(hurry).await;
        }
        done
    }

    /// Why sharing by itself failed the last time, if it did.
    pub fn sharing_trouble(&self) -> Option<String> {
        self.shared.sharing_trouble()
    }
}
