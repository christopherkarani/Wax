//! Wax as JSON in and JSON out. Every language other than Rust goes through this, so that the
//! part to write for each stays small.
//!
//! A request is an object whose `do` says what to do: see [`Request`]. The reply is
//! `{"ok": {...}}` or `{"error": {"kind", "message"}}`. More may be added to the objects in a reply
//! later, so pass over what you do not know. Times are milliseconds since 1970, places in a text are
//! counted in bytes, and `who` is `user`, `agent`, `tool` or `document`, or `member` for somebody else in a team.
//!
//! What can be done with the store of a [team](Wax::team) is done there if the request has its number as `team`:
//! `{"do": "list", "team": 1}`.

use crate::{
    Ask, Device, Entry, Error, Hit, Id, Imported, New, Page, Room, Rule, Sharing, Shelves, Source, Team,
    Through, Took, Wax, Who, wax_1_stores,
};
use serde::{Deserialize, Deserializer, Serialize, de::Error as _};
use serde_json::{Map, Value, json};
use std::time::Duration;

#[derive(Clone, Copy, Deserialize, Serialize, Default)]
#[serde(rename_all = "lowercase")]
enum Speaker {
    #[default]
    User,
    Agent,
    Tool,
    Document,
    Member,
    /// Only in what is found. Nobody can save one but with `save_note`.
    Note,
}
impl From<Speaker> for Who {
    fn from(s: Speaker) -> Self {
        match s {
            Speaker::User => Who::User,
            Speaker::Agent => Who::Agent,
            Speaker::Tool => Who::Tool,
            Speaker::Document => Who::Document,
            Speaker::Member => Who::Member,
            Speaker::Note => Who::Note,
        }
    }
}
impl From<Who> for Speaker {
    fn from(w: Who) -> Self {
        match w {
            Who::User => Speaker::User,
            Who::Agent => Speaker::Agent,
            Who::Tool => Speaker::Tool,
            Who::Document => Speaker::Document,
            Who::Member => Speaker::Member,
            Who::Note => Speaker::Note,
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Memory {
    text: String,
    #[serde(default)]
    who: Speaker,
    #[serde(default)]
    space: String,
    #[serde(default)]
    thread: String,
    at: Option<i64>,
    key: Option<String>,
    meta: Option<Value>,
    until: Option<i64>,
    /// The user says that all of it is a rule. Of anybody else, it is a suggestion.
    #[serde(default)]
    rule: bool,
}

/// Everything that can be asked for. The fields are those of the functions of [`Wax`].
#[derive(Deserialize)]
#[serde(tag = "do", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    /// Replies with the `ids`, and how many are `new`, which a key that was saved before is not.
    Remember {
        #[serde(deserialize_with = "objects")]
        memories: Vec<Memory>,
    },
    /// Replies with the new `id`.
    Correct {
        id: String,
        text: String,
        #[serde(default)]
        who: Speaker,
    },
    /// Replies with the `ids` of all versions, whether erasing them is `complete`, and how many `notes` that were made
    /// from them were erased too.
    Forget {
        ids: Vec<String>,
    },
    Recall {
        question: String,
        /// The same question in other words.
        #[serde(default)]
        also: Vec<String>,
        #[serde(default)]
        spaces: Vec<String>,
        #[serde(default)]
        who: Vec<Speaker>,
        thread: Option<String>,
        not_thread: Option<String>,
        since: Option<i64>,
        until: Option<i64>,
        limit: Option<usize>,
        /// In milliseconds.
        patience: Option<u64>,
        #[serde(default)]
        explain: bool,
        /// Look only in this store, and not in those of the teams.
        #[serde(default)]
        only_own: bool,
        /// When it is asked, for words such as "yesterday". If null, now.
        now: Option<i64>,
    },
    /// Packs what fits a question into about so many `tokens` for a language model. Replies with
    /// the `text` and its `sources`. Without a question, it says how the latest conversations ended.
    Brief {
        #[serde(default)]
        question: String,
        /// The same question in other words.
        #[serde(default)]
        also: Vec<String>,
        #[serde(default)]
        spaces: Vec<String>,
        #[serde(default)]
        who: Vec<Speaker>,
        thread: Option<String>,
        not_thread: Option<String>,
        since: Option<i64>,
        until: Option<i64>,
        tokens: usize,
        /// Dates are those of a clock so many minutes ahead of UTC, instead of this computer's.
        ahead: Option<i32>,
        /// The spaces whose rules to tell, such as that of the project someone works on. All, if null.
        rules: Option<Vec<String>>,
        /// Number the sources by their place in the store, `seq`, instead of from 1 on.
        #[serde(default)]
        lasting: bool,
        /// In milliseconds.
        patience: Option<u64>,
        /// Look only in this store, and not in those of the teams.
        #[serde(default)]
        only_own: bool,
        /// Whether the question is about all that was said of something, such as how a project went or in what order
        /// things were done. If null, its words decide, if they are English.
        wide: Option<bool>,
        /// When it is asked, for words such as "yesterday". If null, now.
        now: Option<i64>,
    },
    /// Replies with the `rules` that the user gave, the newest first: the `entry` and which `parts`
    /// of its text are one, and whether the user has `marked` it.
    Rules {
        #[serde(default)]
        spaces: Vec<String>,
    },
    /// What others say that the user wants from now on. Replies with the `memories`, the newest first.
    Suggestions {
        #[serde(default)]
        spaces: Vec<String>,
    },
    /// Whether the user says that something is a `rule`. Replies with its `id`, which is a new one if
    /// somebody else had said it.
    SetRule {
        id: String,
        rule: bool,
    },
    /// Replies with the `memory`, or null.
    Get {
        id: String,
    },
    /// Replies with the `memories`, the oldest first.
    History {
        id: String,
    },
    /// Replies with the `memories`, the newest first.
    List {
        space: Option<String>,
        before: Option<u64>,
        #[serde(default)]
        ended: bool,
        limit: Option<usize>,
    },
    /// Replies with the `spaces`.
    // With braces, because without them unknown fields would be let through.
    Spaces {},
    Stats {},
    /// Waits for the index, for at most `patience` milliseconds. Replies whether all is
    /// `settled`.
    Settle {
        patience: u64,
    },
    /// Saves the conversations that Claude Code keeps in a folder.
    ImportClaudeCode {
        folder: String,
    },
    /// The same for those that Codex keeps.
    ImportCodex {
        folder: String,
    },
    /// Saves what stores of Wax 1 remember: these files, or else those in the usual places.
    #[serde(rename = "import_wax_1")]
    ImportWax1 {
        stores: Option<Vec<std::path::PathBuf>>,
    },
    /// Shares the store with other devices through a `folder` of its own, which a service such as iCloud
    /// Drive brings to all of them, or through the Wax `server` at this address. `name` is what the user calls
    /// this device. Replies with the `code` that another device needs to join.
    Share {
        folder: Option<std::path::PathBuf>,
        server: Option<String>,
        name: String,
    },
    /// Makes this store and one that is shared already the same.
    JoinSharing {
        folder: Option<std::path::PathBuf>,
        server: Option<String>,
        code: String,
        name: String,
    },
    /// Replies with the `sharing`, or null: its `folder` or `server`, its `code` and `name`, the `devices`, and
    /// the `trouble` that there was the last time.
    Sharing {},
    /// Shares what is new now, for at most `patience` milliseconds. Replies whether it is `done`, and what
    /// came of it. This also happens by itself, for as long as a program has the store open.
    Sync {
        patience: u64,
    },
    /// Takes a device that is lost off the list.
    RemoveDevice {
        id: String,
    },
    StopSharing {},
    /// Replies with the `teams` that the user is in: the `number` and the `name` of each, and what the user is called
    /// in it, `me`.
    Teams {},
    /// Begins a team whose members reach each other through a `folder` of its own or a Wax `server`, like the devices of
    /// one user. Replies with the `team` and the `invitation` that others need to join.
    BeginTeam {
        name: String,
        me: String,
        folder: Option<std::path::PathBuf>,
        server: Option<String>,
    },
    /// Replies with the `team`. Only a team that shares through a folder needs one here. If this is an invitation to a
    /// team that the user is in already, but in another place, this is an error of the kind `moves`, unless the user is
    /// to go there `anyway`: somebody who was kept out of the team can make such an invitation too.
    JoinTeam {
        invitation: String,
        me: String,
        folder: Option<std::path::PathBuf>,
        #[serde(default)]
        anyway: bool,
    },
    /// Erases what the team has on this device. Replies whether a server was `told`. If something that the user did in
    /// it has not reached the others, this is an error of the kind `unsent`, unless it is to be left `anyway`.
    LeaveTeam {
        team: u64,
        #[serde(default)]
        anyway: bool,
    },
    /// Replies with the `invitation` to the `team`.
    Invitation {},
    /// Has the `team` go on in another place with another code. Replies with the new `invitation`, which everybody needs
    /// who is to stay in it.
    RenewTeam {
        folder: Option<std::path::PathBuf>,
        server: Option<String>,
    },
    /// Gives a team a copy of some of the user's own memories, with the name of the `space` they are in, or another one.
    /// Replies like `remember`, with the ids that they have there.
    ShareWith {
        team: u64,
        ids: Vec<String>,
        space: Option<String>,
    },
    /// Whether there seems to be a password or a key in a text, which others should not see. Replies with `secrets`.
    HasSecrets {
        text: String,
    },
    /// Replies with the `memories` in teams that are copies of one of the user's own.
    SharedWith {
        id: String,
    },
    /// What to ask a language model, so that Wax can remember in few words what took many. Replies with the `note` that
    /// is wanted, or null: its `ticket`, the `prompt`, and the `space` and number of `messages` that it is about.
    /// What the user said goes to that model, so do this only if the user wants it.
    NextNote {},
    /// Replies how many are `wanted` now.
    NotesWanted {},
    /// Saves what the model answered. Replies with the `id` of the note, or null if there was nothing to note, or if
    /// something that it was about is gone. Without an `answer`, the same can be asked again at once.
    SaveNote {
        ticket: String,
        answer: Option<String>,
    },
    /// Replies how many index files were `damaged`. They are made again.
    Check {},
    /// Closes all files. Until `resume`, all else is refused. Replies whether it is `paused`: not if
    /// `resume` came while it waited for what others were doing. It does not wait if `wait` is false,
    /// and `wait_for_pause` does only that.
    Pause {
        #[serde(default = "yes")]
        wait: bool,
    },
    WaitForPause {},
    Resume {},
}

fn yes() -> bool {
    true
}

/// What can be done with the store of a team.
const IN_A_TEAM: [&str; 12] = [
    "remember",
    "recall",
    "brief",
    "list",
    "spaces",
    "stats",
    "settle",
    "sharing",
    "sync",
    "remove_device",
    "invitation",
    "renew_team",
];

fn through(folder: Option<std::path::PathBuf>, server: Option<String>) -> crate::Result<Through> {
    match (folder, server) {
        (Some(folder), None) => Ok(Through::Folder(folder)),
        (None, Some(address)) => Ok(Through::Server(address)),
        _ => Err(ONE_OF_THEM),
    }
}

fn team(t: &Team) -> Value {
    json!({"number": t.number, "name": t.name, "me": t.me})
}

const ONE_OF_THEM: Error = Error::Invalid("it can be shared through a folder or a server");

impl Wax {
    /// Does what `request` says. Never panics: a mistake in Wax itself is a reply of the kind
    /// `internal`.
    #[cfg(not(target_family = "wasm"))]
    pub fn call(&self, request: &str) -> String {
        let run = || crate::net::now(self.reply(request));
        // Nothing is left half done by a panic: every change to the store is one transaction, and
        // locks are taken again even if the thread that held them panicked.
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(run)).unwrap_or_else(|_| mistake()).to_string()
    }

    /// Does what `request` says. This waits only if it needs a server.
    pub async fn reply(&self, request: &str) -> Value {
        // Not from a list, which would make the order of the fields matter.
        let wrong = |e| error("invalid", &format!("the request cannot be read: {e}"));
        let mut r = match object(request) {
            Ok(r) => r,
            Err(e) => return wrong(e),
        };
        let is_for_team = r.get("do").and_then(Value::as_str).is_some_and(|d| IN_A_TEAM.contains(&d));
        let number = if is_for_team { r.remove("team").filter(|t| !t.is_null()) } else { None };
        let r = match Request::deserialize(Value::Object(r)) {
            Ok(r) => r,
            Err(e) => return wrong(e),
        };
        let done = match number {
            None => self.answer(r).await,
            // Never above what a team can have, so that it is just not there.
            Some(n) => match self.team(n.as_u64().unwrap_or(0)) {
                Ok(team) => team.answer(r).await,
                Err(e) => Err(e),
            },
        };
        done.unwrap_or_else(|e| failure(&e))
    }

    async fn answer(&self, r: Request) -> crate::Result<Value> {
        let ok = match r {
            Request::Remember { memories } => {
                let new = |m: Memory| New {
                    text: m.text,
                    who: m.who.into(),
                    space: m.space,
                    thread: m.thread,
                    at: m.at,
                    key: m.key,
                    meta: m.meta.map(|m| m.to_string()),
                    until: m.until,
                    rule: m.rule,
                };
                let saved = self.remember_all(&memories.into_iter().map(new).collect::<Vec<_>>())?;
                json!({"ids": names(&saved.ids), "new": saved.new})
            }
            Request::Correct { id, text, who } => {
                json!({"id": self.correct(id.parse()?, &text, who.into())?.to_string()})
            }
            Request::Forget { ids } => {
                let ids: Vec<Id> = ids.iter().map(|i| i.parse()).collect::<crate::Result<_>>()?;
                let f = self.forget(&ids)?;
                json!({"ids": names(&f.ids), "complete": f.complete, "notes": f.notes})
            }
            Request::Recall {
                question,
                also,
                spaces,
                who,
                thread,
                not_thread,
                since,
                until,
                limit,
                patience,
                explain,
                only_own,
                now,
            } => {
                let or = Ask::new(question);
                let who = who.into_iter().map(Who::from).collect();
                let a = self.recall(&Ask {
                    shelves: Shelves { spaces, who, thread, not_thread },
                    since,
                    until,
                    limit: limit.unwrap_or(or.limit),
                    patience: patience.map_or(or.patience, Duration::from_millis),
                    explain,
                    also,
                    only_own,
                    now,
                    ..or
                })?;
                json!({
                    "hits": a.hits.iter().map(hit).collect::<Vec<_>>(),
                    "complete": a.complete,
                    "passages": a.passages,
                    "took": times(&a.took),
                })
            }
            Request::Brief {
                question,
                also,
                spaces,
                who,
                thread,
                not_thread,
                since,
                until,
                tokens,
                ahead,
                rules,
                lasting,
                patience,
                only_own,
                wide,
                now,
            } => {
                let or = Ask::new(question);
                let who = who.into_iter().map(Who::from).collect();
                let ask = Ask {
                    shelves: Shelves { spaces, who, thread, not_thread },
                    since,
                    until,
                    rules,
                    patience: patience.map_or(or.patience, Duration::from_millis),
                    also,
                    only_own,
                    wide,
                    now,
                    ..or
                };
                let b = self.brief(&ask, Room { tokens, ahead, lasting })?;
                let source = |s: &Source| {
                    let parts: Vec<_> = s.parts.iter().map(range).collect();
                    json!({
                        "number": s.number,
                        "entry": entry(&s.entry),
                        "score": s.score,
                        "parts": parts,
                        "rule": s.rule,
                    })
                };
                json!({
                    "text": b.text,
                    "tokens": b.tokens,
                    "sources": b.sources.iter().map(source).collect::<Vec<_>>(),
                    "complete": b.complete,
                    "passages": b.passages,
                    "took": times(&b.took),
                })
            }
            Request::Rules { spaces } => {
                let rule = |r: &Rule| {
                    let parts: Vec<_> = r.parts.iter().map(range).collect();
                    json!({"entry": entry(&r.entry), "parts": parts, "marked": r.marked})
                };
                let all = self.rules(&Shelves { spaces, ..Shelves::default() })?;
                json!({"rules": all.iter().map(rule).collect::<Vec<_>>()})
            }
            Request::SetRule { id, rule } => {
                json!({"id": self.set_rule(id.parse()?, rule)?.to_string()})
            }
            Request::Suggestions { spaces } => {
                let all = self.suggestions(&Shelves { spaces, ..Shelves::default() })?;
                json!({"memories": entries(&all)})
            }
            Request::Get { id } => json!({"memory": self.get(id.parse()?)?.as_ref().map(entry)}),
            Request::History { id } => json!({"memories": entries(&self.history(id.parse()?)?)}),
            Request::List { space, before, ended, limit } => {
                let page = Page { space: space.as_deref(), before, ended, most: limit.unwrap_or(50) };
                json!({"memories": entries(&self.list(page)?)})
            }
            Request::Spaces {} => {
                let one = |(name, n): &(String, u64)| json!({"name": name, "current": n});
                json!({"spaces": self.spaces()?.iter().map(one).collect::<Vec<_>>()})
            }
            Request::Stats {} => {
                let s = self.stats()?;
                json!({
                    "current": s.current,
                    "ever": s.ever,
                    "spaces": s.spaces,
                    "unread": s.unread,
                    "segments": s.segments,
                    "log_bytes": s.log_bytes,
                    "index_bytes": s.index_bytes,
                    "trouble": self.trouble(),
                })
            }
            Request::Settle { patience } => {
                json!({"settled": self.settle(Duration::from_millis(patience))?})
            }
            Request::ImportClaudeCode { folder } => brought(self.import_claude_code(folder.as_ref())?),
            Request::ImportCodex { folder } => brought(self.import_codex(folder.as_ref())?),
            Request::ImportWax1 { stores } => {
                let m = self.import_wax_1(&stores.unwrap_or_else(wax_1_stores))?;
                let failed =
                    m.failed.iter().map(|(store, why)| json!({"store": store.to_string_lossy(), "why": why}));
                json!({
                    "stores": m.stores,
                    "failed": failed.collect::<Vec<_>>(),
                    "memories": m.memories,
                    "new": m.new,
                    "withdrawn": m.withdrawn,
                    "forgotten": m.forgotten,
                    "over": m.over,
                    "unreadable": m.unreadable,
                    "too_long": m.too_long,
                    "private": m.private,
                })
            }
            Request::Share { folder, server, name } => shared(&match (folder, server) {
                (Some(folder), None) => self.share(&folder, &name)?,
                (None, Some(address)) => self.begin_on(&address, &name).await?,
                _ => return Err(ONE_OF_THEM),
            }),
            Request::JoinSharing { folder, server, code, name } => shared(&match (folder, server) {
                (Some(folder), None) => self.join(&folder, &code, &name)?,
                (None, Some(address)) => self.enter_on(&address, &code, &name).await?,
                _ => return Err(ONE_OF_THEM),
            }),
            Request::Sharing {} => {
                let sharing = self.sharing()?.map(|s| {
                    let mut all = shared(&s);
                    // The folder may be out of reach now, which is no reason not to tell the rest.
                    let (devices, trouble) = match self.devices() {
                        Ok(d) => (d, self.sharing_trouble()),
                        Err(e) => (Vec::new(), Some(e.to_string())),
                    };
                    all["devices"] = devices.iter().map(device).collect();
                    all["trouble"] = json!(trouble);
                    all
                });
                json!({ "sharing": sharing })
            }
            Request::Sync { patience } => {
                match self.sync_all(Duration::from_millis(patience), false).await? {
                    None => json!({"done": false}),
                    Some(s) => json!({
                        "done": true,
                        "new": s.new,
                        "sent": s.sent,
                        "erased": s.erased,
                        "told": s.told,
                        "waiting": s.waiting,
                        "unreadable": s.unreadable,
                        "damaged": s.damaged.iter().map(|p| p.to_string_lossy()).collect::<Vec<_>>(),
                        "clean": s.clean,
                        "devices": s.devices.iter().map(device).collect::<Vec<_>>(),
                    }),
                }
            }
            Request::RemoveDevice { id } => {
                self.remove_device(id.parse()?)?;
                json!({})
            }
            Request::StopSharing {} => {
                json!({"told": self.leave().await?})
            }
            Request::Teams {} => json!({"teams": self.teams()?.iter().map(team).collect::<Vec<_>>()}),
            Request::BeginTeam { name, me, folder, server } => {
                let t = self.new_team(&name, &me, &through(folder, server)?).await?;
                json!({"team": team(&t), "invitation": self.team(t.number)?.invitation()?})
            }
            Request::JoinTeam { invitation, me, folder, anyway } => {
                json!({"team": team(&self.enter_team(&invitation, &me, folder.as_deref(), anyway).await?)})
            }
            Request::LeaveTeam { team, anyway } => json!({"told": self.quit_team(team, anyway).await?}),
            Request::Invitation {} => json!({"invitation": self.invitation()?}),
            Request::RenewTeam { folder, server } => {
                self.begin_again(&through(folder, server)?).await?;
                json!({"invitation": self.invitation()?})
            }
            Request::ShareWith { team, ids, space } => {
                let ids: Vec<Id> = ids.iter().map(|i| i.parse()).collect::<crate::Result<_>>()?;
                let saved = self.share_with(team, &ids, space.as_deref())?;
                json!({"ids": names(&saved.ids), "new": saved.new})
            }
            Request::HasSecrets { text } => json!({"secrets": crate::has_secrets(&text)}),
            Request::SharedWith { id } => json!({"memories": entries(&self.shared_with(id.parse()?)?)}),
            Request::NextNote {} => {
                let note = |n: crate::Wanted| {
                    json!({
                        "ticket": n.ticket.to_string(),
                        "prompt": n.prompt,
                        "space": n.space,
                        "messages": n.messages,
                    })
                };
                json!({"note": self.next_note()?.map(note)})
            }
            Request::NotesWanted {} => json!({"wanted": self.notes_wanted()?}),
            Request::SaveNote { ticket, answer } => {
                let id = self.save_note(ticket.parse()?, answer.as_deref())?;
                json!({"id": id.map(|id| id.to_string())})
            }
            Request::Check {} => json!({"damaged": self.check()?}),
            Request::Pause { wait } => {
                self.begin_pause();
                json!({"paused": !wait || self.wait_for_pause()})
            }
            Request::WaitForPause {} => json!({"paused": self.wait_for_pause()}),
            Request::Resume {} => {
                self.resume();
                json!({})
            }
        };
        Ok(json!({ "ok": ok }))
    }
}

fn shared(s: &Sharing) -> Value {
    let (through, what) = match s.address() {
        Some(address) => ("server", address),
        None => ("folder", s.folder.to_string_lossy().into_owned()),
    };
    json!({through: what, "code": s.code.to_string(), "name": s.name})
}

fn device(d: &Device) -> Value {
    json!({
        "id": d.id.to_string(),
        "name": d.name,
        "here": d.here,
        "at": d.at,
        "behind": d.behind,
        "to_forget": d.to_forget,
        "unreadable": d.unreadable,
    })
}

fn brought(i: Imported) -> Value {
    json!({
        "conversations": i.conversations,
        "messages": i.messages,
        "new": i.new,
        "too_long": i.too_long,
        "unread": i.unread,
    })
}

/// Reads an object, also one with halves of characters in it.
pub fn object(text: &str) -> serde_json::Result<Map<String, Value>> {
    serde_json::from_str(text).or_else(|e| match text.contains("\\u") {
        true => serde_json::from_str(&mended(text)),
        false => Err(e),
    })
}

/// Whether there is a request that says `what` in its `do`.
pub fn knows(what: &str) -> bool {
    let without_more = serde_json::from_value::<Request>(json!({ "do": what }));
    without_more.map_or_else(|e| !e.to_string().contains("unknown variant"), |_| true)
}

/// JSON without halves of characters. A program writes those if it cuts a text in the middle of an
/// emoji, but strictly they are not allowed.
pub fn mended(text: &str) -> String {
    let half = |at: usize| {
        let hex = text.get(at..at + 6)?.strip_prefix("\\u")?;
        u16::from_str_radix(hex, 16).ok()
    };
    let (mut out, mut from, mut at) = (String::with_capacity(text.len()), 0, 0);
    while let Some(next) = text[at..].find('\\') {
        let here = at + next;
        at = match (half(here), half(here + 6)) {
            (Some(0xD800..0xDC00), Some(0xDC00..0xE000)) => here + 12,
            (Some(0xD800..0xE000), _) => {
                out += &text[from..here];
                out += "\\ufffd";
                from = here + 6;
                from
            }
            // The next character belongs to this one, whatever it is.
            _ => here + 1 + text[here + 1..].chars().next().map_or(0, char::len_utf8),
        };
    }
    out + &text[from..]
}

/// Reads a list of objects, but not of lists.
fn objects<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<Memory>, D::Error> {
    let all = Vec::<Map<String, Value>>::deserialize(d)?;
    all.into_iter().map(|m| Memory::deserialize(Value::Object(m)).map_err(D::Error::custom)).collect()
}

fn entries(all: &[Entry]) -> Vec<Value> {
    all.iter().map(entry).collect()
}

fn names(ids: &[Id]) -> Vec<String> {
    ids.iter().map(Id::to_string).collect()
}

fn entry(e: &Entry) -> Value {
    json!({
        "seq": e.seq,
        "id": e.id.to_string(),
        "text": e.text,
        "who": Speaker::from(e.who),
        "space": e.space,
        "thread": e.thread,
        "at": e.at,
        "saved": e.saved,
        "key": e.key,
        "meta": e.meta.as_ref().and_then(|m| serde_json::from_str::<Value>(m).ok()),
        "replaces": e.replaces.map(|r| r.to_string()),
        "current": e.current,
        "until": e.until,
        "team": e.team,
        "by": e.by,
    })
}

fn times(t: &Took) -> Value {
    let ms = |d: Duration| d.as_secs_f64() * 1e3;
    json!({
        "waiting": ms(t.waiting),
        "reading": ms(t.reading),
        "searching": ms(t.searching),
        "fetching": ms(t.fetching),
    })
}

fn range(r: &std::ops::Range<usize>) -> Value {
    json!([r.start, r.end])
}

fn hit(h: &Hit) -> Value {
    let mut v = json!({
        "entry": entry(&h.entry),
        "score": h.score,
        "timely": h.timely,
        "passage": range(&h.passage),
    });
    if !h.why.is_empty() {
        let why = h.why.iter().map(|w| {
            json!({
                "asked": range(&w.asked),
                "found": range(&w.found),
                "similarity": w.similarity,
                "share": w.share,
            })
        });
        v["why"] = why.collect();
    }
    v
}

/// The reply for something that went wrong.
pub fn failure(e: &Error) -> Value {
    let kind = match e {
        Error::Sqlite(_) | Error::Io(_) => "storage",
        Error::NotAStore(_) => "not_a_store",
        Error::Paused => "paused",
        Error::Newer => "newer",
        Error::Changed => "changed",
        Error::Model(_) => "model",
        Error::Folder(..) => "folder",
        Error::Server(..) => "server",
        Error::NotFound(_) => "not_found",
        Error::Unsent(_) => "unsent",
        Error::Moves(_) => "moves",
        Error::Invalid(_) => "invalid",
    };
    error(kind, &e.to_string())
}

/// The reply when Wax itself did something wrong.
pub fn mistake() -> Value {
    error("internal", crate::engine::MISTAKE)
}

fn error(kind: &str, message: &str) -> Value {
    json!({"error": {"kind": kind, "message": message}})
}
