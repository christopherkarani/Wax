//! `wax sync`: the same memories on several devices.

use crate::{Outcome, Share, Time, count, is_agent, line, read_all, tell};
use std::{
    io::{self, BufRead, IsTerminal, Write},
    path::PathBuf,
    process::{Command, Stdio},
    time::Duration,
};
use wax::{Device, Sharing, Synced, Wax};

pub fn run(wax: &Wax, what: Option<Share>, out: &mut impl Write) -> Outcome {
    // Where the memories go, and who can read them, is for the user to say.
    if is_agent() && !matches!(what, None | Some(Share::Status)) {
        return Err("an agent runs this command, and only the user can decide about this".to_owned().into());
    }
    match what {
        Some(Share::Start { folder, name }) => {
            check_not_shared(wax)?;
            let s = wax.share(&place(folder)?, &name.unwrap_or_else(this_computer))?;
            writeln!(out, "Your memories are now shared through {}", s.folder.display())?;
            writeln!(out, "\n  {}\n", s.code)?;
            writeln!(out, "Keep this code. Every other device needs it, and whoever has it and the folder")?;
            writeln!(out, "can read your memories. `wax sync code` prints it again.")?;
            writeln!(out, "\nOn another device, once the folder has arrived there:")?;
            writeln!(out, "  wax sync join {}\n", quoted(&s))?;
            out.flush()?;
            now(wax, out)
        }
        Some(Share::Join { folder, name }) => {
            check_not_shared(wax)?;
            let folder = place(folder)?;
            if io::stdin().is_terminal() {
                tell("The code that the other device gave you: ");
            }
            let mut code = String::new();
            io::stdin().lock().read_line(&mut code)?;
            wax.join(&folder, &code, &name.unwrap_or_else(this_computer))?;
            now(wax, out)?;
            read_all(wax)
        }
        Some(Share::Code) => {
            let s = wax.sharing()?.ok_or_else(not_shared)?;
            Ok(writeln!(out, "{}", s.code)?)
        }
        Some(Share::Status) => {
            let s = wax.sharing()?.ok_or_else(not_shared)?;
            writeln!(out, "Shared through {}", s.folder.display())?;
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
            wax.stop_sharing()?;
            Ok(writeln!(out, "This device does not share any more. All memories stay where they are.")?)
        }
        None => {
            wax.sharing()?.ok_or_else(not_shared)?;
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
        Some(s) => Err(format!(
            "this store is shared through {} already; `wax sync stop` ends that",
            s.folder.display()
        )
        .into()),
        None => Ok(()),
    }
}

fn now(wax: &Wax, out: &mut impl Write) -> Outcome {
    // It may be a lot the first time, and stops only when it is done.
    let done = loop {
        if let Some(done) = wax.sync(Duration::from_secs(3600), false)? {
            break done;
        }
    };
    let Synced { new, sent, erased, waiting, unreadable, .. } = done;
    let damaged = &done.damaged;
    writeln!(out, "Sent {}, and got {new}.", count(sent, "memory", "memories"))?;
    if erased > 0 {
        let some = count(erased, "memory", "memories");
        writeln!(out, "Erased {some} that another device was told to forget.")?;
    }
    if waiting + unreadable > 0 {
        let some = count(waiting + unreadable, "file", "files");
        writeln!(out, "{some} in the folder cannot be read yet. They may still be on their way.")?;
    }
    for f in damaged {
        writeln!(out, "{} must be damaged. You can delete it.", f.display())?;
    }
    list(wax, &done.devices, out)
}

/// Takes what is forgotten out of the shared folder at once, and says who has yet to erase it.
pub fn after_forgetting(wax: &Wax, out: &mut impl Write) -> Outcome {
    if wax.sharing()?.is_none() {
        return Ok(());
    }
    let Ok(Some(done)) = wax.sync(Duration::from_secs(20), false) else {
        return Ok(writeln!(
            out,
            "It is still in the shared folder, which cannot be used now. Wax tries again later."
        )?);
    };
    if !done.clean {
        let still = if done.unreadable + done.waiting + done.damaged.len() == 0 {
            "It is still in the shared folder."
        } else {
            "It may still be in the shared folder, where some files cannot be read yet."
        };
        writeln!(out, "{still} Wax tries again later.")?;
    }
    let left: Vec<String> =
        done.devices.iter().filter(|d| d.to_forget > 0).map(|d| called(d, &done.devices)).collect();
    if !left.is_empty() {
        writeln!(out, "Not yet erased on {}. That happens when Wax next runs there.", left.join(", "))?;
    }
    Ok(())
}

/// The name of a device, unless this one has it too. Then the other may be from before a backup was
/// restored, or it is a clone.
fn called(d: &Device, all: &[Device]) -> String {
    let same = !d.here && all.iter().any(|h| h.here && h.name == d.name);
    line(&d.name, 40) + if same { " (another copy)" } else { "" }
}

fn list(wax: &Wax, devices: &[Device], out: &mut impl Write) -> Outcome {
    let moments = wax.moments(&devices.iter().map(|d| d.at).collect::<Vec<_>>())?;
    for (d, at) in devices.iter().zip(moments) {
        let name = called(d, devices);
        if d.here {
            writeln!(out, "{name}: this device")?;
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

/// The folder for a shell.
fn quoted(s: &Sharing) -> String {
    let path = s.folder.display().to_string();
    let plain = |c: char| c.is_alphanumeric() || "/._-~\\:".contains(c);
    if path.chars().all(plain) { path } else { format!("\"{path}\"") }
}

fn place(folder: Option<PathBuf>) -> Result<PathBuf, String> {
    if let Some(f) = folder {
        return Ok(f);
    }
    let drive = std::env::home_dir().map(|h| h.join("Library/Mobile Documents/com~apple~CloudDocs"));
    match drive.filter(|d| cfg!(target_vendor = "apple") && d.is_dir()) {
        Some(d) => Ok(d.join("Wax")),
        None => Err("say which folder, such as one in your Dropbox".into()),
    }
}

/// What the user calls this computer.
fn this_computer() -> String {
    let ask = |program: &str, with: &[&str]| {
        let done = Command::new(program).args(with).stderr(Stdio::null()).output().ok()?;
        let name = String::from_utf8(done.stdout).ok()?.trim().to_owned();
        (done.status.success() && !name.is_empty()).then_some(name)
    };
    let name = if cfg!(target_vendor = "apple") {
        ask("/usr/sbin/scutil", &["--get", "ComputerName"])
    } else {
        std::env::var("COMPUTERNAME").ok().or_else(|| ask("hostname", &[]))
    };
    name.unwrap_or_else(|| "a computer".into())
}
