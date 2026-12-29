//! `wax notes`: has a language model that the user already has write notes about conversations.
//!
//! Which command to run is the user's choice and nobody else's. So it is kept with the user's own settings and not in
//! the store, which may come from somewhere else, and an agent can neither turn this on nor say what to run.

use crate::{Notes, Outcome, count, is_agent, line, tell, usual_store};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
    collections::BTreeMap,
    ffi::OsStr,
    fs::{self, File, TryLockError},
    io::{self, Read, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        mpsc::{Receiver, channel},
    },
    thread,
    time::{Duration, Instant, SystemTime},
};
use wax::Wax;

/// Set for what writes notes. If that is an agent with the hooks of Wax, they keep still.
pub const WRITES: &str = "WAX_WRITES_NOTES";
/// Requests in a day that nobody waits for, and at once if the user asks for it, unless the user says how many.
const A_DAY: u32 = 20;
const AT_ONCE: usize = 10;
/// Nobody asks again by itself for so long after it did not work: perhaps there is no network, or the user has asked
/// as often as an account allows. In milliseconds, like all times here.
const REST: i64 = 60 * 60_000;
const DAY: i64 = 24 * REST;
/// A model that says nothing for so long has stopped.
const LONGEST: Duration = Duration::from_secs(10 * 60);
/// More than any answer has, in bytes.
const MUCH: u64 = 1 << 20;

/// What the user wants for a store.
#[derive(Clone, Serialize, Deserialize)]
struct Wish {
    /// Instead of Claude Code.
    with: Option<String>,
    a_day: u32,
}

/// What was asked by itself for a store.
#[derive(Clone, Default, Serialize, Deserialize)]
struct Asked {
    /// When each request of the last day was.
    at: Vec<i64>,
    /// When it last did not work, and why.
    failed: Option<(i64, String)>,
}

