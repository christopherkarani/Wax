//! Keeping the folder of [`sync`](crate::sync) the same as one on a Wax server, for devices that have no service
//! such as iCloud Drive.
//!
//! A store that is shared through a server has such a folder inside its own, and syncs through it as through any
//! other. What is here says which files have to go which way, and whoever can talk to the server does these
//! [errands](Errand) in their order. For `sync`, that is one more service that brings files late and in any order,
//! so nothing goes wrong if it stops in the middle.
//!
//! Nor does anything if the server does: it cannot read or change a file without that being noticed, and if it
//! loses files, the devices put there again what was in them, also for a device that does not come back.
//!
//! A file is only deleted on the server if this device [meant to](Store::will_go) delete it, and once the files have
//! arrived that have what was in it. So nothing is lost there if the folder is lost here, or if a file does not get
//! there.

use crate::{
    Error, Result, Store, log,
    segments::Lock,
    sync::{self, ABOUT, LARGEST, Sharing, Whose},
};
use rusqlite::{Transaction, params};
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
    /// It is gone from the server, so [drop](Store::drop_here) it here. But not if a file did not come just before:
    /// that one may have what was in this.
    Drop { name: String, mark: String },
    /// [Read](Store::file_to_send) the file, send it to the server, and say that it [is there](Store::is_there).
    /// `was` is the mark of the one that it takes the place of. If the server has another one by now, it should
    /// refuse. `makes_room` if others are deleted after it.
    Put { name: String, was: Option<String>, makes_room: bool },
    /// Delete the file on the server, if it is still the one with this mark, and say that it
    /// [is gone](Store::is_gone). But only if all the files in `after` have got there just before.
    Delete { name: String, mark: String, after: Vec<String> },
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
        if key.map(decoded).is_some_and(|k| !k.bytes().all(|b| b.is_ascii_graphic())) {
            return Err(Error::Invalid(
                "the key of a server has only letters from a to z, digits and signs, and no spaces",
            ));
        }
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
            key: key.map(decoded).filter(|k| !k.is_empty()),
            place: sync::hex(&code.place()),
            token: sync::hex(&code.token()),
        })
    }
}

