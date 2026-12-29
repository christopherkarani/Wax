//! `wax sync`: the same memories on several devices.

use crate::{Outcome, Share, Time, count, is_agent, line, read_all, tell};
use std::{
    io::{self, BufRead, IsTerminal, Write},
    path::PathBuf,
    process::{Command, Stdio},
    time::Duration,
};
use wax::{Device, Sharing, Synced, Through, Wax};

pub fn run(wax: &Wax, what: Option<Share>, out: &mut impl Write) -> Outcome {
    // Where the memories go, and who can read them, is for the user to say.
    if is_agent() && !matches!(what, None | Some(Share::Status)) {
        return Err("an agent runs this command, and only the user can decide about this".to_owned().into());
    }
    match what {
        Some(Share::Start { place, name }) => {
            check_not_shared(wax)?;
            let name = name.unwrap_or_else(this_computer);
            let (s, has_key) = match place_of(place)? {
                Through::Folder(folder) => (wax.share(&folder, &name)?, false),
                Through::Server(address) => (wax.share_on(&address, &name)?, address.contains('@')),
            };
            writeln!(out, "Your memories are now shared through {}", through(&s))?;
            writeln!(out, "\n  {}\n", s.code)?;
            if s.server.is_some() {
                writeln!(
                    out,
                    "Keep this code. Every other device needs it, and whoever has it can read your"
                )?;
                writeln!(out, "memories. The server cannot. `wax sync code` prints it again.")?;
                let key =
                    if has_key { ", with the server's key in front of the address as here" } else { "" };
                writeln!(out, "\nOn another device{key}:")?;
            } else {
                writeln!(
                    out,
                    "Keep this code. Every other device needs it, and whoever has it and the folder"
                )?;
                writeln!(out, "can read your memories. `wax sync code` prints it again.")?;
                writeln!(out, "\nOn another device, once the folder has arrived there:")?;
            }
            writeln!(out, "  wax sync join {}\n", quoted(&through(&s)))?;
            out.flush()?;
            now(wax, out)
        }
        Some(Share::Join { place, name }) => {
            check_not_shared(wax)?;
            let place = place_of(place)?;
            if io::stdin().is_terminal() {
                tell("The code that the other device gave you: ");
            }
            let mut code = String::new();
            io::stdin().lock().read_line(&mut code)?;
            let name = name.unwrap_or_else(this_computer);
            match place {
                Through::Folder(folder) => wax.join(&folder, &code, &name)?,
                Through::Server(address) => wax.join_on(&address, &code, &name)?,
            };
            now(wax, out)?;
            read_all(wax)
        }
        Some(Share::Code) => {
            let s = wax.sharing()?.ok_or_else(not_shared)?;
            Ok(writeln!(out, "{}", s.code)?)
        }
        Some(Share::Status) => {
            let s = wax.sharing()?.ok_or_else(not_shared)?;
            writeln!(out, "Shared through {}", through(&s))?;
            // What the devices say is on the server, and here only from the last time.
            if s.server.is_some()
                && let Err(e) = wax.sync(Duration::from_secs(20), true)
            {
                writeln!(out, "{e}. This is how it was the last time:")?;
            }
            list(wax, &wax.devices()?, out)
        }
        Some(Share::Remove { device }) => {
            let all: Vec<Device> =
                wax.devices()?.into_iter().filter(|d| !d.here && d.name == device).collect();
            match &*all {
                [] => Err(format!("there is no device called {device}").into()),
                [one] => Ok(wax.remove_device(one.id)?),
                // Two may have the same name. The one that was heard of last is most likely in use.
                [.., last] => {
                    wax.remove_device(last.id)?;
                    let at = wax.moments(&[last.at])?[0];
                    Ok(writeln!(
                        out,
                        "Of {} with this name, that was the one last heard of on {}.",
                        all.len(),
                        Time(at)
                    )?)
                }
            }
        }
        Some(Share::Stop) => {
            wax.sharing()?.ok_or_else(not_shared)?;
            let told = wax.stop_sharing()?;
            writeln!(out, "This device does not share any more. All memories stay where they are.")?;
            if !told {
                writeln!(
                    out,
                    "The server could not be reached. It hears of it later, while the Wax app is open or with `wax sync`."
                )?;
            }
            Ok(())
        }
        None => {
            if wax.sharing()?.is_none() {
                // One that it was shared through may not have heard that it is not any more.
                if !wax.tell_servers(Duration::from_secs(20))? {
                    writeln!(out, "The server that it was shared through cannot be reached yet.")?;
                }
                return Err(not_shared().into());
            }
            now(wax, out)
        }
    }
}

fn not_shared() -> String {
    "this store is not shared yet; `wax sync start` does that, or `wax sync join` if another device has"
        .into()
}

fn check_not_shared(wax: &Wax) -> Outcome {
    match wax.sharing()? {
        Some(s) => {
            Err(format!("this store is shared through {} already; `wax sync stop` ends that", through(&s))
                .into())
        }
        None => Ok(()),
    }
}

pub fn now(wax: &Wax, out: &mut impl Write) -> Outcome {
    // It may be a lot the first time, and stops only when it is done.
    let done = loop {
        if let Some(done) = wax.sync(Duration::from_secs(3600), false)? {
            break done;
        }
    };
    let Synced { new, sent, erased, told, waiting, unreadable, .. } = done;
    let there = there(wax)?;
    let damaged = &done.damaged;
    if new + sent + told + erased == 0 {
        writeln!(out, "There was nothing new to send or to get.")?;
    } else if new + sent > 0 {
        writeln!(out, "Sent {}, and got {new}.", count(sent, "memory", "memories"))?;
    }
    if told > 0 {
        writeln!(out, "Told the others to forget {}.", count(told, "memory", "memories"))?;
    }
    if erased > 0 {
        let some = count(erased, "memory", "memories");
        writeln!(out, "Erased {some} that another device was told to forget.")?;
    }
    if waiting + unreadable > 0 {
        let some = count(waiting + unreadable, "file", "files");
        writeln!(out, "{some} {there} cannot be read yet. They may still be on their way.")?;
    }
    for f in damaged {
        writeln!(out, "{} must be damaged. You can delete it.", f.display())?;
    }
    list(wax, &done.devices, out)
}

