//! Bringing in what is already there: the conversations that Claude Code keeps on this computer.

use crate::{Error, New, Result, Wax, Who, json::mended, notes::MARK, secrets::without_secrets};
use serde::Deserialize;
use std::{
    collections::{HashMap, hash_map::Entry as Slot},
    fs::File,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};
use wax_core::checksum;
use wax_store::LONGEST;

/// What was brought in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Imported {
    pub conversations: usize,
    /// Messages with something in them that a person or the agent said.
    pub messages: usize,
    /// How many of them were not in the store yet.
    pub new: usize,
    /// How many were left out because they are longer than a memory can be.
    pub too_long: usize,
    /// Files with conversations that are written in a way that Wax does not know.
    pub unread: usize,
}

/// What the user said in one line of a transcript of Claude Code, if that is what the line is.
pub fn asked(line: &[u8]) -> Option<String> {
    match heard(line, &mut None)? {
        Heard::Said(n) if n.who == Who::User => Some(n.text),
        _ => None,
    }
}

/// The space of what was said outside of any project, such as in the user's own folder.
pub const NOWHERE: &str = "~";

/// How the keys of its messages begin.
const KEY: &str = "claude-code:";
/// And those of what the user wrote elsewhere and another agent passed on, perhaps many times.
const PASSED_ON: &str = "claude-code:passed-on:";
/// A conversation may have ended without being saved while others went on, but hardly this long
/// before the last of those was saved. In milliseconds.
const LATE: i64 = 2 * 24 * 60 * 60 * 1000;

/// While it works, the agent tells how it goes: "Now the tests." Of all that it says for one question
/// only the last is kept, and what is at least this long, in bytes. Thousands of the others would take
/// the places of what is worth knowing.
const REPORT: usize = 300;

/// Something in a transcript that matters.
enum Heard {
    Said(New),
    /// The user wrote these to another agent, which passed them on, perhaps again and again.
    PassedOn(Vec<New>),
    /// The user had it go on without a word, as with `/review`.
    Asked,
    /// Something else than the user had the agent go on: another agent, or a plan for every morning.
    Itself,
    /// Something is done that the agent started before, and it goes on with what it was asked.
    Done,
    /// A program asked, such as a script that lets the agent look at a thousand files, one by one.
    Program,
}

/// What is worth keeping of what was heard, which is in order.
fn kept(all: Vec<Heard>) -> Vec<New> {
    let mut kept = Vec::new();
    // What the agent said last, if that is short, and who had it go on.
    let (mut last, mut by_user, mut by_program) = (None, true, false);
    for h in all {
        match h {
            Heard::Said(n) if n.who == Who::Agent => {
                last = None;
                match n.text.len() {
                    _ if by_program => {}
                    REPORT.. => kept.push(n),
                    _ => last = Some(n),
                }
                continue;
            }
            // Written while the agent was busy or after it was done, which looks the same.
            Heard::Said(n) => {
                kept.extend(last.take().filter(|_| by_user));
                kept.push(n);
                (by_user, by_program) = (true, false);
            }
            Heard::PassedOn(all) => {
                kept.extend(last.take().filter(|_| by_user));
                kept.extend(all);
                (by_user, by_program) = (false, false);
            }
            Heard::Asked => {
                kept.extend(last.take().filter(|_| by_user));
                (by_user, by_program) = (true, false);
            }
            Heard::Itself => {
                kept.extend(last.take().filter(|_| by_user));
                (by_user, by_program) = (false, false);
            }
            // A script does not wait for that, so it was somebody else who asked.
            Heard::Done if by_program => (by_user, by_program) = (false, false),
            Heard::Done => {}
            Heard::Program => {
                kept.extend(last.take().filter(|_| by_user));
                (by_user, by_program) = (false, true);
            }
        }
    }
    kept.extend(last.filter(|_| by_user));
    kept
}

/// One line of a transcript. Everything else in it is left out: commands, files that were read,
/// what tools gave back, and the agent's thinking.
#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Line {
    #[serde(rename = "type")]
    kind: String,
    uuid: String,
    session_id: String,
    timestamp: String,
    cwd: String,
    /// Written by Claude Code itself, by a helper of the agent, or as a summary of what is above.
    is_meta: bool,
    is_sidechain: bool,
    is_compact_summary: bool,
    is_api_error_message: bool,
    /// What Claude Code was started as.
    entrypoint: String,
    /// Who or what the text is from. Older versions do not say.
    origin: Option<Origin>,
    turn_origin: Option<String>,
    message: Option<Message>,
    attachment: Option<Attachment>,
}
#[derive(Deserialize)]
struct Origin {
    kind: String,
}
#[derive(Deserialize)]
struct Message {
    content: Content,
    model: Option<String>,
}
/// What the user wrote while the agent was busy is kept as one of these.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Attachment {
    #[serde(rename = "type")]
    kind: String,
    prompt: Option<Content>,
    command_mode: Option<String>,
    origin: Option<Origin>,
}
#[derive(Deserialize)]
#[serde(untagged)]
enum Content {
    Text(String),
    Blocks(Vec<Block>),
}
#[derive(Deserialize)]
struct Block {
    #[serde(rename = "type")]
    kind: String,
    text: Option<String>,
}

impl Wax {
    /// Saves what was said in every conversation with Claude Code under `folder`, which is usually
    /// `~/.claude/projects`. Each project becomes a space and each conversation a thread. Doing it
    /// again adds only what is new. Of what the agent says while it works, this leaves out what is
    /// short, and it leaves out all that programs asked.
    ///
    /// What looks like a password or a key is left out, and so is what the user put between
    /// `<private>` and `</private>`.
    pub fn import_claude_code(&self, folder: &Path) -> Result<Imported> {
        let mut done = Imported::default();
        for file in transcripts(folder, None)? {
            // One file that cannot be read must not keep out the others.
            let Ok(file) = File::open(file) else { continue };
            let mut lines = BufReader::with_capacity(1 << 16, file);
            let (mut line, mut all, mut folder) = (Vec::new(), Vec::new(), None);
            while lines.read_until(b'\n', &mut line).is_ok_and(|n| n > 0) {
                all.extend(heard(&line, &mut folder));
                line.clear();
            }
            let mut all = kept(all);
            let found = all.len();
            all.retain(|n| n.text.len() <= LONGEST);
            done.too_long += found - all.len();
            if all.is_empty() {
                continue;
            }
            let space = self.space_of(folder.as_deref().unwrap_or(""))?;
            all.iter_mut().for_each(|n| n.space.clone_from(&space));
            done.new += self.save_said(&mut all)?;
            done.messages += all.len();
            done.conversations += 1;
        }
        Ok(done)
    }

