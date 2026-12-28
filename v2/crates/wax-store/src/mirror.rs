//! Keeping the folder of [`sync`](crate::sync) the same as one on a Wax server, for devices that have no service
//! such as iCloud Drive.
//!
//! A store that is shared through a server has such a folder inside its own, and syncs through it as through any
//! other. What is here says which files have to go which way, and whoever can talk to the server does these
//! [errands](Errand) in their order. For `sync`, that is one more service that brings files late and in any order,
//! so nothing goes wrong if it stops in the middle.
//!
//! Nor does anything if the server does: it cannot read or change a file without that being noticed, and if it
//! loses files, the devices put them there again.

use crate::{
    Error, Result, Store,
    segments::Lock,
    sync::{self, ABOUT, LARGEST, Sharing, Whose},
};
use rusqlite::params;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File},
    io::{ErrorKind, Read},
    net::IpAddr,
    path::PathBuf,
};
use wax_seal::{Code, MARK, Seal};

/// The names of files, such as `log/0197….wax`, and what tells each from others with the same name.
pub type Listing = BTreeMap<String, String>;

/// What has to be done next to make both the same.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Errand {
    /// Get the file from the server, and [take it in](Store::take_in).
    Get { name: String, mark: String },
    /// It is gone from the server, so [drop](Store::drop_here) it here.
    Drop { name: String, mark: String },
    /// [Read](Store::file_to_send) the file, send it to the server, and say that it [is there](Store::is_there).
    /// `was` is the mark of the one that it takes the place of. If the server has another one by now, it should
    /// refuse.
    Put { name: String, was: Option<String> },
    /// Delete the file on the server, if it is still the one with this mark, and say that it
    /// [is gone](Store::is_gone).
    Delete { name: String, mark: String },
}

/// A server, and what it has to be told.
#[derive(Clone, PartialEq, Eq)]
pub struct Server {
    /// Without a slash at the end.
    pub address: String,
    /// What some servers want to hear before somebody begins to share through them.
    pub key: Option<String>,
    /// Where it keeps the files, and what shows it that this may be asked for, both written as hex digits.
    pub place: String,
    pub token: String,
}
impl Server {
    /// The address may have the key in it: `https://key@wax.example.com`.
    pub fn new(address: &str, code: &Code) -> Result<Self> {
        const NOT_ONE: Error =
            Error::Invalid("the address of a server has to look like https://wax.example.com");
        let address = address.trim().trim_end_matches('/');
        let (how, rest) = address.split_once("://").ok_or(NOT_ONE)?;
        let (key, rest) = rest.rsplit_once('@').map_or((None, rest), |(key, rest)| (Some(key), rest));
        let host = rest.split('/').next().unwrap_or_default();
        if host.is_empty() || rest.contains(|c: char| c.is_whitespace() || "?#\\".contains(c)) {
            return Err(NOT_ONE);
        }
        match how.to_ascii_lowercase().as_str() {
            "https" => {}
            "http" if is_near(host) => {}
            "http" => {
                return Err(Error::Invalid(
                    "the address of a server has to begin with https://, unless it is in your own network",
                ));
            }
            _ => return Err(NOT_ONE),
        }
        Ok(Self {
            address: format!("{}://{rest}", how.to_ascii_lowercase()),
            key: key.filter(|k| !k.is_empty()).map(Into::into),
            place: sync::hex(&code.place()),
            token: sync::hex(&code.token()),
        })
    }
}

/// Whether nobody on the Internet can listen to what is said to this host.
fn is_near(host: &str) -> bool {
    let name = match host.strip_prefix('[') {
        Some(rest) => rest.split(']').next().unwrap_or_default(),
        None => host.split(':').next().unwrap_or_default(),
    };
    match name.parse::<IpAddr>() {
        Ok(IpAddr::V4(ip)) => {
            // The last ones are those of networks such as Tailscale.
            let [a, b, ..] = ip.octets();
            ip.is_loopback() || ip.is_private() || (a == 100 && (64..128).contains(&b))
        }
        Ok(IpAddr::V6(ip)) => ip.is_loopback() || ip.is_unique_local(),
        Err(_) => name.eq_ignore_ascii_case("localhost") || name.to_ascii_lowercase().ends_with(".local"),
    }
}

/// Whoever has it is the only one that does errands for this store.
pub struct Errands(Lock);
impl Drop for Errands {
    fn drop(&mut self) {
        let _ = self.0.give_back();
    }
}

/// What tells a file from all others, given at least the first [`MARK`] bytes of it.
pub fn mark(file: &[u8]) -> String {
    sync::hex(&file[..MARK.min(file.len())])
}

