//! Talking to a Wax server: `v2/crates/wax-server` says how.

use crate::{
    Error, Result,
    net::{Letter, Reply, Trouble, send},
};
use serde::Deserialize;
use std::sync::Mutex;
use wax_store::{Errand, Listing, Server, Store};

/// What a server says about the files of a store.
pub enum Listed {
    /// Nothing has changed since the version that was asked about.
    Same,
    Now {
        version: Option<String>,
        files: Listing,
    },
    /// Nobody has shared anything with this code there, and whether this device may be the first.
    Unknown {
        may_begin: bool,
    },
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
        more: Option<(&'static str, &str)>,
        body: Option<Vec<u8>>,
    ) -> Result<Reply> {
        let s = &self.server;
        let file = file.map(|f| format!("/{f}")).unwrap_or_default();
        let mut headers = vec![("authorization", format!("Bearer {}", s.token))];
        headers.extend(s.key.clone().map(|k| ("wax-key", k)));
        headers.extend(more.map(|(name, value)| (name, value.to_owned())));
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
        let reply = self.ask("GET", None, version.map(|v| ("if-none-match", v)), None).await?;
        match reply.status {
            304 => Ok(Listed::Same),
            200 => match serde_json::from_slice::<Files>(&reply.body) {
                Ok(f) => Ok(Listed::Now { version: reply.version, files: f.files }),
                Err(_) => Err(self.trouble("there is no Wax server at this address")),
            },
            404 if let Ok(n) = serde_json::from_slice::<Nothing>(&reply.body) => {
                Ok(Listed::Unknown { may_begin: n.may_begin })
            }
            _ => Err(self.refused(&reply)),
        }
    }

    /// `None` if it is gone by now.
    pub async fn get(&self, file: &str) -> Result<Option<Vec<u8>>> {
        let reply = self.ask("GET", Some(file), None, None).await?;
        match reply.status {
            200 => Ok(Some(reply.body)),
            404 | 410 => Ok(None),
            _ => Err(self.refused(&reply)),
        }
    }

    pub async fn put(&self, file: &str, was: Option<&str>, what: Vec<u8>) -> Result<Put> {
        let reply = self.ask("PUT", Some(file), was.map(|w| ("wax-was", w)), Some(what)).await?;
        match reply.status {
            200..300 => Ok(Put::Done),
            412 => Ok(Put::Other),
            507 => Ok(Put::Full(self.refused(&reply))),
            _ => Err(self.refused(&reply)),
        }
    }

    /// False if another one is there. True if there is none.
    pub async fn delete(&self, file: &str, was: Option<&str>) -> Result<bool> {
        let reply = self.ask("DELETE", Some(file), was.map(|w| ("wax-was", w)), None).await?;
        match reply.status {
            200..300 | 404 | 410 => Ok(true),
            412 => Ok(false),
            _ => Err(self.refused(&reply)),
        }
    }

    /// Deletes everything that is there under this code.
    pub async fn clear(&self) -> Result<()> {
        let reply = self.ask("DELETE", None, None, None).await?;
        match reply.status {
            200..300 | 404 => Ok(()),
            _ => Err(self.refused(&reply)),
        }
    }
}

/// Does an errand. Not done are those that make no sense any more, because another device was quicker.
async fn run(client: &Client<'_>, store: &Store, errand: Errand) -> Result<Put> {
    let done = match errand {
        Errand::Get { name, mark } => match client.get(&name).await? {
            Some(file) => store.take_in(&name, &mark, &file)?,
            None => false,
        },
        Errand::Drop { name, mark } => {
            store.drop_here(&name, &mark)?;
            true
        }
        Errand::Put { name, was } => {
            // It may be gone from here meanwhile. The next time sees to that.
            if let Some((mark, file)) = store.file_to_send(&name)? {
                match client.put(&name, was.as_deref(), file).await? {
                    Put::Done => store.is_there(&name, &mark)?,
                    other => return Ok(other),
                }
            }
            true
        }
        Errand::Delete { name, mark } => {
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
/// `None` if another program is at it.
pub async fn run_errands(
    store: &Store,
    seen: &Mutex<Option<Seen>>,
    go: &dyn Fn() -> bool,
) -> Result<Option<usize>> {
    let Some(server) = store.server()? else { return Ok(Some(0)) };
    let Some(_errands) = store.begin_errands()? else { return Ok(None) };
    // Only whoever does the errands needs this. If that goes wrong, the server has to say it all again.
    let seen = || seen.lock().unwrap_or_else(|e| e.into_inner());
    let client = Client { server, go };
    let mut why = client.trouble("some of its files are damaged");
    let mut count = 0;
    for _ in 0..4 {
        let before = seen().take().filter(|s| s.place == client.server.place);
        let now = match client.list(before.as_ref().and_then(|b| b.version.as_deref())).await? {
            Listed::Same => before,
            Listed::Now { version, files } => {
                Some(Seen { place: client.server.place.clone(), version, files })
            }
            Listed::Unknown { .. } => None,
        };
        let errands = store.errands(now.as_ref().map(|s| &s.files))?;
        *seen() = now;
        let mut is_done = true;
        for errand in errands {
            match run(&client, store, errand).await? {
                Put::Done => count += 1,
                Put::Other => is_done = false,
                // What is deleted after this may make room for it.
                Put::Full(e) => (is_done, why) = (false, e),
            }
            if !go() {
                return Err(Error::Paused);
            }
        }
        if is_done {
            return Ok(Some(count));
        }
    }
    Err(why)
}
