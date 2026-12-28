//! Bringing in what is already there: the conversations that Claude Code keeps on this computer.

use crate::{New, Result, Wax, Who};
use serde::Deserialize;
use std::{
    fs::File,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
};

/// What was brought in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Imported {
    pub conversations: usize,
    /// Messages with something in them that a person or the agent said.
    pub messages: usize,
    /// How many of them were not in the store yet.
    pub new: u64,
}

/// One line of a transcript. Everything else in it is left out: commands, files that were read,
/// what tools gave back, and the agent's thinking.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Line {
    #[serde(rename = "type")]
    kind: String,
    uuid: String,
    session_id: String,
    timestamp: String,
    #[serde(default)]
    cwd: String,
    /// Written by Claude Code itself, by a helper of the agent, or as a summary of what is above.
    #[serde(default)]
    is_meta: bool,
    #[serde(default)]
    is_sidechain: bool,
    #[serde(default)]
    is_compact_summary: bool,
    #[serde(default)]
    is_api_error_message: bool,
    message: Message,
}
#[derive(Deserialize)]
struct Message {
    content: Content,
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
        let before = self.stats()?.ever;
        let mut done = Imported::default();
        for file in transcripts(folder)? {
            // One file that cannot be read must not keep out the others.
            let Ok(file) = File::open(file) else { continue };
            let mut lines = BufReader::with_capacity(1 << 16, file);
            let (mut line, mut batch, mut any) = (Vec::new(), Vec::new(), false);
            loop {
                line.clear();
                let more = lines.read_until(b'\n', &mut line).is_ok_and(|n| n > 0);
                batch.extend(said(&line));
                if batch.len() == 512 || !more && !batch.is_empty() {
                    self.remember_all(&batch)?;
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
        done.new = self.stats()?.ever - before;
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

/// What a person or the agent said in one line of a transcript, if anything.
fn said(line: &[u8]) -> Option<New> {
    let l: Line = serde_json::from_slice(line).ok()?;
    let who = match l.kind.as_str() {
        "user" => Who::User,
        "assistant" => Who::Agent,
        _ => return None,
    };
    if l.is_meta || l.is_sidechain || l.is_compact_summary || l.is_api_error_message {
        return None;
    }
    let texts = match l.message.content {
        Content::Text(t) => vec![t],
        Content::Blocks(b) => b.into_iter().filter(|b| b.kind == "text").filter_map(|b| b.text).collect(),
    };
    let texts: Vec<_> = texts.iter().filter_map(|t| words(t, who)).collect();
    if texts.is_empty() {
        return None;
    }
    // Folders are written the way of the computer that the transcript is from.
    let project = l.cwd.rsplit(['/', '\\']).find(|p| !p.is_empty()).unwrap_or("claude-code");
    Some(New {
        text: texts.join("\n\n"),
        who,
        space: project.to_owned(),
        thread: l.session_id,
        at: time(&l.timestamp),
        key: Some(format!("claude-code:{}", l.uuid)),
        meta: None,
    })
}

/// The part of a text that somebody wrote, without what Claude Code puts in by itself.
fn words(text: &str, who: Who) -> Option<String> {
    let mut text = text.to_owned();
    if who == Who::User {
        const OWN: [&str; 9] = [
            "<command-name>",
            "<command-message>",
            "<local-command-",
            "<bash-input>",
            "<bash-stdout>",
            "<bash-stderr>",
            "<task-notification>",
            "Caveat: The messages below",
            "[Request interrupted",
        ];
        while let Some(from) = text.find("<system-reminder>") {
            let end = "</system-reminder>";
            let to = text[from..].find(end).map_or(text.len(), |n| from + n + end.len());
            text.replace_range(from..to, "");
        }
        if OWN.iter().any(|o| text.trim_start().starts_with(o)) {
            return None;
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
            said(l.as_bytes())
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
        assert!(line("user", r#""<command-name>/clear</command-name>""#, "").is_none());
        assert!(line("user", r#""hello""#, r#","isMeta":true"#).is_none());
        assert!(line("user", r#""hello""#, r#","isSidechain":true"#).is_none());
        assert!(line("system", r#""hello""#, "").is_none());
        assert!(
            said(b"{\"type\":\"summary\",\"summary\":\"x\"}").is_none() && said(b"{\"type\":\"us").is_none()
        );
    }
}
