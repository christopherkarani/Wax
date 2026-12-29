//! Talking to a Wax server: `v2/crates/wax-server` says how.

use crate::{
    Error, Result,
    net::{Letter, Reply, Trouble, send},
};
use serde::Deserialize;
use std::{collections::HashSet, sync::Mutex};
use wax_store::{Errand, Listing, Server, Store};

/// What a server says about the files of a store.
pub enum Listed {
    /// Nothing has changed since the version that was asked about.
    Same(Room),
    Now {
        version: Option<String>,
        files: Listing,
        room: Room,
    },
    /// Nobody has shared anything with this code there, and whether this device may be the first.
    Unknown {
        may_begin: bool,
        room: Room,
    },
}

/// How many bytes a new file may have, and one after which others are deleted. Nothing larger is sent, only to be
/// refused.
#[derive(Clone, Copy)]
pub struct Room {
    any: u64,
    replacing: u64,
}
impl Room {
    fn read(said: Option<&str>) -> Self {
        let mut all = said.unwrap_or_default().split(' ').map(|n| n.parse().unwrap_or(u64::MAX));
        let mut next = || all.next().unwrap_or(u64::MAX);
        Self { any: next(), replacing: next() }
    }
    fn take(&mut self, size: u64) {
        self.any = self.any.saturating_sub(size);
        self.replacing = self.replacing.saturating_sub(size);
    }
}

/// What became of a file for the server.
pub enum Put {
    Done,
    /// Another one is there than the one that it was to take the place of.
    Other,
    /// There is no room for it.
    Full(Error),
}

/// Who asks, and until when.
pub struct Client<'a> {
    pub server: Server,
    pub go: &'a dyn Fn() -> bool,
}