/// Something that is kept for each store.
struct Kept(PathBuf, &'static str);
const WISHES: &str = "notes.json";
const PAST: &str = "notes-asked.json";

impl Kept {
    fn of(store: &Path, what: &'static str) -> Result<Self, String> {
        Ok(Self(fs::canonicalize(store).map_err(|e| format!("{}: {e}", store.display()))?, what))
    }
    fn file(&self) -> Result<PathBuf, String> {
        let usual = usual_store().ok_or("it is not clear where your files are")?;
        Ok(usual.with_file_name(self.1))
    }
    fn all<T: DeserializeOwned>(&self) -> Result<BTreeMap<String, T>, String> {
        let file = self.file()?;
        match fs::read(&file) {
            Ok(b) => serde_json::from_slice(&b).map_err(|e| format!("{}: {e}", file.display())),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(BTreeMap::new()),
            Err(e) => Err(format!("{}: {e}", file.display())),
        }
    }
    fn get<T: DeserializeOwned>(&self) -> Result<Option<T>, String> {
        Ok(self.all()?.remove(&*self.0.to_string_lossy()))
    }
    fn set<T: Serialize + DeserializeOwned>(&self, new: Option<T>) -> Result<(), String> {
        let (mut all, name) = (self.all::<T>()?, self.0.to_string_lossy().into_owned());
        match new {
            Some(new) => all.insert(name, new),
            None => all.remove(&name),
        };
        let file = self.file()?;
        // Whoever reads it at the same time finds the old one or the new one.
        let new = file.with_extension(format!("new-{}", std::process::id()));
        let write = || {
            wax::private_folder(file.parent().unwrap_or(Path::new(".")))?;
            // The command that writes notes may have a key in it.
            wax::private_file(&new, true)?.write_all(&serde_json::to_vec_pretty(&all)?)?;
            fs::rename(&new, &file)
        };
        write().map_err(|e| format!("{}: {e}", file.display()))
    }
}

pub fn run(wax: &Wax, store: &Path, what: Option<Notes>, json: bool, out: &mut impl Write) -> Outcome {
    let wishes = Kept::of(store, WISHES)?;
    let wish: Option<Wish> = wishes.get()?;
    match what {
        None if json => {
            let asked = lately(&Kept::of(store, PAST)?)?;
            let state = serde_json::json!({
                "on": wish.is_some(),
                "with": wish.as_ref().and_then(|w| w.with.clone()),
                "a_day": wish.as_ref().map_or(A_DAY, |w| w.a_day),
                "there": wish.is_some_and(|w| w.with.is_some()) || claude().is_some(),
                "asked": asked.at.len(),
                "trouble": asked.failed.map(|f| f.1),
                "written": wax.notes()?,
                "wanted": wax.notes_wanted()?,
            });
            writeln!(out, "{state}")?;
        }
        None => {
            match &wish {
                Some(w) => writeln!(
                    out,
                    "{} writes notes about your conversations when they are over, at most {} a day.",
                    name(w.with.as_deref()),
                    w.a_day
                )?,
                None => writeln!(out, "Nobody writes notes about your conversations by itself.")?,
            }
            let asked = lately(&Kept::of(store, PAST)?)?;
            if wish.is_some() {
                writeln!(out, "It was asked {} in the last 24 hours.", times(asked.at.len()))?;
            }
            if let Some((_, why)) = asked.failed {
                writeln!(out, "The last time, this did not work: {why}")?;
            }
            writeln!(out, "There {}.", are(wax.notes()?, "note", "notes"))?;
            match wax.notes_wanted()? {
                0 => writeln!(out, "None is missing.")?,
                n => writeln!(
                    out,
                    "{} without one. `wax notes write` has the latest written now.",
                    is_or_are(n)
                )?,
            }
        }
        Some(Notes::On { with, a_day }) => {
            if is_agent() {
                return Err(ONLY_THE_USER.to_owned().into());
            }
            // Whoever changes one thing has not taken back the other, least of all who gets to read all of it.
            let with = with.or(wish.as_ref().and_then(|w| w.with.clone()));
            if with.is_none() && claude().is_none() {
                return Err(NO_CLAUDE.to_owned().into());
            }
            let wish = Wish { with, a_day: a_day.or(wish.map(|w| w.a_day)).unwrap_or(A_DAY) };
            wishes.set(Some(wish.clone()))?;
            let who = name(wish.with.as_deref());
            writeln!(
                out,
                "From now on, {who} writes notes about your conversations when they are over, at most {} a day.",
                wish.a_day
            )?;
            writeln!(
                out,
                "For that, it gets to read them. If you forget something, Wax erases the notes about it as well, but it cannot erase what others keep of what they were sent."
            )?;
            match wax.notes_wanted()? {
                0 => {}
                n => writeln!(
                    out,
                    "{} without one so far. `wax notes write` has the latest written now.",
                    is_or_are(n)
                )?,
            }
        }
        Some(Notes::Off) => {
            wishes.set::<Wish>(None)?;
            writeln!(out, "Nobody writes notes by itself any more. Those that there are stay.")?;
        }
        Some(Notes::Write { with, most, by_itself }) => {
            // An agent may have done what happens after each answer anyway, but no more than that.
            if is_agent() && (with.is_some() || most.is_some()) {
                return Err(ONLY_THE_USER.to_owned().into());
            }
            if by_itself || is_agent() {
                return Ok(quietly(wax, store)?);
            }
            let with = with.or(wish.and_then(|w| w.with));
            let _one = one_at_a_time()?
                .ok_or("somebody is writing notes already; try again in a few minutes".to_owned())?;
            let most = most.unwrap_or(AT_ONCE);
            let mut done = 0;
            while done < most {
                let Some(next) = wax.next_note()? else { break };
                let place = if next.space.is_empty() { String::new() } else { line(&next.space, 60) + ": " };
                write!(out, "{place}{}… ", count(next.messages, "message", "messages"))?;
                out.flush()?;
                let start = Instant::now();
                let answer = ask(with.as_deref(), &next.prompt, false);
                if answer.is_err() {
                    wax.save_note(next.ticket, None)?;
                    writeln!(out)?;
                }
                match wax.save_note(next.ticket, Some(&answer?)) {
                    Ok(Some(_)) => writeln!(out, "written in {:.0} s", start.elapsed().as_secs_f32())?,
                    Ok(None) => writeln!(out, "nothing to note")?,
                    Err(e) => writeln!(out, "{e}")?,
                }
                out.flush()?;
                done += 1;
            }
            wax.settle(Duration::from_secs(60))?;
            match (done, wax.notes_wanted()?) {
                (0, _) => tell("There is nothing to write about.\n"),
                (_, 0) => {}
                (_, n) => tell(&format!("{} without one. `--most` says how many to write.\n", is_or_are(n))),
            }
        }
    }
    Ok(())
}

const ONLY_THE_USER: &str = "an agent runs this command, and only the user can decide who gets to read conversations, in a terminal where no agent runs commands or in the Wax app";
const NO_CLAUDE: &str = "Claude Code is not there, so say what writes them: a command that reads a request from standard input and prints the answer, as in `wax notes on --with 'llm -m gpt-5'`";

/// Writes the notes that are wanted, if the user has turned this on, and no more than the user allows. Nobody sees what
/// comes of it, so it is noted if it does not work.
fn quietly(wax: &Wax, store: &Path) -> Result<(), String> {
    let (wishes, past) = (Kept::of(store, WISHES)?, Kept::of(store, PAST)?);
    let Some(_one) = one_at_a_time()? else { return Ok(()) };
    loop {
        // The user may have changed it in the meantime.
        let Some(wish) = wishes.get::<Wish>()? else { return Ok(()) };
        let mut asked = lately(&past)?;
        if !is_due(&wish, &asked) {
            return Ok(());
        }
        let Some(next) = wax.next_note().map_err(|e| e.to_string())? else { return Ok(()) };
        asked.at.push(now());
        past.set(Some(asked.clone()))?;
        let answer = ask(wish.with.as_deref(), &next.prompt, true);
        let saved = wax.save_note(next.ticket, answer.as_deref().ok()).map_err(|e| e.to_string());
        asked.failed = answer.and(saved).err().map(|why| (now(), why));
        past.set(Some(asked))?;
        // It is found by the next question, whoever asks.
        wax.settle(Duration::from_secs(60)).map_err(|e| e.to_string())?;
    }
}

/// Whether something may be asked by itself now.
fn is_due(wish: &Wish, asked: &Asked) -> bool {
    let rests = asked.failed.as_ref().is_some_and(|f| (f.0..f.0 + REST).contains(&now()));
    !rests && asked.at.len() < wish.a_day as usize
}

/// What was asked in the last day.
fn lately(past: &Kept) -> Result<Asked, String> {
    let mut asked: Asked = past.get()?.unwrap_or_default();
    let now = now();
    // If the clock was wrong before, they count for nothing.
    asked.at.retain(|&at| (now - DAY..=now).contains(&at));
    Ok(asked)
}

fn now() -> i64 {
    SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64)
}