/// Takes what is forgotten away from where it is shared at once, and says who has yet to erase it.
pub fn after_forgetting(wax: &Wax, out: &mut impl Write) -> Outcome {
    if wax.sharing()?.is_none() {
        return Ok(());
    }
    let there = there(wax)?;
    let Ok(Some(done)) = wax.sync(Duration::from_secs(20), false) else {
        return Ok(writeln!(out, "It is still {there}, which cannot be used now. Wax tries again later.")?);
    };
    if !done.clean {
        let still = if done.unreadable + done.waiting + done.damaged.len() == 0 {
            format!("It is still {there}.")
        } else {
            format!("It may still be {there}, where some files cannot be read yet.")
        };
        writeln!(out, "{still} Wax tries again later.")?;
    }
    let left = |unreadable| {
        let those = done.devices.iter().filter(move |d| d.to_forget > 0 && d.unreadable == unreadable);
        let mut names: Vec<String> = those.map(|d| called(d, &done.devices)).collect();
        names.dedup();
        names.join(", ")
    };
    if !left(false).is_empty() {
        writeln!(out, "Not yet erased on {}. That happens when Wax next runs there.", left(false))?;
    }
    if !left(true).is_empty() {
        writeln!(out, "What {} has cannot be read now. It may not be erased there yet.", left(true))?;
    }
    Ok(())
}

/// The name of a device, unless this one has it too. Then the other may be from before a backup was
/// restored, or it is a clone.
fn called(d: &Device, all: &[Device]) -> String {
    let same = !d.here && all.iter().any(|h| h.here && h.name == d.name);
    line(&d.name, 40) + if same { " (another copy)" } else { "" }
}

pub fn list(wax: &Wax, devices: &[Device], out: &mut impl Write) -> Outcome {
    let moments = wax.moments(&devices.iter().map(|d| d.at).collect::<Vec<_>>())?;
    for (d, at) in devices.iter().zip(moments) {
        let name = called(d, devices);
        if d.here {
            writeln!(out, "{name}: this device")?;
            continue;
        }
        if d.unreadable {
            writeln!(out, "{name}: what it has cannot be read now. Its file may still be on its way.")?;
            continue;
        }
        let mut left = Vec::new();
        if d.behind > 0 {
            left.push(format!("{} to get", count(d.behind as usize, "memory", "memories")));
        }
        if d.to_forget > 0 {
            left.push(format!("{} to forget", d.to_forget));
        }
        let state = if left.is_empty() { "everything".into() } else { left.join(" and ") };
        writeln!(out, "{name}: has {state}, last heard of {}", Time(at))?;
    }
    Ok(())
}

/// The address of the server, or the folder.
pub fn through(s: &Sharing) -> String {
    s.address().unwrap_or_else(|| s.folder.display().to_string())
}

fn there(wax: &Wax) -> Result<&'static str, wax::Error> {
    let on_server = wax.sharing()?.is_some_and(|s| s.server.is_some());
    Ok(if on_server { "on the server" } else { "in the shared folder" })
}

/// For a shell.
pub fn quoted(place: &str) -> String {
    let plain = |c: char| c.is_alphanumeric() || "/._-~\\:".contains(c);
    if place.chars().all(plain) { place.into() } else { format!("\"{place}\"") }
}

/// A folder, or the address of a server.
pub fn given(place: PathBuf) -> Through {
    let is_address = |p: &&str| {
        let p = p.to_ascii_lowercase();
        p.starts_with("https://") || p.starts_with("http://")
    };
    match place.to_str().filter(is_address) {
        Some(address) => Through::Server(address.into()),
        None => Through::Folder(place),
    }
}

/// The place that the user said, or the one that most have.
fn place_of(said: Option<PathBuf>) -> Result<Through, String> {
    if let Some(p) = said {
        return Ok(given(p));
    }
    let drive = std::env::home_dir().map(|h| h.join("Library/Mobile Documents/com~apple~CloudDocs"));
    match drive.filter(|d| cfg!(target_vendor = "apple") && d.is_dir()) {
        Some(d) => Ok(Through::Folder(d.join("Wax"))),
        None => Err("say which folder, such as one in your Dropbox, or the address of a Wax server".into()),
    }
}

/// What another program says, if it says anything.
fn ask(program: &str, with: &[&str]) -> Option<String> {
    let done = Command::new(program).args(with).stderr(Stdio::null()).output().ok()?;
    let name = String::from_utf8(done.stdout).ok()?.trim().to_owned();
    (done.status.success() && !name.is_empty()).then_some(name)
}

/// What the user is called.
pub fn this_user() -> Option<String> {
    let whole = if cfg!(target_vendor = "apple") { ask("/usr/bin/id", &["-F"]) } else { None };
    whole.or_else(|| std::env::var("USER").or_else(|_| std::env::var("USERNAME")).ok())
}

/// What the user calls this computer.
fn this_computer() -> String {
    let name = if cfg!(target_vendor = "apple") {
        ask("/usr/sbin/scutil", &["--get", "ComputerName"])
    } else {
        std::env::var("COMPUTERNAME").ok().or_else(|| ask("hostname", &[]))
    };
    name.unwrap_or_else(|| "a computer".into())
}
