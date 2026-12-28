//! Bringing in what is already there: the conversations that Claude Code keeps on this computer.

use crate::{New, Result, Wax, Who, secrets::without_secrets};
use serde::Deserialize;
use std::{
    fs::File,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::SystemTime,
};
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
}

/// What the user said in one line of a transcript of Claude Code, if that is what the line is.
pub fn asked(line: &[u8]) -> Option<String> {
    said(line, &mut None).filter(|n| n.who == Who::User).map(|n| n.text)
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
    message: Option<Message>,
    attachment: Option<Attachment>,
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
    /// again adds only what is new.
    ///
    /// What looks like a password or a key is left out, and so is what the user put between
    /// `<private>` and `</private>`.
    pub fn import_claude_code(&self, folder: &Path) -> Result<Imported> {
        let mut done = Imported::default();
        for file in transcripts(folder, None)? {
            // One file that cannot be read must not keep out the others.
            let Ok(file) = File::open(file) else { continue };
            let mut lines = BufReader::with_capacity(1 << 16, file);
            let (mut line, mut batch, mut any) = (Vec::new(), Vec::new(), false);
            let mut folder = None;
            loop {
                line.clear();
                let more = lines.read_until(b'\n', &mut line).is_ok_and(|n| n > 0);
                if let Some(new) = said(&line, &mut folder) {
                    if new.text.len() <= LONGEST {
                        batch.push(new);
                    } else {
                        done.too_long += 1;
                    }
                }
                if batch.len() == 512 || !more && !batch.is_empty() {
                    done.new += self.remember_all(&batch)?.new;
                    done.messages += batch.len();
                    any = true;
                    batch.clear();
                }
                if !more {
                    break;
                }
            }
            done.conversations += any as usize;
        }
        Ok(done)
    }

    /// Saves what was added to a transcript of Claude Code since the last time, and says how many
    /// messages that was. Reads it from the end up to a message that is in the store already, so
    /// this is quick however long the conversation is.
    pub fn follow_claude_code(&self, transcript: &Path) -> Result<usize> {
        let mut file = File::open(transcript)?;
        let mut folder = began(&file)?;
        let mut new = Vec::new();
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
                let Some(said) = said(line, &mut folder) else { continue };
                if self.shared.store.knows(said.key.as_deref().unwrap_or(""))? {
                    break 'all;
                }
                if said.text.len() <= LONGEST {
                    new.push(said);
                }
            }
            part.truncate(first);
            rest = part;
        }
        new.reverse();
        // In order, so that whatever is saved, all before it is as well.
        for batch in new.chunks(512) {
            self.remember_all(batch)?;
        }
        Ok(new.len())
    }
}

/// The folder that a conversation began in.
fn began(file: &File) -> Result<Option<Folder>> {
    let mut lines = BufReader::new(file);
    let (mut line, mut folder) = (Vec::new(), None);
    while folder.is_none() && lines.read_until(b'\n', &mut line)? > 0 {
        said(&line, &mut folder);
        line.clear();
    }
    Ok(folder)
}