/// Has the notes written that are wanted now, by a program that goes on after this one, if the user has turned that on.
pub fn begin(store: &Path) -> Result<(), String> {
    let Some(wish) = Kept::of(store, WISHES)?.get::<Wish>()? else { return Ok(()) };
    if !is_due(&wish, &lately(&Kept::of(store, PAST)?)?) {
        return Ok(());
    }
    let me = std::env::current_exe().map_err(|e| e.to_string())?;
    let mut c = Command::new(me);
    c.arg("--store").arg(store).args(["notes", "write", "--by-itself"]);
    c.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    // Whoever ends the hook must not end this.
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut c, 0);
    #[cfg(windows)]
    // CREATE_NO_WINDOW and CREATE_NEW_PROCESS_GROUP.
    std::os::windows::process::CommandExt::creation_flags(&mut c, 0x0800_0000 | 0x0000_0200);
    c.spawn().map_err(|e| e.to_string())?;
    Ok(())
}

/// `None` if somebody else writes notes. For as long as the file is open, nobody else does.
fn one_at_a_time() -> Result<Option<File>, String> {
    let usual = usual_store().ok_or("it is not clear where your files are")?;
    let open = || {
        wax::private_folder(usual.parent().unwrap_or(Path::new(".")))?;
        File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(usual.with_file_name("notes.lock"))
    };
    let file = open().map_err(|e| format!("notes.lock: {e}"))?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(TryLockError::WouldBlock) => Ok(None),
        Err(TryLockError::Error(e)) => Err(format!("notes.lock: {e}")),
    }
}

