//! The conversations with Codex: what its hooks hear of them, and the files that it keeps them in.
//!
//! Codex says that the format of those files may change at any time, so what a hook hears does not
//! depend on them. They only tell whether it was a person who asked.

use crate::{Imported, New, Result, Wax, Who, import::time, json::mended, secrets::without_secrets};
use serde_json::Value;
use std::{
    fs::File,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::SystemTime,
};
use wax_core::checksum;
use wax_store::LONGEST;

/// How the keys of its messages begin.
const KEY: &str = "codex:";
/// What is in the names for turns that something else than the user began. Codex does not say which
/// there are, so whatever is unknown counts as the user's.
const NOT_BY_USER: [&str; 5] = ["exec", "auto", "schedule", "heartbeat", "agent"];
/// How far from the end of a file the current turn is looked for.
const NEAR: u64 = 4 << 20;

/// What a hook of Codex hears of a conversation.
#[derive(Clone, Copy, Debug)]
pub struct Heard<'a> {
    pub session: &'a str,
    /// One question of the user, with all that the agent does for it. Empty before the first.
    pub turn: &'a str,
    /// Where Codex works, and where it keeps the conversation.
    pub folder: &'a str,
    pub transcript: &'a Path,
}
impl Heard<'_> {
    /// Whether a person has this conversation, and not a program, such as with `codex exec`, or
    /// another agent.
    pub fn is_by_person(&self) -> bool {
        // Without the file nothing says that it is not.
        self.talk(false).is_none_or(|t| !t.by_program)
    }

    /// Whether the user asked something before this turn that is as `like` says.
    pub fn asked_before(&self, like: impl Fn(&str) -> bool) -> bool {
        let Ok(file) = File::open(self.transcript) else { return false };
        let (mut talk, mut lines, mut line) = (Talk::default(), BufReader::new(file), Vec::new());
        while lines.read_until(b'\n', &mut line).is_ok_and(|n| n > 0) {
            talk.read(&line);
            line.clear();
            if talk.turn == self.turn && !self.turn.is_empty() {
                return false;
            }
            if talk.said.drain(..).any(|n| n.who == Who::User && like(&n.text)) {
                return true;
            }
        }
        false
    }

    /// What its file tells about it, and, if `whole`, also what was said in this turn.
    fn talk(&self, whole: bool) -> Option<Talk> {
        let mut file = File::open(self.transcript).ok()?;
        let mut talk = Talk::default();
        let mut first = Vec::new();
        BufReader::new(&file).take(NEAR).read_until(b'\n', &mut first).ok()?;
        talk.read(&first);
        if whole {
            let from = file.metadata().ok()?.len().saturating_sub(NEAR);
            file.seek(SeekFrom::Start(from)).ok()?;
            let mut rest = Vec::new();
            file.take(NEAR).read_to_end(&mut rest).ok()?;
            for line in rest.split(|b| *b == b'\n') {
                let before = talk.turn.clone();
                talk.read(line);
                if talk.turn != before {
                    talk.said.clear();
                }
            }
            if talk.turn != self.turn {
                talk.said.clear();
            }
        }
        Some(talk)
    }
}

impl Wax {
    /// Saves what the user asked Codex.
    ///
    /// What looks like a password or a key is left out, and so is what the user put between
    /// `<private>` and `</private>`.
    pub fn save_question(&self, heard: Heard, text: &str) -> Result<()> {
        self.save_heard(heard, vec![(Who::User, text.to_owned(), None)])
    }

    /// Saves what Codex answered in the end. Also what the user asked in this turn, if that could
    /// not be saved when it was asked, but nothing from before `since`.
    pub fn save_answer(&self, heard: Heard, text: &str, since: i64) -> Result<()> {
        let mut all = Vec::new();
        let saved = self.shared.store.with_key(&format!("{KEY}{}:", heard.turn))?;
        if !saved.iter().any(|e| e.who == Who::User) {
            let said = heard.talk(true).map(|t| t.said).unwrap_or_default();
            let asked = said.into_iter().filter(|n| n.who == Who::User && n.at.is_some_and(|at| at >= since));
            all.extend(asked.map(|n| (n.who, n.text, n.at)));
        }
        all.push((Who::Agent, text.to_owned(), None));
        self.save_heard(heard, all)
    }

    fn save_heard(&self, heard: Heard, all: Vec<(Who, String, Option<i64>)>) -> Result<()> {
        let now = SystemTime::UNIX_EPOCH.elapsed().map_or(0, |t| t.as_millis() as i64);
        let talk = Talk {
            session: heard.session.into(),
            folder: heard.folder.into(),
            turn: heard.turn.into(),
            ..Talk::default()
        };
        let space = self.space_of(heard.folder)?;
        let new = all.iter().filter_map(|(who, text, at)| talk.message(*who, text, at.or(Some(now))));
        let new = new.filter(|n| n.text.len() <= LONGEST).map(|n| New { space: space.clone(), ..n });
        self.remember_all(&new.collect::<Vec<_>>())?;
        Ok(())
    }