/// Whether a server may name a file like this. Anything else could be anywhere on this device.
fn is_ours(name: &str) -> bool {
    ["log/", "devices/"].iter().any(|within| {
        let id = name.strip_prefix(within).and_then(|n| n.strip_suffix(".wax"));
        id.is_some_and(|id| id.len() == 32 && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')))
    })
}

impl Store {
    fn mirror(&self) -> PathBuf {
        self.folder.join("server")
    }

    /// Shares this store through a server, with a new code, or with that of another device: then both keep what they
    /// have and become the same. Whether the server knows the code is for the caller to find out before. Nothing
    /// is sent before the first [errands](Self::errands).
    pub fn share_on(&self, address: &str, code: Code, name: &str) -> Result<Sharing> {
        Server::new(address, &code)?;
        let folder = self.mirror();
        let id = crate::Id(code.place());
        let whose = Whose {
            wax: 1,
            about: ABOUT.into(),
            id: sync::plain(id),
            proof: sync::hex(&Seal::new(&code, &id.0).proof()),
        };
        // Something may be left of another time. Nobody uses it, and the server has it too.
        self.clear_mirror()?;
        for within in ["log", "devices"] {
            fs::create_dir_all(folder.join(within))?;
        }
        sync::write(&folder.join("wax.json"), &serde_json::to_vec_pretty(&whose).expect("it is plain text"))?;
        self.share_through(&folder, id, code, name, Some(address))
    }

    pub(crate) fn clear_mirror(&self) -> Result<()> {
        match fs::remove_dir_all(self.mirror()) {
            Err(e) if e.kind() != ErrorKind::NotFound => Err(e.into()),
            _ => Ok(()),
        }
    }

    /// The server that this store is shared through, if it is one.
    pub fn server(&self) -> Result<Option<Server>> {
        let Some(sharing) = self.sharing()? else { return Ok(None) };
        sharing.server.map(|address| Server::new(&address, &sharing.code)).transpose()
    }

    /// The files in which this device says what it has.
    pub fn device_files(&self) -> Result<Vec<String>> {
        Ok(self.own_origins()?.into_iter().map(sync::device_name).collect())
    }

    /// `None` if another program is at it.
    pub fn begin_errands(&self) -> Result<Option<Errands>> {
        let all = Errands(Lock::open(&self.folder.join("lock-server"))?);
        Ok(all.0.try_take()?.then_some(all))
    }

    /// The files here.
    fn here(&self) -> Result<Listing> {
        let mut all = Listing::new();
        for within in ["log", "devices"] {
            let files = match fs::read_dir(self.mirror().join(within)) {
                // There is nothing yet, or no more.
                Err(e) if e.kind() == ErrorKind::NotFound => continue,
                files => files?,
            };
            for file in files {
                let file = file?;
                let name = format!("{within}/{}", file.file_name().to_string_lossy());
                if !is_ours(&name) {
                    continue;
                }
                let mut first = Vec::new();
                match File::open(file.path()).and_then(|f| f.take(MARK as u64).read_to_end(&mut first)) {
                    // Deleted at this very moment.
                    Err(e) if e.kind() == ErrorKind::NotFound => continue,
                    done => done?,
                };
                all.insert(name, mark(&first));
            }
        }
        Ok(all)
    }

    /// The files that were the same there and here when somebody last looked.
    fn known(&self) -> Result<Listing> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT name, mark FROM server_file")?;
        Ok(q.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<rusqlite::Result<_>>()?)
    }

    /// Whether there is something here that the server has not been told, as far as is known here.
    pub fn has_errands(&self) -> Result<bool> {
        Ok(self.here()? != self.known()?)
    }

    /// What has to be done to make the server and this device the same, given what the server has. `None` if it
    /// knows nothing of this store: then it gets everything, and nothing is deleted here.
    pub fn errands(&self, there: Option<&Listing>) -> Result<Vec<Errand>> {
        let nothing = Listing::new();
        let (here, known) = (self.here()?, self.known()?);
        let was = if there.is_some() { &known } else { &nothing };
        let there = there.unwrap_or(&nothing);
        let own = self.own_origins()?.first().map(|id| sync::device_name(*id));

        let names: BTreeSet<&String> = here.keys().chain(there.keys()).chain(known.keys()).collect();
        let (mut get, mut drop, mut put, mut delete) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
        let (mut same, mut gone) = (Vec::new(), Vec::new());
        for name in names.into_iter().filter(|n| is_ours(n)) {
            let (r, l, k) = (there.get(name), here.get(name), was.get(name));
            let name = name.clone();
            match (r, l) {
                (Some(r), Some(l)) if r == l => {
                    if known.get(&name) != Some(r) {
                        same.push((name, r.clone()));
                    }
                }
                // Whichever is not as it was is the newer one. Only this device writes what it says of itself.
                (Some(r), Some(l)) => {
                    if k != Some(l) && (k == Some(r) || own.as_ref() == Some(&name)) {
                        put.push(Errand::Put { name, was: Some(r.clone()) });
                    } else {
                        get.push(Errand::Get { name, mark: r.clone() });
                    }
                }
                (Some(r), None) if k == Some(r) => delete.push(Errand::Delete { name, mark: r.clone() }),
                (Some(r), None) => get.push(Errand::Get { name, mark: r.clone() }),
                (None, Some(l)) if k == Some(l) => drop.push(Errand::Drop { name, mark: l.clone() }),
                (None, Some(_)) => put.push(Errand::Put { name, was: None }),
                (None, None) => gone.push(name),
            }
        }
        if !same.is_empty() || !gone.is_empty() {
            self.change(|t| {
                let mut q = t.prepare_cached("INSERT OR REPLACE INTO server_file VALUES (?, ?)")?;
                same.iter().try_for_each(|(name, mark)| q.execute([name, mark]).map(|_| ()))?;
                let mut q = t.prepare_cached("DELETE FROM server_file WHERE name = ?")?;
                Ok(gone.iter().try_for_each(|name| q.execute([name]).map(|_| ()))?)
            })?;
        }
        // What a device says of itself goes last, because it is about the files.
        let is_device = |e: &Errand| matches!(e, Errand::Put { name, .. } if name.starts_with("devices/"));
        let (devices, log): (Vec<_>, Vec<_>) = put.into_iter().partition(is_device);
        // `log` comes after `devices` by name, and has to be here first.
        get.reverse();
        Ok([get, drop, log, delete, devices].concat())
    }

    /// Takes in a file that came from the server. False if it is not the one that was asked for, or not whole.
    pub fn take_in(&self, name: &str, mark: &str, file: &[u8]) -> Result<bool> {
        let is_whole = !file.is_empty() && file.len().is_multiple_of(4096) && file.len() as u64 <= LARGEST;
        if !is_ours(name) || !is_whole || self::mark(file) != mark || !self.is_on_server()? {
            return Ok(false);
        }
        sync::write(&self.mirror().join(name), file)?;
        self.is_there(name, mark)?;
        Ok(true)
    }

    /// Deletes a file here that is gone from the server, unless it has changed meanwhile.
    pub fn drop_here(&self, name: &str, mark: &str) -> Result<()> {
        if is_ours(name) && self.file_to_send(name)?.is_some_and(|(now, _)| now == mark) {
            match fs::remove_file(self.mirror().join(name)) {
                Err(e) if e.kind() != ErrorKind::NotFound => return Err(e.into()),
                _ => {}
            }
        }
        self.is_gone(name)
    }

    /// A file for the server, and its mark. `None` if it is gone.
    pub fn file_to_send(&self, name: &str) -> Result<Option<(String, Vec<u8>)>> {
        if !is_ours(name) {
            return Err(Error::Invalid("there is no such file"));
        }
        match fs::read(self.mirror().join(name)) {
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
            file => file.map(|f| Some((mark(&f), f))).map_err(Error::from),
        }
    }

    /// The server has this file, and so has this device.
    pub fn is_there(&self, name: &str, mark: &str) -> Result<()> {
        self.change(|t| {
            t.execute("INSERT OR REPLACE INTO server_file VALUES (?, ?)", params![name, mark])?;
            Ok(())
        })
    }

    /// Neither of them has it any more.
    pub fn is_gone(&self, name: &str) -> Result<()> {
        self.change(|t| {
            t.execute("DELETE FROM server_file WHERE name = ?", [name])?;
            Ok(())
        })
    }

    /// Sharing may have ended meanwhile, and nothing should come back into the folder.
    fn is_on_server(&self) -> Result<bool> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT 1 FROM shared WHERE server IS NOT NULL")?;
        Ok(q.exists([])?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses() {
        let code = Code::from_bytes([1; 16]);
        let read = |address: &str| Server::new(address, &code).map(|s| (s.address, s.key)).ok();
        let is = |address: &str, key: Option<&str>| Some((address.to_owned(), key.map(String::from)));
        assert_eq!(read(" https://wax.example.com/ "), is("https://wax.example.com", None));
        assert_eq!(read("HTTPS://a.b/c/"), is("https://a.b/c", None));
        assert_eq!(read("https://open@sesame@a.b:99"), is("https://a.b:99", Some("open@sesame")));
        for near in [
            "localhost:8787",
            "127.0.0.1",
            "[::1]:80",
            "10.1.2.3:80",
            "192.168.1.1",
            "100.100.1.1",
            "mac.local:1",
            "[fd00::1]",
            "172.16.0.1",
        ] {
            assert_eq!(read(&format!("http://{near}")), is(&format!("http://{near}"), None));
        }
        for wrong in [
            "",
            "wax.example.com",
            "http://wax.example.com",
            "http://8.8.8.8",
            "http://100.1.1.1",
            "ftp://a.b",
            "https://",
            "https://a b",
            "https://a.b/?c",
            "https://@",
            "http://localhost@evil.com",
            "file:///etc",
            "http://localhost.evil.com",
        ] {
            assert_eq!(read(wrong), None, "{wrong}");
        }
    }

    #[test]
    fn only_names_that_are_ours() {
        let id = "0197a5b0c1d27e3f8a9b0c1d2e3f4a5b";
        assert!(is_ours(&format!("log/{id}.wax")) && is_ours(&format!("devices/{id}.wax")));
        for name in [
            "",
            "wax.json",
            "log/../../log.db",
            "log/x.wax",
            &format!("log/{id}"),
            &format!("a/log/{id}.wax"),
        ] {
            assert!(!is_ours(name), "{name}");
        }
    }
}