/// Programs that take an address apart write some signs in the key as `%` and two hex digits.
fn decoded(key: &str) -> String {
    let mut parts = key.split('%');
    let mut all = parts.next().unwrap_or_default().as_bytes().to_vec();
    for part in parts {
        match part.get(..2).and_then(|h| u8::from_str_radix(h, 16).ok()) {
            Some(sign) => {
                all.push(sign);
                all.extend_from_slice(&part.as_bytes()[2..]);
            }
            None => {
                all.push(b'%');
                all.extend_from_slice(part.as_bytes());
            }
        }
    }
    String::from_utf8_lossy(&all).into_owned()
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

/// A server that has yet to hear that this device does not share through it any more.
#[derive(Clone, PartialEq, Eq)]
pub struct Left {
    pub server: Server,
    /// The files in which this device said what it has.
    pub files: Vec<String>,
}
/// If it has been out of reach for so long, it is gone.
const LOST: i64 = 30 * 86_400_000;

/// Whoever has it is the only one that does errands for this store.
pub struct Errands(pub(crate) Lock);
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

/// A file that was the same there and here, or that is to be.
struct Known {
    /// Empty if the server never had it, as far as is known.
    mark: String,
    /// It was to be deleted, because these files have all that was in it.
    gone: Option<Vec<String>>,
}
fn names(json: Option<String>) -> Option<Vec<String>> {
    json.map(|all| serde_json::from_str(&all).unwrap_or_default())
}
/// Notes that a file is here, so that it is missed if it is lost before the server has it.
pub(crate) fn expect(t: &Transaction, name: &str) -> Result<()> {
    t.prepare_cached(
        "INSERT INTO server_file (name, mark) SELECT ?, '' WHERE EXISTS (SELECT 1 FROM shared WHERE server IS NOT NULL)
         ON CONFLICT DO NOTHING",
    )?
    .execute([name])?;
    Ok(())
}
/// Notes that a file is the same there and here. If it was deleted meanwhile, it still is to be.
fn note(t: &Transaction, name: &str, mark: &str) -> Result<()> {
    t.prepare_cached(
        "INSERT INTO server_file (name, mark) VALUES (?, ?) ON CONFLICT DO UPDATE SET mark = excluded.mark",
    )?
    .execute([name, mark])?;
    Ok(())
}

/// Notes that a server has to be told, if this was shared through one.
pub(crate) fn leave(t: &Transaction, before: &Sharing, files: &[String]) -> Result<()> {
    let Some(address) = &before.server else { return Ok(()) };
    remember(t, &Left { server: Server::new(address, &before.code)?, files: files.to_vec() })
}
fn remember(t: &Transaction, Left { server: s, files }: &Left) -> Result<()> {
    let files = serde_json::to_string(files).expect("it is plain text");
    t.execute(
        "INSERT OR REPLACE INTO server_left VALUES (?, ?, ?, ?, ?, ?)",
        params![s.place, s.address, s.key, s.token, files, log::now()],
    )?;
    Ok(())
}

/// Which of the files that are `sent` now have what was in one that is to be deleted, beside those that are `there`.
/// Those that have it may be gone themselves by now, and others have it instead. `None` if nobody knows which: the
/// server may have lost them, or another device wrote them again.
fn needs(
    name: &str,
    known: &BTreeMap<String, Known>,
    there: &Listing,
    sent: &BTreeSet<&String>,
) -> Option<Vec<String>> {
    let (mut all, mut seen) = (BTreeSet::new(), BTreeSet::new());
    let mut left = vec![name];
    while let Some(name) = left.pop() {
        for next in known.get(name)?.gone.as_ref()? {
            if !seen.insert(next) || there.contains_key(next) {
                continue;
            }
            if sent.contains(next) {
                all.insert(next.clone());
            } else {
                left.push(next);
            }
        }
    }
    Some(all.into_iter().collect())
}

impl Store {
    /// Where the files are that are the same on a server.
    pub(crate) fn mirror(&self) -> PathBuf {
        self.folder.join("server")
    }

    /// Shares this store through a server, with a new code, or with that of another device: then both keep what they
    /// have and become the same. Whether the server knows the code is for the caller to find out before, and to
    /// [introduce](Self::introduce) this device. Nothing else is sent before the first [errands](Self::errands).
    pub fn share_on(&self, address: &str, code: Code, name: &str) -> Result<Sharing> {
        let server = Server::new(address, &code)?;
        if let Some(before) = self.server()?
            && before.place == server.place
        {
            self.same_file()?;
            self.change(|t| {
                // Another server does not have what this one has.
                if before.address != server.address {
                    t.execute("DELETE FROM server_file", [])?;
                }
                t.execute("UPDATE shared SET server = ?, name = ?", [address, name])?;
                Ok(())
            })?;
            return Ok(Sharing {
                folder: self.mirror(),
                server: Some(address.into()),
                code,
                name: name.into(),
            });
        }
        let (before, id) = (self.shared_folder()?, crate::Id(code.place()));
        self.leave_server()?;
        let alone = self.alone()?;
        // Something may be left of another time. Nobody uses it.
        self.clear_mirror()?;
        let sharing = self.share_through(&self.mirror(), id, code, name, Some(address))?;
        self.make_mirror(&sharing)?;
        drop(alone);
        self.leave_folder(before, id);
        Ok(sharing)
    }

    /// The first file for a server, which tells the other devices that this one is there. Without it, one that stops
    /// sharing at the same moment would take itself for the last one, and delete everything.
    pub fn introduce(&self, code: &Code, name: &str) -> Result<(String, Vec<u8>)> {
        self.introduction(crate::Id(code.place()), code, name)
    }

    pub(crate) fn clear_mirror(&self) -> Result<()> {
        match fs::remove_dir_all(self.mirror()) {
            Err(e) if e.kind() != ErrorKind::NotFound => Err(e.into()),
            _ => Ok(()),
        }
    }

    /// Makes the folder if this store is shared through a server and it is not there, or not any more.
    pub(crate) fn make_mirror(&self, s: &Sharing) -> Result<()> {
        let folder = self.mirror();
        let whose = folder.join("wax.json");
        let is_there = || ["log", "devices", "wax.json"].iter().all(|n| folder.join(n).exists());
        if s.server.is_none() || is_there() {
            return Ok(());
        }
        // What was to take the place of a file may be lost with the folder.
        self.stay()?;
        for within in ["log", "devices"] {
            crate::private_folder(&folder.join(within))?;
        }
        let id = crate::Id(s.code.place());
        let what = Whose {
            wax: 1,
            about: ABOUT.into(),
            id: sync::plain(id),
            proof: sync::hex(&Seal::new(&s.code, &id.0).proof()),
        };
        let made = sync::write(&whose, &serde_json::to_vec_pretty(&what).expect("it is plain text"));
        // Another thread may have been quicker.
        if is_there() { Ok(()) } else { made }
    }

    /// The server that this store is shared through, if it is one.
    pub fn server(&self) -> Result<Option<Server>> {
        let Some(sharing) = self.sharing()? else { return Ok(None) };
        sharing.server.map(|address| Server::new(&address, &sharing.code)).transpose()
    }

    /// The servers that have yet to hear that this device has stopped sharing through them. Each should delete the
    /// files of this device, or everything if there is no other one. Then it [has heard](Self::has_heard) it.
    pub fn servers_left(&self) -> Result<Vec<Left>> {
        let r = self.reader();
        let mut q =
            r.db.prepare_cached("SELECT place, address, key, token, files FROM server_left WHERE at > ?")?;
        let left = q.query_map([log::now() - LOST], |r| {
            let server = Server { place: r.get(0)?, address: r.get(1)?, key: r.get(2)?, token: r.get(3)? };
            let files = serde_json::from_str(&r.get::<_, String>(4)?).unwrap_or_default();
            Ok(Left { server, files })
        })?;
        Ok(left.collect::<rusqlite::Result<_>>()?)
    }
    pub fn has_heard(&self, left: &Left) -> Result<()> {
        self.change(|t| {
            t.execute(
                "DELETE FROM server_left WHERE place = ? OR at <= ?",
                params![left.server.place, log::now() - LOST],
            )?;
            Ok(())
        })
    }

    /// This device is about to share through this server again, so nobody may tell it any more that it does not. That
    /// could delete everything there. `None` if somebody is at it. Otherwise what it had yet to hear, if anything,
    /// in case that this device does not get there.
    pub fn comes_back(&self, server: &Server) -> Result<Option<Option<Left>>> {
        let all = self.errands_lock()?;
        if !all.0.try_take()? {
            return Ok(None);
        }
        let left = self.servers_left()?.into_iter().find(|l| l.server.place == server.place);
        if let Some(left) = &left {
            self.has_heard(left)?;
        }
        Ok(Some(left))
    }
    /// It did not get there, so the server still has to hear it.
    pub fn still_leaves(&self, left: &Left) -> Result<()> {
        self.change(|t| remember(t, left))
    }

    pub(crate) fn errands_lock(&self) -> Result<Errands> {
        Ok(Errands(Lock::open(&self.folder.join("lock-server"))?))
    }
    /// `None` if another program is at it.
    pub fn begin_errands(&self) -> Result<Option<Errands>> {
        let all = self.errands_lock()?;
        if !all.0.try_take()? {
            return Ok(None);
        }
        if let Some(sharing) = self.sharing()? {
            self.make_mirror(&sharing)?;
        }
        Ok(Some(all))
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
    fn known(&self) -> Result<BTreeMap<String, Known>> {
        let r = self.reader();
        let mut q = r.db.prepare_cached("SELECT name, mark, gone FROM server_file")?;
        let known =
            q.query_map([], |r| Ok((r.get(0)?, Known { mark: r.get(1)?, gone: names(r.get(2)?) })))?;
        Ok(known.collect::<rusqlite::Result<_>>()?)
    }

    /// The files that the server has, as far as is known here.
    pub(crate) fn got_there(&self) -> Result<BTreeSet<String>> {
        Ok(self.known()?.into_iter().filter(|(_, k)| !k.mark.is_empty()).map(|(name, _)| name).collect())
    }

    /// This device is about to delete a file from the folder, because others have all that is in it. So the server
    /// should as well, once it has those. Files that are gone without this come back.
    pub(crate) fn will_go(&self, name: &str, instead: &[String]) -> Result<()> {
        self.change(|t| {
            t.prepare_cached(
                "INSERT INTO server_file (name, mark, gone) SELECT ?, '', ?
                 WHERE EXISTS (SELECT 1 FROM shared WHERE server IS NOT NULL)
                 ON CONFLICT DO UPDATE SET gone = excluded.gone",
            )?
            .execute([name, &serde_json::to_string(instead).expect("it is plain text")])?;
            Ok(())
        })
    }
    /// Nothing is to be deleted on the server any more.
    fn stay(&self) -> Result<()> {
        self.change(|t| {
            t.execute("UPDATE server_file SET gone = NULL WHERE gone IS NOT NULL", [])?;
            Ok(())
        })
    }

    /// What has to be done to make the server and this device the same, given what the server has. `None` if it
    /// knows nothing of this store: then it gets everything, and nothing is deleted here.
    pub fn errands(&self, there: Option<&Listing>) -> Result<Vec<Errand>> {
        let nothing = Listing::new();
        // In this order, or what is deleted meanwhile would seem to be lost.
        let here = self.here()?;
        let known = self.known()?;
        let was = |name: &str| known.get(name).filter(|_| there.is_some());
        let there = there.unwrap_or(&nothing);
        let own = self.own_origins()?.first().map(|id| sync::device_name(*id));

        let instead: BTreeSet<&String> = known.values().filter_map(|k| k.gone.as_ref()).flatten().collect();
        let names: BTreeSet<&String> = here.keys().chain(there.keys()).chain(known.keys()).collect();
        let (mut get, mut drop, mut put, mut delete) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
        let (mut same, mut gone, mut lost) = (Vec::new(), Vec::new(), false);
        for name in names.into_iter().filter(|n| is_ours(n)) {
            let (r, l, k) = (there.get(name), here.get(name), was(name));
            let is_known = |mark: &String| k.is_some_and(|k| k.mark == *mark);
            let name = name.clone();
            match (r, l) {
                (Some(r), Some(l)) if r == l => {
                    if known.get(&name).is_none_or(|k| k.mark != *r) {
                        same.push((name, r.clone()));
                    }
                }
                // Whichever is not as it was is the newer one. Only this device writes what it says of itself.
                (Some(r), Some(l)) => {
                    if !is_known(l) && (is_known(r) || own.as_ref() == Some(&name)) {
                        put.push((name, Some(r.clone())));
                    } else {
                        get.push(Errand::Get { name, mark: r.clone() });
                    }
                }
                (Some(r), None) => match k.filter(|k| k.mark == *r) {
                    Some(Known { gone: Some(_), .. }) => delete.push((name, r.clone())),
                    k => {
                        lost |= k.is_some();
                        get.push(Errand::Get { name, mark: r.clone() });
                    }
                },
                (None, Some(l)) if is_known(l) => drop.push(Errand::Drop { name, mark: l.clone() }),
                (None, Some(_)) => put.push((name, None)),
                (None, None) => match known.get(&name) {
                    // It never got there, and others are still to be deleted because of what was in it.
                    Some(Known { gone: Some(_), .. }) if instead.contains(&name) => {}
                    k => {
                        lost |= k.is_some_and(|k| k.mark.is_empty() && k.gone.is_none());
                        gone.push(name);
                    }
                },
            }
        }
        if !same.is_empty() || !gone.is_empty() {
            self.change(|t| {
                same.iter().try_for_each(|(name, mark)| note(t, name, mark))?;
                let mut q = t.prepare_cached("DELETE FROM server_file WHERE name = ?")?;
                Ok(gone.iter().try_for_each(|name| q.execute([name]).map(|_| ()))?)
            })?;
        }
        // Files are missing here that nobody meant to delete. Then so may be those that were to take their place.
        if lost {
            self.stay()?;
            delete.clear();
        }
        // What a device says of itself goes last, because it is about the files.
        let (devices, log): (Vec<_>, Vec<_>) = put.into_iter().partition(|(n, _)| n.starts_with("devices/"));
        let sent: BTreeSet<&String> = log.iter().map(|(n, _)| n).collect();
        let mut delete: Vec<(Vec<String>, String, String)> = delete
            .into_iter()
            .filter_map(|(name, mark)| match needs(&name, &known, there, &sent) {
                Some(after) => Some((after, name, mark)),
                // Whoever has read it again can say better whether it may go.
                None => {
                    get.push(Errand::Get { name, mark });
                    None
                }
            })
            .collect();
        let replaced: BTreeSet<String> = delete.iter().flat_map(|(after, ..)| after).cloned().collect();
        let mut send = Vec::new();
        // Each as soon as it can be, to make room for what comes after that.
        let mut delete_after = |last: Option<&String>, send: &mut Vec<Errand>| {
            for (after, name, mark) in delete.extract_if(.., |(after, ..)| after.last() == last) {
                send.push(Errand::Delete { name, mark, after });
            }
        };
        delete_after(None, &mut send);
        for (name, was) in &log {
            let makes_room = replaced.contains(name);
            send.push(Errand::Put { name: name.clone(), was: was.clone(), makes_room });
            delete_after(Some(name), &mut send);
        }
        send.extend(devices.into_iter().map(|(name, was)| Errand::Put { name, was, makes_room: false }));
        // `log` comes after `devices` by name, and has to be here first.
        get.reverse();
        Ok([get, drop, send].concat())
    }

    /// Takes in a file that came from the server. False if it is not the one that was asked for, or not whole.
    pub fn take_in(&self, name: &str, mark: &str, file: &[u8]) -> Result<bool> {
        let is_whole = !file.is_empty() && file.len().is_multiple_of(4096) && file.len() as u64 <= LARGEST;
        if !is_ours(name) || !is_whole || self::mark(file) != mark || !self.is_on_server()? {
            return Ok(false);
        }
        sync::write(&self.mirror().join(name), file)?;
        self.change(|t| {
            t.execute("INSERT OR REPLACE INTO server_file (name, mark) VALUES (?, ?)", [name, mark])?;
            Ok(true)
        })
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
        self.change(|t| note(t, name, mark))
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
        assert_eq!(read("https://a%2Fb%40c%@a.b"), is("https://a.b", Some("a/b@c%")));
        assert!(read("https://two words@a.b").is_none() && read("https://two%20words@a.b").is_none());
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