    /// Saves what was said in every conversation that Codex keeps in `folder`, which is usually
    /// `~/.codex`. Each project becomes a space and each conversation a thread. Doing it again adds
    /// only what is new. Of all that the agent says for one question, this takes the last.
    ///
    /// What looks like a password or a key is left out, and so is what the user put between
    /// `<private>` and `</private>`.
    pub fn import_codex(&self, folder: &Path) -> Result<Imported> {
        let mut done = Imported::default();
        let mut files = Vec::new();
        // Any folder with such files in it will do.
        find(folder, 5, &mut files);
        files.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
        for file in files {
            // One file that cannot be read must not keep out the others.
            let Ok(file) = File::open(file) else { continue };
            let mut lines = BufReader::with_capacity(1 << 16, file);
            let (mut talk, mut line) = (Talk::default(), Vec::new());
            while lines.read_until(b'\n', &mut line).is_ok_and(|n| n > 0) && !talk.by_program {
                talk.read(&line);
                line.clear();
            }
            talk.is_over();
            let mut all = std::mem::take(&mut talk.said);
            let long = |n: &New| n.text.len() > LONGEST;
            done.too_long += all.iter().filter(|n| long(n)).count();
            all.retain(|n| !long(n));
            if all.is_empty() {
                continue;
            }
            let space = self.space_of(&talk.folder)?;
            all.iter_mut().for_each(|n| n.space.clone_from(&space));
            for batch in all.chunks(512) {
                done.new += self.remember_all(batch)?.new;
            }
            done.messages += all.len();
            done.conversations += 1;
        }
        Ok(done)
    }
}

/// The files of conversations in a folder and the folders in it: `rollout-<time>-<id>.jsonl`.
fn find(folder: &Path, deep: usize, files: &mut Vec<PathBuf>) {
    for e in std::fs::read_dir(folder).into_iter().flatten().flatten() {
        let path = e.path();
        if e.file_type().is_ok_and(|t| t.is_dir()) {
            if deep > 0 {
                find(&path, deep - 1, files);
            }
        } else if path.extension().is_some_and(|x| x == "jsonl")
            && e.file_name().to_string_lossy().starts_with("rollout-")
        {
            files.push(path);
        }
    }
}

/// A conversation, as far as it was read.
#[derive(Default)]
struct Talk {
    session: String,
    folder: String,
    /// A program has it, or a helper of the agent.
    by_program: bool,
    turn: String,
    /// Something else than the user began this turn, such as a plan for every morning.
    by_itself: bool,
    /// What the agent said last in this turn, and when.
    answer: Option<(String, Option<i64>)>,
    /// Whether this version says what the final answer is.
    says_final: bool,
    said: Vec<New>,
}

impl Talk {
    /// Reads a line. Most of them say nothing that is to be kept.
    fn read(&mut self, line: &[u8]) -> Option<()> {
        // The others may be long: what tools gave back, for example.
        let kind = &line[..line.len().min(200)];
        if ![&b"\"session_meta\""[..], b"\"turn_context\"", b"\"event_msg\""].iter().any(|k| has(kind, k)) {
            return None;
        }
        let line: Value = serde_json::from_slice(line).ok().or_else(|| {
            // Half an emoji makes it unreadable.
            serde_json::from_str(&mended(std::str::from_utf8(line).ok().filter(|l| l.contains("\\u"))?)).ok()
        })?;
        let at = line["timestamp"].as_str().and_then(time);
        let p = &line["payload"];
        match (line["type"].as_str()?, p["type"].as_str().unwrap_or("")) {
            // One that goes on with another has the beginning of that one after its own.
            ("session_meta", _) if self.session.is_empty() => {
                p["id"].as_str()?.clone_into(&mut self.session);
                p["cwd"].as_str().unwrap_or("").clone_into(&mut self.folder);
                // For helpers this is more than a word.
                let source = p["source"].as_str().unwrap_or(if p["source"].is_null() { "" } else { "exec" });
                self.by_program = ["exec", "mcp"].contains(&source)
                    || p["thread_source"].as_str().is_some_and(|s| s != "user")
                    || p["originator"] == "Claude Code";
            }
            ("turn_context", _) => self.begins(p["turn_id"].as_str()?),
            (_, "task_started" | "turn_started") => {
                self.begins(p["turn_id"].as_str()?);
                let by = p["turn_attribution"]["turn_trigger"].as_str().unwrap_or("");
                self.by_itself = NOT_BY_USER.iter().any(|n| by.contains(n));
            }
            (_, "user_message") => {
                // Before turns had names, this is the only sign that the last one is over.
                if self.turn.is_empty() {
                    self.is_over();
                }
                // Some versions told the agent about the folder this way too.
                if p["kind"].as_str().is_none_or(|k| k == "plain") {
                    self.says(Who::User, p["message"].as_str()?, at);
                }
            }
            (_, "agent_message") => self.answer = Some((p["message"].as_str()?.into(), at)),
            (_, "item_completed") => {
                let parts = p["item"]["content"].as_array()?.iter().filter_map(|c| c["text"].as_str());
                let said = parts.collect::<Vec<_>>().join("\n\n");
                match p["item"]["type"].as_str()? {
                    "UserMessage" => self.says(Who::User, &said, at),
                    "AgentMessage" => self.answer = Some((said, at)),
                    _ => {}
                }
            }
            (_, "task_complete" | "turn_complete") => {
                self.says_final = true;
                self.answer = None;
                self.says(Who::Agent, p["last_agent_message"].as_str()?, at);
            }
            (_, "turn_aborted") => self.answer = None,
            _ => {}
        }
        Some(())
    }