/// Has a command answer a request.
fn ask(with: Option<&str>, prompt: &str, by_itself: bool) -> Result<String, String> {
    let mut c = match with {
        Some(with) if cfg!(windows) => {
            let mut c = Command::new("cmd");
            c.arg("/C").arg(with);
            c
        }
        Some(with) => {
            let mut c = Command::new("sh");
            c.arg("-c").arg(with);
            c
        }
        None => {
            let mut c = Command::new(claude().ok_or(NO_CLAUDE)?);
            // It knows nothing but the request, can do nothing but answer it, and keeps nothing of it on this computer.
            c.args(["-p", "--model", "sonnet", "--system-prompt", "You write notes about conversations."]);
            c.args([
                "--tools",
                "",
                "--setting-sources",
                "",
                "--strict-mcp-config",
                "--disable-slash-commands",
            ]);
            c.args(["--no-session-persistence", "--output-format", "text"]);
            c
        }
    };
    for (name, _) in std::env::vars_os().filter(|(name, _)| is_about_the_moment(name)) {
        c.env_remove(name);
    }
    let folder = Empty::new()?;
    c.env(WRITES, "1").current_dir(&folder.0);
    c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    // Then all that it starts can be stopped with it. If the user waits for it, Ctrl-C has to reach it.
    #[cfg(unix)]
    if by_itself {
        std::os::unix::process::CommandExt::process_group(&mut c, 0);
    }
    let who = name(with);
    let mut child = c.spawn().map_err(|e| format!("{who} cannot be started: {e}"))?;
    let (mut to, prompt) = (child.stdin.take().expect("it is piped"), prompt.to_owned());
    // It may answer without having read all of it.
    thread::spawn(move || to.write_all(prompt.as_bytes()));
    let said = Heard::from(child.stdout.take().expect("it is piped"));
    let complaint = Heard::from(child.stderr.take().expect("it is piped"));
    let end = Instant::now() + LONGEST;
    let done = loop {
        match child.try_wait().map_err(|e| e.to_string())? {
            Some(done) => break done,
            None if Instant::now() > end => {
                stop(&mut child, by_itself);
                return Err(format!("{who} did not answer for {} minutes", LONGEST.as_secs() / 60));
            }
            None => thread::sleep(Duration::from_millis(50)),
        }
    };
    let said = said.all();
    if done.success() {
        return Ok(said);
    }
    let complaint = complaint.all();
    // Claude Code complains on standard output.
    let why = [complaint, said].iter().map(|w| line(w, 300)).find(|w| !w.is_empty());
    Err(format!("{who} failed: {}", why.unwrap_or_else(|| done.to_string())))
}

/// Ends a command that has stopped to answer, and what it started if that can be known.
fn stop(child: &mut Child, is_leader: bool) {
    let id = child.id().to_string();
    let quiet = |c: &mut Command| _ = c.stdout(Stdio::null()).stderr(Stdio::null()).status();
    if cfg!(windows) {
        quiet(Command::new("taskkill").args(["/T", "/F", "/PID", &id]));
    } else if is_leader {
        quiet(Command::new("kill").args(["-s", "KILL", "--", &format!("-{id}")]));
    }
    let _ = child.kill();
    let _ = child.wait();
}

/// What a command says, which is read while it runs.
struct Heard {
    text: Arc<Mutex<Vec<u8>>>,
    end: Receiver<()>,
}
impl Heard {
    fn from(from: impl Read + Send + 'static) -> Self {
        let text = Arc::<Mutex<Vec<u8>>>::default();
        let (give, end) = channel();
        let to = text.clone();
        thread::spawn(move || {
            let (mut from, mut some) = (from.take(MUCH), [0; 1 << 13]);
            while let Ok(n @ 1..) = from.read(&mut some) {
                to.lock().unwrap_or_else(|e| e.into_inner()).extend(&some[..n]);
            }
            let _ = give.send(());
        });
        Self { text, end }
    }
    /// All of it, once the command has ended. Something that it started may go on and still have the pipe, which says
    /// nothing any more that anybody waits for.
    fn all(self) -> String {
        let _ = self.end.recv_timeout(Duration::from_secs(2));
        String::from_utf8_lossy(&self.text.lock().unwrap_or_else(|e| e.into_inner())).into_owned()
    }
}

/// A folder with nothing in it that could tell the model anything. It is gone when this is dropped.
struct Empty(PathBuf);
impl Empty {
    fn new() -> Result<Self, String> {
        let folder = std::env::temp_dir().join(format!("wax-notes-{}-{}", std::process::id(), now()));
        // This fails if somebody else has made it.
        fs::create_dir(&folder).map_err(|e| format!("{}: {e}", folder.display()))?;
        Ok(Self(folder))
    }
}
impl Drop for Empty {
    fn drop(&mut self) {
        // Not what is in it, if a command left something there.
        let _ = fs::remove_dir(&self.0);
    }
}