/// The transcripts in `folder` and the folders in it, but not those of the agent's helpers.
/// If there is a time, only those that something was added to since.
pub fn transcripts(folder: &Path, since: Option<SystemTime>) -> Result<Vec<PathBuf>> {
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

/// The name of the project that a folder is part of, which is the space for what is said there: the
/// folder of the whole repository if it is in one, and otherwise the folder itself. `None` for a
/// folder that is no project, such as the user's own.
///
/// The folder may be on another computer, or be gone. Then its name has to do.
pub fn project(folder: &str) -> Option<String> {
    let name = |folder: &str| {
        // Claude Code puts copies of a repository to work in here.
        let of = ["/.claude/worktrees/", r"\.claude\worktrees\"].iter().find_map(|w| folder.split_once(w));
        let of = of.map_or(folder, |x| x.0);
        // Written the way of the computer it is on.
        of.rsplit(['/', '\\']).find(|p| !p.is_empty()).map(str::to_owned)
    };
    let home = std::env::home_dir().filter(|h| h.is_absolute());
    let whole = Path::new(folder);
    if home.as_deref().is_some_and(|h| h.starts_with(whole)) {
        return None;
    }
    // The user's own folder may be a repository too, but not one that everything is about.
    for f in whole.ancestors().take_while(|&f| Some(f) != home.as_deref()) {
        let git = f.join(".git");
        if git.exists() {
            return worktree_of(f, &git).or_else(|| name(f.to_str()?));
        }
    }
    name(folder)
}

/// The name of the repository that `folder` is a further worktree of, if it is one. `git` is then a
/// file that says where Git keeps what belongs to this worktree, and a file there says where it
/// keeps the rest.
fn worktree_of(folder: &Path, git: &Path) -> Option<String> {
    let own = std::fs::read_to_string(git).ok()?;
    let own = folder.join(own.trim().strip_prefix("gitdir:")?.trim());
    let common = std::fs::read_to_string(own.join("commondir")).ok()?;
    let common = own.join(common.trim()).canonicalize().ok()?;
    let name = common.file_name()?.to_str()?;
    // Either inside the first worktree, or by itself, and then often called `wax.git`.
    match name.strip_suffix(".git").unwrap_or(name) {
        "" | ".bare" => Some(common.parent()?.file_name()?.to_str()?.to_owned()),
        name => Some(name.to_owned()),
    }
}

/// Where a conversation takes place.
struct Folder {
    path: String,
    project: Option<String>,
}

/// What a person or the agent said in one line of a transcript, if anything. `folder` is the one
/// that the conversation began in, once it is known.
fn said(line: &[u8], folder: &mut Option<Folder>) -> Option<New> {
    let l: Line = serde_json::from_slice(line).ok()?;
    if folder.is_none() && !l.cwd.is_empty() {
        *folder = Some(Folder { project: project(&l.cwd), path: l.cwd });
    }
    if l.uuid.is_empty() || l.is_meta || l.is_sidechain || l.is_compact_summary || l.is_api_error_message {
        return None;
    }
    // With `claude -p` it is usually a program that asks, perhaps thousands of times.
    if l.entrypoint == "sdk-cli" {
        return None;
    }
    let (who, content) = match (l.kind.as_str(), l.message, l.attachment) {
        ("user", Some(m), _) => (Who::User, m.content),
        ("assistant", Some(m), _) if m.model.as_deref() != Some("<synthetic>") => (Who::Agent, m.content),
        ("attachment", _, Some(a))
            if a.kind == "queued_command" && a.command_mode.as_deref().is_none_or(|m| m == "prompt") =>
        {
            (Who::User, a.prompt?)
        }
        _ => return None,
    };
    let texts = match content {
        Content::Text(t) => vec![t],
        Content::Blocks(b) => b.into_iter().filter(|b| b.kind == "text").filter_map(|b| b.text).collect(),
    };
    let texts: Vec<_> = texts.iter().filter_map(|t| words(t, who)).collect();
    let text = without_secrets(texts.join("\n\n"));
    if text.trim().is_empty() {
        return None;
    }
    let (path, project) = folder.as_ref().map_or(("", &None), |f| (&f.path, &f.project));
    Some(New {
        text,
        who,
        space: project.clone().unwrap_or_default(),
        thread: l.session_id,
        at: time(&l.timestamp),
        key: Some(format!("claude-code:{}", l.uuid)),
        meta: Some(serde_json::json!({ "folder": path }).to_string()),
    })
}

/// The part of a text that somebody wrote, without what Claude Code puts in by itself.
fn words(text: &str, who: Who) -> Option<String> {
    /// What may stand among the words of the user.
    const PUT_IN: [&str; 4] =
        ["system-reminder", "ide_opened_file", "ide_selection", "user-prompt-submit-hook"];
    /// How a message begins that is not from the user at all.
    const NOT_SAID: [&str; 9] = [
        "<local-command-",
        "<bash-input>",
        "<bash-stdout>",
        "<bash-stderr>",
        "<task-notification>",
        "<teammate-message",
        "Caveat: The messages below",
        "[Request interrupted",
        "This session is being continued from a previous conversation",
    ];
    let mut text = text.to_owned();
    if who == Who::User {
        for tag in PUT_IN {
            let (open, close) = (format!("<{tag}>"), format!("</{tag}>"));
            // One that is not closed is something the user wrote about.
            while let Some(from) = text.find(&open)
                && let Some(long) = text[from..].find(&close)
            {
                text.replace_range(from..from + long + close.len(), "");
            }
        }
        if NOT_SAID.iter().any(|n| text.trim_start().starts_with(n)) {
            return None;
        }
        let between = |tag: &str| {
            let rest = text.split_once(&format!("<{tag}>"))?.1;
            Some(rest.split_once(&format!("</{tag}>"))?.0.trim().to_owned())
        };
        if let Some(command) = between("command-name") {
            // A command by itself says nothing, but what follows it may.
            let words = between("command-args").filter(|a| !a.is_empty())?;
            return Some(format!("{command} {words}"));
        }
    }
    let text = text.trim();
    (!text.is_empty() && text != "(no content)").then(|| text.to_owned())
}

/// Milliseconds since 1970, from a time such as `2026-12-28T03:35:46.123Z`.
fn time(t: &str) -> Option<i64> {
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
        let named = |f: &str| project(f);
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
        let named = |f: &str| project(dir.join(f).to_str().unwrap()).unwrap();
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
        assert_eq!((n.text.as_str(), n.who, n.space.as_str()), ("Fix the build.", Who::User, "wax"));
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
        assert_eq!(said(later, &mut folder).unwrap().space, "wax");
        assert!(line("user", r#""hello""#, r#","isMeta":true"#).is_none());
        assert!(line("user", r#""hello""#, r#","isSidechain":true"#).is_none());
        assert!(line("user", r#""hello""#, r#","entrypoint":"cli""#).is_some());
        assert!(line("user", r#""hello""#, r#","entrypoint":"sdk-cli""#).is_none());
        assert!(line("system", r#""hello""#, "").is_none());
        assert!(said(b"{\"type\":\"summary\",\"summary\":\"x\"}", &mut None).is_none());
        assert!(said(b"{\"type\":\"us", &mut None).is_none());
    }
}