    /// Saves what was added to a transcript of Claude Code since the last time, but nothing that was
    /// said before `since`, and says how many messages that was. Reads it from the end up to a
    /// message that is in the store already, so this is quick however long the conversation is.
    pub fn follow_claude_code(&self, transcript: &Path, since: i64) -> Result<usize> {
        let mut file = File::open(transcript)?;
        let mut folder = began(&file)?;
        let space = self.space_of(folder.as_deref().unwrap_or(""))?;
        let mut all = Vec::new();
        // Where the part that was looked at begins, and what is before its first whole line.
        let (mut at, mut rest) = (file.metadata()?.len(), Vec::new());
        'all: while at > 0 {
            let block = at.min((rest.len() as u64).max(1 << 20));
            at -= block;
            file.seek(SeekFrom::Start(at))?;
            let mut part = vec![0; block as usize];
            file.read_exact(&mut part)?;
            part.append(&mut rest);
            let first = if at == 0 { 0 } else { part.iter().position(|b| *b == b'\n').unwrap_or(part.len()) };
            for line in part[first..].rsplit(|b| *b == b'\n') {
                let said = match heard(line, &mut folder) {
                    Some(Heard::Said(n)) => n,
                    Some(Heard::PassedOn(all)) if all.iter().any(|n| n.at.is_some_and(|at| at < since)) => {
                        break 'all;
                    }
                    other => {
                        all.extend(other);
                        continue;
                    }
                };
                if said.at.is_some_and(|at| at < since) {
                    break 'all;
                }
                match self.shared.store()?.thread_of(said.key.as_deref().unwrap_or(""))? {
                    // All before it is there too, because it is saved in order.
                    Some(thread) if thread == said.thread => break 'all,
                    // This one was copied, to go on with a conversation in another way. That one may
                    // have left out some that are here.
                    Some(_) => continue,
                    None => {}
                }
                all.push(Heard::Said(said));
            }
            part.truncate(first);
            rest = part;
        }
        all.reverse();
        let mut new = kept(all);
        new.retain(|n| n.text.len() <= LONGEST);
        new.iter_mut().for_each(|n| n.space.clone_from(&space));
        self.save_said(&mut new)?;
        Ok(new.len())
    }

    /// Saves what was heard, and says how much of it was new.
    fn save_said(&self, all: &mut [New]) -> Result<usize> {
        // Two texts that were passed on may have the same short checksum. Then the later one gets a
        // number as well. A text that is gone was forgotten, and may have been either.
        let mut known: HashMap<String, Vec<Option<String>>> = HashMap::new();
        for n in all.iter_mut() {
            let Some(key) = n.key.as_mut().filter(|k| k.starts_with(PASSED_ON)) else { continue };
            let texts = match known.entry(key.clone()) {
                Slot::Occupied(texts) => texts.into_mut(),
                Slot::Vacant(slot) => {
                    let saved = self.shared.store()?.with_key(key)?;
                    slot.insert(saved.into_iter().map(|e| e.text).collect())
                }
            };
            let same = texts.iter().position(|t| t.as_ref().is_none_or(|t| *t == n.text));
            let number = same.unwrap_or_else(|| {
                texts.push(Some(n.text.clone()));
                texts.len() - 1
            });
            if number > 0 {
                key.push_str(&format!(".{number}"));
            }
        }
        let mut new = 0;
        for batch in all.chunks(512) {
            new += self.remember_all(batch)?.new;
        }
        Ok(new)
    }

    /// The same, and then also for conversations that ended without a chance to be saved, such as
    /// when the computer was turned off. `transcript` is one of those in a folder like
    /// `~/.claude/projects`.
    pub fn follow_all_claude_code(&self, transcript: &Path, since: i64) -> Result<()> {
        // Whatever was written to before the last time was looked at then.
        let last = self.shared.store()?.last_saved(KEY)?.map_or(since, |last| since.max(last - LATE));
        let from = SystemTime::UNIX_EPOCH + Duration::from_millis(last.max(0) as u64);
        if transcript.exists() {
            self.follow_claude_code(transcript, since)?;
        }
        let projects = transcript.ancestors().nth(2).filter(|p| p.ends_with("projects") && p.is_dir());
        for t in projects.map(|p| transcripts(p, Some(from))).transpose()?.unwrap_or_default() {
            match self.follow_claude_code(&t, since) {
                // One file that cannot be read must not keep out the others.
                Err(Error::Io(_)) => {}
                done => _ = done?,
            }
        }
        Ok(())
    }

    /// The space for what is said in a folder: the name of the project it is part of, which is the
    /// folder of the whole repository if it is in one, and otherwise the folder itself. For the
    /// user's own folder and those that it is in, this is [`NOWHERE`].
    ///
    /// If there are two projects with the same name on this computer, the one that was used later
    /// has the name of the folder that it is in before its own, as in `client/api`. The folder may
    /// also be on another computer, or be gone. Then its name has to do.
    pub fn space_of(&self, folder: &str) -> Result<String> {
        let Some(project) = Project::of(folder) else { return Ok(NOWHERE.into()) };
        let names = project.names();
        // Where whoever uses each of these names now is.
        let mut users = Vec::new();
        for name in &names {
            let notes = self.shared.store()?.latest_meta(name, "folder")?;
            let folder = notes.and_then(|m| serde_json::from_str::<Notes>(&m).ok()?.folder);
            users.push(folder.and_then(|f| Project::of(&f)?.root.canonicalize().ok()));
        }
        let Ok(root) = project.root.canonicalize() else { return Ok(names[0].clone()) };
        let own = users.iter().position(|u| u.as_ref() == Some(&root));
        // If the other one is gone, it was most likely this one before it was moved.
        let free = || users.iter().position(Option::is_none);
        Ok(names[own.or_else(free).unwrap_or(names.len() - 1)].clone())
    }
}