impl Client<'_> {
    fn trouble(&self, why: impl ToString) -> Error {
        Error::Server(self.server.address.clone(), why.to_string())
    }

    async fn ask(
        &self,
        method: &'static str,
        file: Option<&str>,
        more: &[(&'static str, Option<&str>)],
        body: Option<Vec<u8>>,
    ) -> Result<Reply> {
        let s = &self.server;
        let file = file.map(|f| format!("/{f}")).unwrap_or_default();
        let mut headers = vec![("authorization", format!("Bearer {}", s.token))];
        headers.extend(s.key.clone().map(|k| ("wax-key", k)));
        headers.extend(more.iter().filter_map(|(name, value)| Some((*name, (*value)?.to_owned()))));
        headers.extend(body.as_ref().map(|_| ("content-type", "application/octet-stream".to_owned())));
        let letter = Letter { method, url: format!("{}/v1/{}{file}", s.address, s.place), headers, body };
        send(letter, self.go).await.map_err(|trouble| match trouble {
            Trouble::Stopped => Error::Paused,
            Trouble::Because(why) => self.trouble(why),
        })
    }

    /// What went wrong, if a server does not say what was expected.
    fn refused(&self, reply: &Reply) -> Error {
        #[derive(Deserialize)]
        struct Said {
            error: String,
        }
        match serde_json::from_slice::<Said>(&reply.body) {
            Ok(said) => self.trouble(said.error),
            Err(_) if reply.status == 404 => self.trouble("there is no Wax server at this address"),
            Err(_) => self.trouble(format!("it answered with the number {}", reply.status)),
        }
    }

    pub async fn list(&self, version: Option<&str>) -> Result<Listed> {
        #[derive(Deserialize)]
        struct Files {
            files: Listing,
        }
        #[derive(Deserialize)]
        struct Nothing {
            may_begin: bool,
        }
        let reply = self.ask("GET", None, &[("if-none-match", version)], None).await?;
        let room = Room::read(reply.room.as_deref());
        match reply.status {
            304 => Ok(Listed::Same(room)),
            200 => match serde_json::from_slice::<Files>(&reply.body) {
                Ok(f) => Ok(Listed::Now { version: reply.version, files: f.files, room }),
                Err(_) => Err(self.trouble("there is no Wax server at this address")),
            },
            404 => match serde_json::from_slice::<Nothing>(&reply.body) {
                Ok(n) => Ok(Listed::Unknown { may_begin: n.may_begin, room }),
                Err(_) => Err(self.refused(&reply)),
            },
            _ => Err(self.refused(&reply)),
        }
    }

    /// `None` if it is gone by now.
    pub async fn get(&self, file: &str) -> Result<Option<Vec<u8>>> {
        let reply = self.ask("GET", Some(file), &[], None).await?;
        match reply.status {
            200 => Ok(Some(reply.body)),
            404 | 410 => Ok(None),
            _ => Err(self.refused(&reply)),
        }
    }

    pub async fn put(&self, file: &str, was: Option<&str>, makes_room: bool, what: Vec<u8>) -> Result<Put> {
        let more = [("wax-was", was), ("wax-replaces", makes_room.then_some("1"))];
        let reply = self.ask("PUT", Some(file), &more, Some(what)).await?;
        match reply.status {
            200..300 => Ok(Put::Done),
            412 => Ok(Put::Other),
            507 => Ok(Put::Full(self.refused(&reply))),
            _ => Err(self.refused(&reply)),
        }
    }

    /// False if another one is there. True if there is none.
    pub async fn delete(&self, file: &str, was: Option<&str>) -> Result<bool> {
        let reply = self.ask("DELETE", Some(file), &[("wax-was", was)], None).await?;
        match reply.status {
            200..300 | 404 | 410 => Ok(true),
            412 => Ok(false),
            _ => Err(self.refused(&reply)),
        }
    }

    /// Deletes everything that is there under this code. False if that is not `version` any more.
    pub async fn clear(&self, version: Option<&str>) -> Result<bool> {
        let reply = self.ask("DELETE", None, &[("if-match", version)], None).await?;
        match reply.status {
            200..300 | 404 => Ok(true),
            412 => Ok(false),
            _ => Err(self.refused(&reply)),
        }
    }

    /// Tells the server that this device does not share any more. The last one takes everything with it.
    pub async fn say_goodbye(&self, own: &[String]) -> Result<()> {
        for _ in 0..4 {
            match self.list(None).await? {
                Listed::Now { files, .. }
                    if files.keys().any(|f| f.starts_with("devices/") && !own.contains(f)) =>
                {
                    for file in own.iter().filter(|f| files.contains_key(*f)) {
                        self.delete(file, None).await?;
                    }
                    return Ok(());
                }
                Listed::Now { version, .. } if !self.clear(version.as_deref()).await? => {}
                Listed::Now { .. } | Listed::Same(_) => return Ok(()),
                // Something may still be on its way there.
                Listed::Unknown { .. } => return self.clear(None).await.map(|_| ()),
            }
        }
        Err(self.trouble("too much is going on there"))
    }
}

/// Does an errand. Not done are those that make no sense any more, because another device was quicker.
async fn run(client: &Client<'_>, store: &Store, errand: Errand, room: &mut Room) -> Result<Put> {
    let done = match errand {
        Errand::Get { name, mark } => match client.get(&name).await? {
            Some(file) => store.take_in(&name, &mark, &file)?,
            None => false,
        },
        Errand::Drop { name, mark } => {
            store.drop_here(&name, &mark)?;
            true
        }
        Errand::Put { name, was, makes_room } => {
            // It may be gone from here meanwhile, and another one has what was in it. The next time sees to that.
            let Some((mark, file)) = store.file_to_send(&name)? else { return Ok(Put::Other) };
            let size = file.len() as u64;
            if was.is_none() && size > if makes_room { room.replacing } else { room.any } {
                return Ok(Put::Full(client.trouble("there may not be more on this server")));
            }
            match client.put(&name, was.as_deref(), makes_room, file).await? {
                Put::Done => store.is_there(&name, &mark)?,
                other => return Ok(other),
            }
            room.take(size);
            true
        }
        Errand::Delete { name, mark, .. } => {
            let done = client.delete(&name, Some(&mark)).await?;
            if done {
                store.is_gone(&name)?;
            }
            done
        }
    };
    Ok(if done { Put::Done } else { Put::Other })
}

/// What a server said the last time.
pub struct Seen {
    place: String,
    version: Option<String>,
    files: Listing,
}

/// Makes the folder in the store the same as the one on its server, and says how much there was to do for that.
/// `None` if another program is at it, or if the store is not shared any more.
pub async fn run_errands(
    store: &Store,
    seen: &Mutex<Option<Seen>>,
    go: &dyn Fn() -> bool,
) -> Result<Option<usize>> {
    let Some(server) = store.server()? else { return Ok(Some(0)) };
    let Some(_errands) = store.begin_errands()? else { return Ok(None) };
    // Whoever stops sharing waits until this is done, so it has to notice.
    let place = server.place.clone();
    let is_shared = || store.server().is_ok_and(|s| s.is_some_and(|s| s.place == place));
    let go_on = || go() && is_shared();
    match do_errands(store, &Client { server, go: &go_on }, seen).await {
        Err(Error::Paused) if go() => Ok(None),
        done => done.map(Some),
    }
}

async fn do_errands(store: &Store, client: &Client<'_>, seen: &Mutex<Option<Seen>>) -> Result<usize> {
    // Only whoever does the errands needs this. If that goes wrong, the server has to say it all again.
    let seen = || seen.lock().unwrap_or_else(|e| e.into_inner());
    let place = &client.server.place;
    let mut count = 0;
    for _ in 0..4 {
        let before = seen().take().filter(|s| s.place == *place);
        let version = before.as_ref().and_then(|b| b.version.as_deref());
        let (now, mut room) = match client.list(version).await? {
            Listed::Same(room) => (before, room),
            Listed::Now { version, files, room } => {
                (Some(Seen { place: place.clone(), version, files }), room)
            }
            Listed::Unknown { room, .. } => (None, room),
        };
        let errands = store.errands(now.as_ref().map(|s| &s.files))?;
        *seen() = now;
        let (mut is_done, mut is_freed, mut full) = (true, false, None);
        // Files that did not get there, and whether some did not come.
        let mut missing: HashSet<String> = HashSet::new();
        let mut is_missing = false;
        for errand in errands {
            match &errand {
                Errand::Delete { after, .. } if after.iter().any(|n| missing.contains(n)) => continue,
                Errand::Drop { .. } if is_missing => continue,
                _ => {}
            }
            let is_get = matches!(errand, Errand::Get { .. });
            let put = if let Errand::Put { name, .. } = &errand { Some(name.clone()) } else { None };
            let is_delete = matches!(errand, Errand::Delete { .. });
            match run(client, store, errand, &mut room).await? {
                Put::Done => {
                    count += 1;
                    is_freed |= is_delete;
                }
                other => {
                    is_done = false;
                    is_missing |= is_get;
                    missing.extend(put);
                    if let Put::Full(e) = other {
                        full = Some(e);
                    }
                }
            }
            if !(client.go)() {
                return Err(Error::Paused);
            }
        }
        match full {
            _ if is_done => return Ok(count),
            // There may be room now.
            Some(e) if !is_freed => return Err(e),
            _ => {}
        }
    }
    Err(client.trouble("some of its files are damaged, or too much is going on there"))
}