/// Whether a variable is about the conversation in which this runs, so that an agent that is asked must not see it. How
/// to reach its model is not, such as an account or another folder for its settings.
fn is_about_the_moment(name: &OsStr) -> bool {
    const KEEP: [&str; 9] = [
        "CLAUDE_CONFIG_DIR",
        "CLAUDE_CODE_OAUTH_",
        "CLAUDE_CODE_USE_",
        "CLAUDE_CODE_SKIP_",
        "CLAUDE_CODE_CLIENT_",
        "CLAUDE_CODE_PROXY_",
        "CLAUDE_CODE_CERT_",
        "CLAUDE_CODE_GIT_BASH_PATH",
        "CODEX_HOME",
    ];
    let name = name.to_string_lossy();
    (name.starts_with("CLAUDE") || name.starts_with("CODEX")) && !KEEP.iter().any(|k| name.starts_with(k))
}

/// Where Claude Code is.
fn claude() -> Option<PathBuf> {
    let path = std::env::var_os("PATH").unwrap_or_default();
    let mut folders: Vec<PathBuf> = std::env::split_paths(&path).filter(|p| p.is_absolute()).collect();
    // An app for the Mac does not get what the user's terminal has.
    if let Some(home) = std::env::home_dir() {
        folders.extend([".local/bin", ".claude/local", ".npm-global/bin"].map(|f| home.join(f)));
    }
    if cfg!(target_vendor = "apple") {
        folders.extend(["/opt/homebrew/bin", "/usr/local/bin"].map(PathBuf::from));
    }
    let names: &[&str] = if cfg!(windows) { &["claude.exe", "claude.cmd"] } else { &["claude"] };
    folders.iter().flat_map(|f| names.iter().map(|n| f.join(n))).find(|f| f.is_file())
}

/// What to call whoever writes.
fn name(with: Option<&str>) -> String {
    with.map_or("Claude Code".into(), |w| format!("`{}`", line(w, 60)))
}
fn times(n: usize) -> String {
    match n {
        1 => "once".into(),
        n => format!("{n} times"),
    }
}
fn are(n: u64, one: &str, several: &str) -> String {
    let is = if n == 1 { "is" } else { "are" };
    format!("{is} {}", count(n as usize, one, several))
}
fn is_or_are(n: usize) -> String {
    match n {
        1 => "One part of a conversation is".into(),
        n => format!("{n} parts of conversations are"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_writer_does_not_know_of_this_conversation() {
        let gone = ["CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "CLAUDE_PROJECT_DIR"];
        assert!(gone.iter().all(|n| is_about_the_moment(OsStr::new(n))));
        let kept = ["PATH", "HOME", "ANTHROPIC_API_KEY", "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_USE_BEDROCK"];
        assert!(!kept.iter().any(|n| is_about_the_moment(OsStr::new(n))));
    }

    #[cfg(unix)]
    #[test]
    fn nothing_goes_on_after_a_command_was_stopped() {
        let mut c = Command::new("sh");
        std::os::unix::process::CommandExt::process_group(&mut c, 0);
        c.args(["-c", "sleep 77 & echo $!; wait"]).stdout(Stdio::piped());
        let mut child = c.spawn().unwrap();
        let mut id = String::new();
        io::BufRead::read_line(&mut io::BufReader::new(child.stdout.take().unwrap()), &mut id).unwrap();
        let is_there = || {
            let mut look = Command::new("ps");
            let said = look.args(["-o", "stat=", "-p", id.trim()]).output().unwrap().stdout;
            // One that ended may still be waited for by whoever takes care of those.
            !said.trim_ascii().is_empty() && !said.starts_with(b"Z")
        };
        assert!(is_there());
        stop(&mut child, true);
        for _ in 0..100 {
            if !is_there() {
                return;
            }
            thread::sleep(Duration::from_millis(20));
        }
        panic!("it goes on");
    }

    #[test]
    fn asks_no_more_than_the_user_allows() {
        let wish = Wish { with: None, a_day: 2 };
        let asked = |n: usize, failed: Option<i64>| Asked {
            at: vec![now(); n],
            failed: failed.map(|ago| (now() - ago, "No network.".into())),
        };
        assert!(is_due(&wish, &asked(1, None)) && !is_due(&wish, &asked(2, None)));
        assert!(!is_due(&wish, &asked(0, Some(REST / 2))) && is_due(&wish, &asked(0, Some(2 * REST))));
    }
}
