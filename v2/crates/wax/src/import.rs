//! Bringing in what is already there: the conversations that Claude Code keeps on this computer.

use crate::{New, Result, Wax, Who};
use serde::Deserialize;
use std::{
    fs::File,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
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
    pub fn import_claude_code(&self, folder: &Path) -> Result<Imported> {
        let mut done = Imported::default();
        for file in transcripts(folder)? {
            // One file that cannot be read must not keep out the others.
            let Ok(file) = File::open(file) else { continue };
            let mut lines = BufReader::with_capacity(1 << 16, file);
            let (mut line, mut batch, mut any) = (Vec::new(), Vec::new(), false);
            let mut project = None;
            loop {
                line.clear();
                let more = lines.read_until(b'\n', &mut line).is_ok_and(|n| n > 0);
                if let Some(new) = said(&line, &mut project) {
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
}

/// The transcripts in `folder` and the folders in it, but not those of the agent's helpers.
fn transcripts(folder: &Path) -> Result<Vec<PathBuf>> {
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
    found.sort();
    Ok(found)
}

/// What a person or the agent said in one line of a transcript, if anything. `project` is the folder
/// that the conversation began in, once it is known.
fn said(line: &[u8], project: &mut Option<String>) -> Option<New> {
    let l: Line = serde_json::from_slice(line).ok()?;
    if project.is_none() && !l.cwd.is_empty() {
        *project = Some(l.cwd);
    }
    if l.uuid.is_empty() || l.is_meta || l.is_sidechain || l.is_compact_summary || l.is_api_error_message {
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
    if texts.is_empty() {
        return None;
    }
    // Folders are written the way of the computer that the transcript is from.
    let folder = project.as_deref().unwrap_or("");
    Some(New {
        text: texts.join("\n\n"),
        who,
        space: folder.rsplit(['/', '\\']).find(|p| !p.is_empty()).unwrap_or("claude-code").to_owned(),
        thread: l.session_id,
        at: time(&l.timestamp),
        key: Some(format!("claude-code:{}", l.uuid)),
        meta: Some(serde_json::json!({ "folder": folder }).to_string()),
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
        let mut project = None;
        assert!(said(br#"{"type":"system","cwd":"/Users/me/wax"}"#, &mut project).is_none());
        let later =
            br#"{"type":"user","uuid":"u","cwd":"/Users/me/wax/v2/crates","message":{"content":"Go on."}}"#;
        assert_eq!(said(later, &mut project).unwrap().space, "wax");
        assert!(line("user", r#""hello""#, r#","isMeta":true"#).is_none());
        assert!(line("user", r#""hello""#, r#","isSidechain":true"#).is_none());
        assert!(line("system", r#""hello""#, "").is_none());
        assert!(said(b"{\"type\":\"summary\",\"summary\":\"x\"}", &mut None).is_none());
        assert!(said(b"{\"type\":\"us", &mut None).is_none());
    }
}