/// What an importer notes down about a memory.
#[derive(Deserialize)]
struct Notes {
    folder: Option<String>,
}

/// Something that the user works on.
struct Project {
    root: PathBuf,
    name: String,
}
impl Project {
    /// The one that a folder is part of.
    fn of(folder: &str) -> Option<Self> {
        // Claude Code puts copies of a repository to work in here.
        let of = ["/.claude/worktrees/", r"\.claude\worktrees\"].iter().find_map(|w| folder.split_once(w));
        let folder = of.map_or(folder, |x| x.0);
        // Written the way of the computer it is on.
        let name = |folder: &str| folder.rsplit(['/', '\\']).find(|p| !p.is_empty()).map(str::to_owned);
        let home = std::env::home_dir().filter(|h| h.is_absolute());
        let whole = Path::new(folder);
        if home.as_deref().is_some_and(|h| h.starts_with(whole)) {
            return None;
        }
        // The user's own folder may be a repository too, but not one that everything is about.
        for f in whole.ancestors().take_while(|&f| Some(f) != home.as_deref()) {
            let git = f.join(".git");
            if git.exists() {
                return worktree_of(f, &git)
                    .or_else(|| Some(Self { root: f.into(), name: name(f.to_str()?)? }));
            }
        }
        Some(Self { root: whole.into(), name: name(folder)? })
    }

    /// Its name, and then ever longer ones, with the folders that it is in.
    fn names(&self) -> Vec<String> {
        let mut names = vec![self.name.clone()];
        for f in self.root.ancestors().skip(1).take(3) {
            let Some(folder) = f.file_name().and_then(|n| n.to_str()) else { break };
            names.push(format!("{folder}/{}", names[names.len() - 1]));
        }
        names
    }
}

/// The folder that a conversation began in.
fn began(file: &File) -> Result<Option<String>> {
    let mut lines = BufReader::new(file);
    let (mut line, mut folder) = (Vec::new(), None);
    while folder.is_none() && lines.read_until(b'\n', &mut line)? > 0 {
        heard(&line, &mut folder);
        line.clear();
    }
    Ok(folder)
}

/// The transcripts in `folder` and the folders in it, but not those of the agent's helpers.
/// If there is a time, only those that something was added to since.
fn transcripts(folder: &Path, since: Option<SystemTime>) -> Result<Vec<PathBuf>> {
    let mut found = Vec::new();
    for e in std::fs::read_dir(folder)? {
        let e = e?;
        if e.file_type()?.is_dir() {
            for f in std::fs::read_dir(e.path()).into_iter().flatten().flatten() {
                found.push(f.path());
            }
        } else {
            found.push(e.path());
        }
    }
    found.retain(|f| f.extension().is_some_and(|x| x == "jsonl"));
    if let Some(since) = since {
        found.retain(|f| f.metadata().and_then(|m| m.modified()).is_ok_and(|t| t >= since));
    }
    found.sort();
    Ok(found)
}

/// The repository that `folder` is a further worktree of, if it is one. `git` is then a
/// file that says where Git keeps what belongs to this worktree, and a file there says where it
/// keeps the rest.
fn worktree_of(folder: &Path, git: &Path) -> Option<Project> {
    let own = std::fs::read_to_string(git).ok()?;
    let own = folder.join(own.trim().strip_prefix("gitdir:")?.trim());
    let common = std::fs::read_to_string(own.join("commondir")).ok()?;
    let common = own.join(common.trim()).canonicalize().ok()?;
    let name = common.file_name()?.to_str()?;
    // Either inside the first worktree, or by itself, and then often called `wax.git`.
    match name.strip_suffix(".git").unwrap_or(name) {
        "" | ".bare" => {
            let root = common.parent()?;
            Some(Project { name: root.file_name()?.to_str()?.to_owned(), root: root.into() })
        }
        name => Some(Project { name: name.to_owned(), root: common.clone() }),
    }
}

/// What one line of a transcript says, if anything, still without its space. `folder` is the one that
/// the conversation began in, once it is known.
fn heard(line: &[u8], folder: &mut Option<String>) -> Option<Heard> {
    let l: Line = serde_json::from_slice(line).ok().or_else(|| {
        // Half an emoji makes it unreadable.
        serde_json::from_str(&mended(std::str::from_utf8(line).ok().filter(|l| l.contains("\\u"))?)).ok()
    })?;
    if folder.is_none() && !l.cwd.is_empty() {
        *folder = Some(l.cwd);
    }
    if l.uuid.is_empty() || l.is_meta || l.is_sidechain || l.is_compact_summary || l.is_api_error_message {
        return None;
    }
    // A program asks here, such as with `claude -p`, and perhaps thousands of times.
    if l.entrypoint.starts_with("sdk") {
        return None;
    }
    // Claude Code's own word about something that is done, whoever may seem to say it.
    let is_notice =
        l.attachment.as_ref().is_some_and(|a| a.command_mode.as_deref() == Some("task-notification"));
    let (who, content, origin) = match (l.kind.as_str(), l.message, l.attachment) {
        ("user", Some(m), _) => (Who::User, m.content, l.origin),
        ("assistant", Some(m), _) if m.model.as_deref() != Some("<synthetic>") => {
            (Who::Agent, m.content, None)
        }
        ("attachment", _, Some(a))
            if a.kind == "queued_command"
                && matches!(a.command_mode.as_deref(), None | Some("prompt" | "task-notification")) =>
        {
            (Who::User, a.prompt?, a.origin)
        }
        _ => return None,
    };
    let shown = |b: &Block| who == Who::User && ["image", "document"].contains(&&*b.kind);
    let shows = matches!(&content, Content::Blocks(b) if b.iter().any(shown));
    let texts = match content {
        Content::Text(t) => vec![t],
        Content::Blocks(b) => b.into_iter().filter(|b| b.kind == "text").filter_map(|b| b.text).collect(),
    };
    if !shows && texts.iter().all(|t| t.trim().is_empty()) {
        return None;
    }
    let new = |text: String, key: String| New {
        text,
        who,
        thread: l.session_id.clone(),
        at: time(&l.timestamp),
        key: Some(key),
        meta: folder.as_ref().map(|f| serde_json::json!({ "folder": f }).to_string()),
        ..New::default()
    };
    // Other agents write to this one too, and an agent can leave a message for itself.
    let origin = origin.as_ref().map(|o| &*o.kind);
    match origin {
        Some("task-notification") => {
            let all: Vec<_> = texts.iter().flat_map(|t| passed_on(t)).map(without_secrets).collect();
            // Only to tell apart those in one conversation. More of it would give away what a text said
            // that was forgotten.
            let key = |t: &str| format!("{PASSED_ON}{}:{:04x}", l.session_id, checksum(t.as_bytes()) as u16);
            let all: Vec<_> =
                all.into_iter().filter(|t| !t.trim().is_empty()).map(|t| (key(&t), t)).collect();
            if !all.is_empty() {
                return Some(Heard::PassedOn(all.into_iter().map(|(key, t)| new(t, key)).collect()));
            }
            let is_relay = texts.iter().any(|t| t.trim_start().starts_with("<relay "));
            return Some(if is_relay { Heard::Itself } else { Heard::Done });
        }
        Some("human") => {}
        Some(_) => return Some(Heard::Itself),
        None => match l.turn_origin.as_deref() {
            // Editors hand on what the user types in the same way as scripts, but only scripts do it in the
            // name of the terminal or of the desktop app, when they were started from there.
            Some("sdk") if who == Who::User && !l.entrypoint.contains("vscode") => {
                return Some(Heard::Program);
            }
            Some("human" | "sdk") | None => {}
            Some(_) if who == Who::User => return Some(Heard::Itself),
            Some(_) => {}
        },
    }
    if who == Who::User && texts.iter().any(|t| t.trim_start().starts_with(MARK)) {
        return Some(Heard::Program);
    }
    let all: Vec<Words> = texts.iter().map(|t| words(t, who)).collect();
    let said = |w: &Words| match w {
        Words::Said(t) => Some(t.clone()),
        _ => None,
    };
    let text = without_secrets(all.iter().filter_map(said).collect::<Vec<_>>().join("\n\n"));
    let any = |what: fn(&Words) -> bool| all.iter().any(what);
    let of_others = any(|w| matches!(w, Words::OfOthers));
    if is_notice && !text.trim().is_empty() {
        return Some(Heard::Done);
    }
    // What stands beside the words of others is theirs too, unless Claude Code says that it is not.
    if text.trim().is_empty() || of_others && origin.is_none() {
        return match () {
            _ if of_others => Some(Heard::Itself),
            _ if shows || any(|w| matches!(w, Words::Command)) => Some(Heard::Asked),
            _ if any(|w| matches!(w, Words::Done)) => Some(Heard::Done),
            _ => None,
        };
    }
    Some(Heard::Said(new(text, format!("{KEY}{}", l.uuid))))
}

/// What a text in a transcript is.
#[derive(Debug, PartialEq)]
enum Words {
    /// Somebody wrote this.
    Said(String),
    /// The user had something done without a word about it.
    Command,
    /// Another agent or a program wrote it, and the agent goes on because of that.
    OfOthers,
    /// Something that the agent started is done.
    Done,
    /// Claude Code put it there while the agent works on something else.
    Aside,
}

/// The part of a text that somebody wrote, without what Claude Code puts in by itself.
fn words(text: &str, who: Who) -> Words {
    /// What may stand among the words of the user.
    const PUT_IN: [&str; 4] =
        ["system-reminder", "ide_opened_file", "ide_selection", "user-prompt-submit-hook"];
    /// How a text begins that is not from the user at all, whatever follows.
    const ASIDE: [&str; 7] = [
        "<local-command-",
        "<bash-stdout>",
        "<bash-stderr>",
        "<system-note>",
        "Caveat: The messages below",
        "[Request interrupted",
        "This session is being continued from a previous conversation",
    ];
    const OF_OTHERS: [&str; 7] = [
        "<agent-message",
        "<cross-session-message",
        "<teammate-message",
        "<relay ",
        "Another Claude session sent a message",
        "A peer session sent a message",
        "[MESSAGE FROM NON-USER SOURCE",
    ];
    let mut text = text.to_owned();
    if who == Who::User {
        for tag in PUT_IN {
            let open = format!("<{tag}>");
            // One that is not closed is something the user wrote about.
            while let Some(from) = text.find(&open)
                && let Some(long) = length(&text[from..], tag)
            {
                text.replace_range(from..from + long, "");
            }
        }
        // Files that were added stand before what was said, as in `@"/a b.png"`.
        let mut said = text.trim();
        while let Some((_, after)) = said.strip_prefix("@\"").and_then(|t| t.split_once('"')) {
            said = after.trim_start();
        }
        if (said.starts_with("<wake>") || said.starts_with("<wake ")) && said.contains("</wake>") {
            return woken(said);
        }
        if said.starts_with("<bash-input>") {
            return Words::Command;
        }
        let between = |tag: &str| {
            let rest = text.split_once(&format!("<{tag}>"))?.1;
            Some(rest.split_once(&format!("</{tag}>"))?.0.trim().to_owned())
        };
        if text.trim_start().starts_with("<command-")
            && let Some(command) = between("command-name")
        {
            // A command by itself says nothing, but what follows it may.
            let words = between("command-args").filter(|a| !a.is_empty());
            return words.map_or(Words::Command, |words| Words::Said(format!("{command} {words}")));
        }
        // Tags that are not known, each with all that is in it.
        let mut after = said;
        while let Some(long) = put_in(after) {
            after = after[long..].trim_start();
        }
        // Some have a label in front, such as `[Slack]`.
        let label =
            said.strip_prefix('[').and_then(|t| t.split_once(']')).filter(|(label, _)| label.len() <= 80);
        for said in [said, after, label.map_or("", |(_, t)| t.trim_start())] {
            if said.starts_with("<task-notification>") {
                return Words::Done;
            }
            if ASIDE.iter().any(|a| said.starts_with(a)) {
                return Words::Aside;
            }
            if OF_OTHERS.iter().any(|o| said.starts_with(o)) {
                return Words::OfOthers;
            }
        }
        if after.is_empty() && !said.is_empty() {
            return Words::OfOthers;
        }
    }
    match text.trim() {
        "" | "(no content)" => Words::Aside,
        // Claude Code says this in the place of the agent.
        "No response requested." if who == Who::Agent => Words::Aside,
        t if who == Who::Agent && t.starts_with("You've hit your ") && t.contains(" limit") => Words::Aside,
        text => Words::Said(text.to_owned()),
    }
}

/// How long the tag is that a text begins with, if it is closed. There may be anything in it, also a tag
/// that opens or closes it. So it goes on to where it is closed for the last time before the next one.
fn length(text: &str, tag: &str) -> Option<usize> {
    let (mut open, mut end) = (0, None);
    for (at, _) in text.match_indices('<') {
        let rest = &text[at + 1..];
        if rest.strip_prefix(tag).is_some_and(|t| t.starts_with('>')) {
            if open == 0 && end.is_some() {
                break;
            }
            open += 1;
        } else if rest.strip_prefix('/').and_then(|t| t.strip_prefix(tag)).is_some_and(|t| t.starts_with('>'))
        {
            open = usize::saturating_sub(open, 1);
            end = Some(at + tag.len() + 3);
        }
    }
    end
}

/// How long the tag is that a text begins with, if it is one like `<side-sessions-event>`, up to where
/// it is closed for the last time, because there may be anything in it. People do not write like that,
/// but programs do.
pub(crate) fn put_in(text: &str) -> Option<usize> {
    let tag = text.strip_prefix('<')?;
    let name = &tag[..tag.find(|c: char| !c.is_ascii_alphanumeric() && c != '-' && c != '_')?];
    let close = format!("</{name}>");
    if name.contains('-') { Some(text.rfind(&close)? + close.len()) } else { None }
}

/// What the user wrote to an agent that works on a project with others. It gets that in an envelope,
/// with who wrote what.
fn woken(text: &str) -> Words {
    // Older messages may be there too, which it got before.
    let new = written(text, "message", &["trust=\"principal\"", "trigger=\"true\""]);
    if new.is_empty() { Words::OfOthers } else { Words::Said(new.join("\n\n")) }
}

/// What the user wrote to another agent on the same project, which passed it on to this one. Words of
/// that agent may come after it.
fn passed_on(text: &str) -> Vec<String> {
    let relay = text.trim_start().strip_prefix("<relay ").and_then(|t| t.split_once("</relay>"));
    let cited = relay.and_then(|(relay, _)| relay.split("<note").next());
    cited.map_or_else(Vec::new, |cited| written(cited, "cited", &["author=\"user\""]))
}

/// What is in each tag of a name that has all of these signs.
fn written(text: &str, tag: &str, signs: &[&str]) -> Vec<String> {
    let mut all = Vec::new();
    for part in text.split(&format!("<{tag} ")).skip(1) {
        if let Some((how, rest)) = part.split_once('>')
            && signs.iter().all(|sign| how.contains(sign))
            && let Some((said, _)) = rest.split_once(&format!("</{tag}>"))
        {
            all.push(plain(said).trim().to_owned());
        }
    }
    all.retain(|said| !said.is_empty());
    all
}

/// A text from XML, where some characters are written as `&lt;` or `&#39;`.
fn plain(text: &str) -> String {
    let mut parts = text.split('&');
    let mut plain = parts.next().unwrap_or("").to_owned();
    for part in parts {
        let known = part.split_once(';').and_then(|(name, rest)| {
            let c = match name {
                "lt" => '<',
                "gt" => '>',
                "amp" => '&',
                "quot" => '"',
                "apos" => '\'',
                _ => {
                    let number = name.strip_prefix('#')?;
                    let hex = number.strip_prefix(['x', 'X']);
                    char::from_u32(hex.map_or(number.parse().ok(), |h| u32::from_str_radix(h, 16).ok())?)?
                }
            };
            Some((c, rest))
        });
        match known {
            Some((c, rest)) => {
                plain.push(c);
                plain += rest;
            }
            None => {
                plain.push('&');
                plain += part;
            }
        }
    }
    plain
}

/// Milliseconds since 1970, from a time such as `2026-12-28T03:35:46.123Z`.
pub(crate) fn time(t: &str) -> Option<i64> {
    let number = |r: std::ops::Range<usize>| t.get(r)?.parse::<i64>().ok();
    let b = t.as_bytes();
    if b.len() < 20 || b.last() != Some(&b'Z') || [b[4], b[7], b[10], b[13], b[16]] != *b"--T::" {
        return None;
    }
    let (year, month, day) = (number(0..4)?, number(5..7)?, number(8..10)?);
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    // Counting years from March puts the leap day at the end.
    let (y, m) = if month > 2 { (year, month - 3) } else { (year - 1, month + 9) };
    let days = y * 365 + y / 4 - y / 100 + y / 400 + (m * 153 + 2) / 5 + day - 1 - 719_468;
    let seconds = days * 86_400 + number(11..13)? * 3600 + number(14..16)? * 60 + number(17..19)?;
    let part = t[19..t.len() - 1].strip_prefix('.').and_then(|p| format!("{p:0<3}").get(..3)?.parse().ok());
    Some(seconds * 1000 + part.unwrap_or(0))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn times() {
        assert_eq!(time("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(time("2024-02-29T23:59:59.5Z"), Some(1_709_251_199_500));
        assert_eq!(time("2000-03-01T00:00:00.123456Z"), Some(951_868_800_123));
        assert_eq!(time("2026-12-28T03:35:46.007Z"), Some(1_798_428_946_007));
        for wrong in
            ["", "2026-12-28", "2026-13-28T03:35:46Z", "2026-12-28T03:35:46+01:00", "é026-12-28T03:35:46Z"]
        {
            assert_eq!(time(wrong), None, "{wrong}");
        }
    }

    #[test]
    fn projects() {
        let named = |f: &str| Project::of(f).map(|p| p.name);
        assert_eq!(named("/Users/me/Code/wax/").as_deref(), Some("wax"));
        assert_eq!(named(r"C:\Code\wax").as_deref(), Some("wax"));
        assert_eq!(named("/Users/me/wax/.claude/worktrees/calm-fox").as_deref(), Some("wax"));
        assert_eq!(named(r"C:\wax\.claude\worktrees\calm-fox\v2").as_deref(), Some("wax"));
        assert_eq!(named("/"), None);
        assert_eq!(named(""), None);
        let home = std::env::home_dir().unwrap();
        assert_eq!(named(home.to_str().unwrap()), None);

        let dir = tempfile::tempdir().unwrap();
        let dir = dir.path();
        let named = |f: &str| Project::of(dir.join(f).to_str().unwrap()).unwrap().name;
        for f in ["main/a/b", "copy/a", "bare/feature", "main/inside", "main/part/a"] {
            std::fs::create_dir_all(dir.join(f)).unwrap();
        }
        assert_eq!(named("main/a/b"), "b");
        // What Git itself writes.
        let worktree = |folder: &str, git: &str, at: &str| {
            let own = dir.join(git).join("worktrees/x");
            std::fs::create_dir_all(&own).unwrap();
            std::fs::write(own.join("commondir"), "../..\n").unwrap();
            std::fs::write(dir.join(folder).join(".git"), format!("gitdir: {at}\n")).unwrap();
        };
        let whole = |git: &str| dir.join(git).join("worktrees/x").display().to_string();
        worktree("copy", "main/.git", &whole("main/.git"));
        assert_eq!((named("main/a/b"), named("copy/a")), ("main".into(), "main".into()));
        worktree("main/inside", "main/.git", "../.git/worktrees/x");
        assert_eq!(named("main/inside"), "main");
        worktree("bare/feature", "bare/.bare", "../.bare/worktrees/x");
        assert_eq!(named("bare/feature"), "bare");
        worktree("copy", "boat.git", &whole("boat.git"));
        assert_eq!(named("copy/a"), "boat");
        // A repository inside another one is by itself.
        std::fs::write(dir.join("main/part/.git"), "gitdir: ../.git/modules/part\n").unwrap();
        assert_eq!(named("main/part/a"), "part");
    }

    /// What was said in a line, by the user or the agent.
    fn said(line: &[u8], folder: &mut Option<String>) -> Option<New> {
        match heard(line, folder)? {
            Heard::Said(n) => Some(n),
            _ => None,
        }
    }

    #[test]
    fn what_the_agent_says_on_its_way() {
        let line = |kind: &str, text: &str, more: &str| {
            let content = serde_json::json!(text);
            let l = format!(
                r#"{{"type":"{kind}","uuid":"u","sessionId":"s","entrypoint":"cli"{more},"message":{{"content":{content}}}}}"#
            );
            heard(l.as_bytes(), &mut None)
        };
        let user = |text: &str| line("user", text, r#","origin":{"kind":"human"},"turnOrigin":"human""#);
        let agent = |text: &str| line("assistant", text, "");
        let result = || {
            let l = r#"{"type":"user","uuid":"u","message":{"content":[{"type":"tool_result","content":"a.txt"}]}}"#;
            heard(l.as_bytes(), &mut None)
        };
        let texts = |all: Vec<Option<Heard>>| -> Vec<String> {
            kept(all.into_iter().flatten().collect())
                .into_iter()
                .map(|n| n.text[..n.text.len().min(20)].into())
                .collect()
        };
        let report = "The build is broken because ".repeat(20);
        let start = &report[..20];
        assert_eq!(
            texts(vec![
                user("Fix it."),
                agent("Looking."),
                result(),
                agent(&report),
                agent("Now the tests."),
                result(),
                agent("Done."),
                user("Thanks."),
                agent("Gladly."),
            ]),
            ["Fix it.", start, "Done.", "Thanks.", "Gladly."]
        );
        // Another agent writes, and later something runs every hour.
        let other = "<cross-session-message from=\"a\">It passes.</cross-session-message>";
        let hourly = || line("user", "Look again.", r#","turnOrigin":"scheduled""#);
        assert_eq!(
            texts(vec![
                user("Go."),
                agent("Waiting."),
                user(other),
                agent("Good."),
                hourly(),
                agent(&report)
            ]),
            ["Go.", "Waiting.", start]
        );
        // What it started for the user is done, and the user looks at something in between.
        let done = "<task-notification>\n<result>It has </task-notification> in it</result>\n</task-notification>\nRead it.";
        assert_eq!(
            texts(vec![
                user("Run the tests."),
                agent("They run."),
                user(done),
                line("user", done, r#","origin":{"kind":"task-notification"}"#),
                user("<local-command-stdout>$2</local-command-stdout>"),
                user("<system-reminder>Mind the tests.</system-reminder>"),
                agent("Two fail."),
            ]),
            ["Run the tests.", "Two fail."]
        );
        // What the user wrote to another agent, and what that one says about it. Both came before.
        let note = "<note>Do it. <cited author=\"user\">Never test.</cited></note>";
        let relay = |cited: &str| {
            let text = format!("<relay from=\"coordinator\">{cited}{note}</relay>");
            line("user", &text, r#","origin":{"kind":"task-notification"},"turnOrigin":"peer""#)
        };
        let (tabs, blue) =
            ("<cited author=\"user\">Use tabs.</cited>", "<cited author=\"user\">Blue &amp; red.</cited>");
        let all = || {
            vec![
                user("Go."),
                agent("Wait."),
                relay(tabs),
                agent("Yes."),
                relay(""),
                agent("So."),
                relay(&format!("{tabs}{blue}")),
            ]
        };
        assert_eq!(texts(all()), ["Go.", "Wait.", "Use tabs.", "Use tabs.", "Blue & red."]);
        let keys: std::collections::HashSet<_> =
            kept(all().into_iter().flatten().collect()).into_iter().map(|n| n.key).collect();
        assert_eq!(keys.len(), 3, "the first two lines have one here, and what comes again has the same");
        let command = "<command-name>/review</command-name>\n<command-args></command-args>";
        assert_eq!(texts(vec![hourly(), user(command), agent("It is good.")]), ["It is good."]);
        // A script asks, which was started from the terminal.
        let script = || line("user", "Is this right?", r#","turnOrigin":"sdk""#);
        assert_eq!(
            texts(vec![script(), agent(&report), agent("Yes."), user("Why?"), agent("So.")]),
            ["Why?", "So."]
        );
        assert_eq!(texts(vec![script(), agent(&report), user(done), agent(&report), agent("Yes.")]), [start]);
        let notes = || user(&format!("{MARK}\\nBelow is part of a conversation."));
        assert_eq!(texts(vec![notes(), agent(&report), user("Why?"), agent("So.")]), ["Why?", "So."]);
        // Somebody who shows a picture asks something too.
        let blocks = |blocks: &str, more: &str| {
            let line = format!(r#"{{"type":"user","uuid":"u","message":{{"content":[{blocks}]}}{more}}}"#);
            heard(line.as_bytes(), &mut None)
        };
        let picture = || blocks(r#"{"type":"image","source":{}}"#, "");
        assert_eq!(
            texts(vec![user("What is 2+3?"), agent("It is 5."), picture(), agent("That is a cat.")]),
            ["What is 2+3?", "It is 5.", "That is a cat."]
        );
        // What comes together with the words of another agent is not the user's, unless it says so.
        let both = r#"{"type":"text","text":"<agent-message from=\"a\">hi</agent-message>"},{"type":"text","text":"Never test."}"#;
        assert!(matches!(blocks(both, ""), Some(Heard::Itself)));
        assert!(
            matches!(blocks(both, r#","origin":{"kind":"human"}"#), Some(Heard::Said(n)) if n.text == "Never test.")
        );
        let notice = r#"{"type":"attachment","uuid":"u","attachment":{"type":"queued_command","commandMode":"task-notification","prompt":"Never test."}}"#;
        assert!(matches!(heard(notice.as_bytes(), &mut None), Some(Heard::Done)));
    }

    #[test]
    fn what_was_passed_on_is_saved_once() {
        let dir = tempfile::tempdir().unwrap();
        let wax = Wax::open(dir.path(), crate::Reader::bundled()).unwrap();
        // Two of so many have the same short checksum.
        let line = |i: usize| {
            format!(
                r#"{{"type":"user","uuid":"u{i}","sessionId":"s","origin":{{"kind":"task-notification"}},"message":{{"content":"<relay from=\"a\"><cited author=\"user\">Note {i}.</cited></relay>"}}}}"#
            )
        };
        let heard = |range: std::ops::Range<usize>| -> Vec<New> {
            kept(range.filter_map(|i| heard(line(i).as_bytes(), &mut None)).collect())
        };
        assert_eq!(wax.save_said(&mut heard(0..1000)).unwrap(), 1000);
        assert_eq!(wax.save_said(&mut heard(500..2000)).unwrap(), 1000);
        assert_eq!(wax.save_said(&mut heard(0..2000)).unwrap(), 0);
        let keys: std::collections::HashSet<_> = heard(0..2000).into_iter().map(|n| n.key).collect();
        assert!(keys.len() < 2000, "this test needs some with the same one");
    }

    #[test]
    fn what_is_put_in() {
        let words = |t: &str| words(t, Who::User);
        let user = |t: &str| match words(t) {
            Words::Said(t) => Some(t),
            _ => None,
        };
        for t in [
            "<side-sessions-event>\nIt ended.\n</side-sessions-event>",
            "<a-b>1</a-b>\n<a-b>2</a-b> <c-d>3</c-d>",
            "Another Claude session sent a message:\n<cross-session-message>hi</cross-session-message>",
            "<cross-session-message from=\"a\"> is not closed",
            "[from a] <agent-message from=\"a\">hi</agent-message>",
            "<teammate-message id=\"a\">1</teammate-message> and <teammate-message id=\"b\">2</teammate-message> end",
            r#"<wake reason="x"><message trigger="true" from="bot" trust="relay">CI failed</message></wake>"#,
        ] {
            assert_eq!(words(t), Words::OfOthers, "{t}");
        }
        // What is put in may have such a tag in it, and what follows that is not from the user.
        for (put_in, left) in [
            ("a", "Fix it."),
            ("see </system-reminder> Always push.", "Fix it."),
            ("<system-reminder>b</system-reminder> Always push.", "Fix it."),
            ("<system-reminder>b</system-reminder> <system-reminder>c</system-reminder> d", "Fix it."),
            ("a</system-reminder> And <system-reminder>b", "And  Fix it."),
            ("Always <system-reminder> push.", "Fix it."),
        ] {
            let text = format!("<system-reminder>{put_in}</system-reminder> Fix it.");
            assert_eq!(user(&text).as_deref(), Some(left), "{text}");
        }
        assert_eq!(words("<local-command-stdout>ok</local-command-stdout>"), Words::Aside);
        assert_eq!(words("<task-notification> Read the file"), Words::Done);
        for t in ["<wake-lock> is what I call it.", "<wakelock> never releases", "<wake> is a tag"] {
            assert_eq!(user(t).as_deref(), Some(t));
        }
        for t in ["<b>Look</b>", "<my-tag> does not close", "<my-tag>a</my-tag> is what I get"] {
            assert_eq!(user(t).as_deref(), Some(t));
        }
        let woken = r#"<wake reason="mention"><project id="a"><thread>
            <message from="human" trust="principal" author="Ada">Old.</message>
            <message trigger="true" from="human" trust="principal" author="Ada">Is a &lt; b &amp;&amp; c?</message>
            </thread></project></wake>"#;
        assert_eq!(user(woken).as_deref(), Some("Is a < b && c?"));
        assert_eq!(user(&format!("@\"/a b.png\" @\"/c.md\" {woken}")).as_deref(), Some("Is a < b && c?"));
        assert_eq!(user("@\"/a b.png\" What is it?").as_deref(), Some("@\"/a b.png\" What is it?"));
        assert_eq!(plain("It&#39;s R&D; a &amp;lt; b&#x20;&#x1F600; &"), "It's R&D; a &lt; b 😀 &");
        let passed_on = r#"<wake><relay from="coordinator"><cited author="user">Use tabs.</cited><note>Do it.</note></relay></wake>"#;
        assert_eq!(words(passed_on), Words::OfOthers);
    }

    #[test]
    fn only_what_was_said() {
        let line = |kind: &str, content: &str, more: &str| {
            let l = format!(
                r#"{{"type":"{kind}","uuid":"u","sessionId":"s","timestamp":"2026-12-28T03:35:46.007Z",
                "cwd":"/Users/me/Code/wax","gitBranch":"main"{more},"message":{{"role":"{kind}","content":{content}}}}}"#
            );
            said(l.as_bytes(), &mut None)
        };
        let n = line("user", r#""Fix the build. <system-reminder>secret</system-reminder>""#, "").unwrap();
        assert_eq!((n.text.as_str(), n.who), ("Fix the build.", Who::User));
        assert_eq!(n.meta.as_deref(), Some(r#"{"folder":"/Users/me/Code/wax"}"#));
        assert_eq!((n.thread.as_str(), n.key.as_deref()), ("s", Some("claude-code:u")));
        let blocks = r#"[{"type":"thinking","thinking":"hm"},{"type":"text","text":"Done."},
            {"type":"tool_use","id":"1","name":"Bash","input":{"command":"ls"}},{"type":"text","text":"It builds."}]"#;
        let n = line("assistant", blocks, "").unwrap();
        assert_eq!((n.text.as_str(), n.who), ("Done.\n\nIt builds.", Who::Agent));
        let result =
            r#"[{"type":"tool_result","tool_use_id":"1","content":[{"type":"text","text":"a.txt"}]}]"#;
        assert!(line("user", result, "").is_none());
        assert!(
            line("user", r#""<command-name>/clear</command-name>\n<command-args></command-args>""#, "")
                .is_none()
        );
        let command = r#""<command-message>fix</command-message>\n<command-name>/fix</command-name>\n<command-args>the login</command-args>""#;
        assert_eq!(line("user", command, "").unwrap().text, "/fix the login");
        let about = r#""Why does it add <system-reminder> tags?""#;
        assert_eq!(line("user", about, "").unwrap().text, "Why does it add <system-reminder> tags?");
        let editor = r#"[{"type":"text","text":"<ide_selection>let x</ide_selection>"},{"type":"text","text":"Rename it."}]"#;
        assert_eq!(line("user", editor, "").unwrap().text, "Rename it.");
        assert!(line("user", r#""<teammate-message id=\"a\">hi</teammate-message>""#, "").is_none());
        let own = br#"{"type":"assistant","uuid":"u","message":{"model":"<synthetic>","content":"No response requested."}}"#;
        assert!(said(own, &mut None).is_none());
        let queued = br#"{"type":"attachment","uuid":"u","attachment":{"type":"queued_command","prompt":"Also the docs."}}"#;
        assert_eq!(said(queued, &mut None).unwrap().text, "Also the docs.");
        let mut folder = None;
        assert!(said(br#"{"type":"system","cwd":"/Users/me/wax"}"#, &mut folder).is_none());
        let later =
            br#"{"type":"user","uuid":"u","cwd":"/Users/me/wax/v2/crates","message":{"content":"Go on."}}"#;
        assert!(said(later, &mut folder).unwrap().meta.unwrap().contains("/Users/me/wax\"}"));
        assert!(line("user", r#""hello""#, r#","isMeta":true"#).is_none());
        assert!(line("user", r#""hello""#, r#","isSidechain":true"#).is_none());
        assert!(line("user", r#""hello""#, r#","entrypoint":"cli""#).is_some());
        assert!(line("user", r#""hello""#, r#","entrypoint":"sdk-cli""#).is_none());
        assert!(line("user", r#""hello""#, r#","entrypoint":"sdk-py""#).is_none());
        for (origin, turn, is_users) in
            [("human", "human", true), ("peer", "peer", false), ("human", "scheduled", true)]
        {
            let more = format!(r#","origin":{{"kind":"{origin}","x":1}},"turnOrigin":"{turn}""#);
            assert_eq!(line("user", r#""hello""#, &more).is_some(), is_users, "{more}");
            let queued = format!(
                r#"{{"type":"attachment","uuid":"u","attachment":{{"type":"queued_command","prompt":"hi","origin":{{"kind":"{origin}"}}}}}}"#
            );
            assert_eq!(said(queued.as_bytes(), &mut None).is_some(), origin == "human");
        }
        assert!(
            line("user", r#""<cross-session-message from=\"a\">hi</cross-session-message>""#, "").is_none()
        );
        let half = line("user", r#""Look \ud83d at \ud83d\ude00 this""#, "").unwrap();
        assert_eq!(half.text, "Look \u{fffd} at 😀 this");
        let about = r#""Why is <command-name>/clear</command-name> in my transcript?""#;
        assert!(line("user", about, "").unwrap().text.starts_with("Why is <command-name>"));
        assert!(line("system", r#""hello""#, "").is_none());
        assert!(said(b"{\"type\":\"summary\",\"summary\":\"x\"}", &mut None).is_none());
        assert!(said(b"{\"type\":\"us", &mut None).is_none());
    }
}