    /// Another turn begins, unless it is still the same.
    fn begins(&mut self, turn: &str) {
        if self.turn != turn {
            self.is_over();
            (self.turn, self.by_itself) = (turn.to_owned(), false);
        }
    }

    /// The turn is over, so the last thing that the agent said is its answer. Newer versions tell
    /// which one is, and when there is none.
    fn is_over(&mut self) {
        if let Some((text, at)) = self.answer.take().filter(|_| !self.says_final) {
            self.says(Who::Agent, &text, at);
        }
    }

    fn says(&mut self, who: Who, text: &str, at: Option<i64>) {
        self.said.extend(self.message(who, text, at));
    }

    fn message(&self, who: Who, text: &str, at: Option<i64>) -> Option<New> {
        if self.by_program || who == Who::User && self.by_itself {
            return None;
        }
        let words = if who == Who::User { asked(text) } else { text }.trim();
        let text = without_secrets(words.to_owned());
        if text.trim().is_empty() {
            return None;
        }
        let turn = match &*self.turn {
            // The first versions did not name them.
            "" => format!("{}:{}", self.session, at.unwrap_or(0)),
            turn => turn.to_owned(),
        };
        // The same text comes from a hook and from the file, perhaps with other gaps in it.
        let bare: String = words.split_whitespace().collect();
        let by = if who == Who::User { 'u' } else { 'a' };
        let hash = checksum(bare.as_bytes());
        Some(New {
            text,
            who,
            thread: self.session.clone(),
            at,
            key: Some(format!("{KEY}{turn}:{by}:{hash:016x}")),
            meta: (!self.folder.is_empty()).then(|| serde_json::json!({ "folder": self.folder }).to_string()),
            ..New::default()
        })
    }
}

/// What the user wrote, without what an editor or the app puts before it: which files are open, or
/// which were added.
fn asked(text: &str) -> &str {
    const BEFORE: [&str; 2] = ["# Context from my IDE setup:", "# Files mentioned by the user:"];
    const ASKS: [&str; 3] = ["## My request for Codex:", "## My request:", "## My request"];
    if !BEFORE.iter().any(|b| text.trim_start().starts_with(b)) {
        return text;
    }
    let mut at = 0;
    for line in text.split_inclusive('\n') {
        at += line.len();
        if ASKS.contains(&line.trim_end()) {
            return &text[at..];
        }
    }
    text
}

fn has(line: &[u8], word: &[u8]) -> bool {
    !word.is_empty() && line.windows(word.len()).any(|w| w == word)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn all(lines: &[&str]) -> Vec<(Who, String, String)> {
        let mut talk = Talk::default();
        for line in lines {
            talk.read(line.as_bytes());
        }
        talk.is_over();
        talk.said.into_iter().map(|n| (n.who, n.text, n.key.unwrap())).collect()
    }
    fn said(found: &[(Who, String, String)]) -> Vec<(Who, &str)> {
        found.iter().map(|(w, t, _)| (*w, &**t)).collect()
    }
    const META: &str = r#"{"timestamp":"2026-12-28T09:55:22.679Z","ordinal":0,"type":"session_meta","payload":{"id":"s1","cwd":"/code/boat","originator":"codex-tui","source":"vscode","thread_source":"user"}}"#;

    /// Lines as Codex 0.180 writes them, but shorter.
    #[test]
    fn a_conversation() {
        let started = r#"{"timestamp":"2026-12-28T09:56:54.000Z","type":"event_msg","payload":{"type":"task_started","turn_attribution":{"turn_id":"t1","turn_trigger":"user"},"turn_id":"t1"}}"#;
        let item = |kind: &str, text: &str| {
            let part = if kind == "UserMessage" { "text" } else { "Text" };
            format!(
                r#"{{"timestamp":"2026-12-28T09:56:55.000Z","type":"event_msg","payload":{{"type":"item_completed","turn_id":"t1","item":{{"type":"{kind}","content":[{{"type":"{part}","text":"{text}"}}]}}}}}}"#
            )
        };
        let same = r#"{"timestamp":"2026-12-28T09:56:55.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Paint the keel."}]}}"#;
        let done = r#"{"timestamp":"2026-12-28T09:57:01.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":"Both are blue."}}"#;
        let (keel, now, rudder) = (
            item("UserMessage", "Paint the keel."),
            item("AgentMessage", "I begin with the keel."),
            item("UserMessage", "Also the rudder."),
        );
        let last = item("AgentMessage", "Both are blue.");
        let found = all(&[META, started, same, &keel, &now, &rudder, &last, done]);
        let want =
            [(Who::User, "Paint the keel."), (Who::User, "Also the rudder."), (Who::Agent, "Both are blue.")];
        assert_eq!(said(&found), want);
        assert!(found[2].2.starts_with("codex:t1:a:"));
        assert!(found[0].2.starts_with("codex:t1:u:") && found[0].2 != found[1].2);
        // Stopped by the user before there was an answer.
        let stopped = r#"{"timestamp":"2026-12-28T09:57:01.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t1","reason":"interrupted"}}"#;
        assert_eq!(said(&all(&[META, started, &keel, &now, stopped])), want[..1]);
        // Something that runs every morning asks, not the user.
        let by_itself = started.replace(r#""turn_trigger":"user""#, r#""turn_trigger":"automation""#);
        assert_eq!(said(&all(&[META, &by_itself, &keel, done])), want[2..]);
        // Programs and helpers.
        for (from, to) in [
            (r#""source":"vscode""#, r#""source":"exec""#),
            (r#""source":"vscode""#, r#""source":{"subagent":{"thread_spawn":{"depth":1}}}"#),
            (r#""thread_source":"user""#, r#""thread_source":"subagent""#),
            (r#""originator":"codex-tui""#, r#""originator":"Claude Code""#),
        ] {
            assert!(META.contains(from));
            assert_eq!(all(&[&META.replace(from, to), started, &keel, done]), []);
        }
    }

    /// Lines as versions from 2025 wrote them.
    #[test]
    fn an_old_conversation() {
        let line = |second: u32, payload: &str| {
            format!(
                r#"{{"timestamp":"2025-10-01T10:00:0{second}.000Z","type":"event_msg","payload":{payload}}}"#
            )
        };
        let meta = r#"{"timestamp":"2025-10-01T10:00:00.000Z","type":"session_meta","payload":{"id":"s2","cwd":"/code/boat","source":"cli"}}"#;
        let lines = [
            line(1, r#"{"type":"user_message","message":"Paint the keel.","kind":"plain"}"#),
            line(2, r#"{"type":"agent_message","message":"I begin."}"#),
            line(3, r#"{"type":"agent_message","message":"It is blue."}"#),
            line(4, r#"{"type":"user_message","message":"And the rudder."}"#),
            line(5, r#"{"type":"agent_message","message":"Blue too."}"#),
        ];
        let turn = |id: &str| {
            format!(
                r#"{{"timestamp":"2025-10-01T10:00:00.000Z","type":"turn_context","payload":{{"turn_id":"{id}","cwd":"/code"}}}}"#
            )
        };
        let want = [
            (Who::User, "Paint the keel."),
            (Who::Agent, "It is blue."),
            (Who::User, "And the rudder."),
            (Who::Agent, "Blue too."),
        ];
        let (one, two) = (turn("t1"), turn("t2"));
        let [a, b, c, d, e] = &lines;
        assert_eq!(said(&all(&[meta, &one, a, b, c, &two, d, e])), want);
        // Before turns had names, a new question is the only sign that the last one was answered.
        let found = all(&[meta, a, b, c, d, e]);
        assert_eq!(said(&found), want);
        assert!(found[1].2.starts_with("codex:s2:1759312803000:a:"));
    }

    #[test]
    fn what_an_editor_adds() {
        let with =
            "# Context from my IDE setup:\n\n## Active file: a.rs\n\n## My request for Codex:\nRename it.\n";
        assert_eq!(asked(with).trim(), "Rename it.");
        assert_eq!(
            asked("# Files mentioned by the user:\n\n## a.png: /a.png\n\n## My request:\nWhat is it?"),
            "What is it?"
        );
        for own in
            ["# Plan\n\n## My request\nAll of it.", "# Context from my IDE setup:\nis what I read there."]
        {
            assert_eq!(asked(own), own);
        }
    }
}
