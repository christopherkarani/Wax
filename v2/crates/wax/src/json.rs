//! Wax as JSON in and JSON out. Every language other than Rust goes through this, so that the
//! part to write for each stays small.
//!
//! A request is an object whose `do` says what to do: see [`Request`]. The reply is `{"ok": ...}`
//! or `{"error": {"kind", "message"}}`. Times are milliseconds since 1970, places in a text are
//! counted in bytes, and `who` is `user`, `agent`, `tool` or `document`.

use crate::{Answer, Ask, Entry, Error, Hit, Id, New, Page, Shelves, Wax, Who};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::time::Duration;

#[derive(Clone, Copy, Deserialize, Serialize, Default)]
#[serde(rename_all = "lowercase")]
enum Speaker {
    #[default]
    User,
    Agent,
    Tool,
    Document,
}
impl From<Speaker> for Who {
    fn from(s: Speaker) -> Self {
        match s {
            Speaker::User => Who::User,
            Speaker::Agent => Who::Agent,
            Speaker::Tool => Who::Tool,
            Speaker::Document => Who::Document,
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
}

/// Everything that can be asked for. The fields are those of the functions of [`Wax`].
#[derive(Deserialize)]
#[serde(tag = "do", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    /// Replies with the ids.
    Remember {
        memories: Vec<Memory>,
    },
    /// Replies with the new id.
    Correct {
        id: String,
        text: String,
        #[serde(default)]
        who: Speaker,
    },
    Forget {
        ids: Vec<String>,
    },
    Recall {
        question: String,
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
    },
    Get {
        id: String,
    },
    History {
        id: String,
    },
    List {
        space: Option<String>,
        before: Option<u64>,
        #[serde(default)]
        ended: bool,
        limit: Option<usize>,
    },
    // With braces, because without them unknown fields would be let through.
    Spaces {},
    Stats {},
    /// Waits for the index, for at most `patience` milliseconds. Replies whether it is done.
    Settle {
        patience: u64,
    },
    /// Saves the conversations that Claude Code keeps in a folder.
    ImportClaudeCode {
        folder: String,
    },
    /// Replies how many index files were damaged and are made again.
    Check {},
}

impl Wax {
    /// Does what `request` says. Never panics: a mistake in Wax itself is a reply of the kind
    /// `internal`.
    pub fn call(&self, request: &str) -> String {
        let run = || match serde_json::from_str(request) {
            Ok(r) => self.answer(r).unwrap_or_else(|e| failure(&e)),
            Err(e) => error("invalid", &format!("the request cannot be read: {e}")),
        };
        // Nothing is left half done by a panic: every change to the store is one transaction, and
        // locks are taken again even if the thread that held them panicked.
        let done = std::panic::catch_unwind(std::panic::AssertUnwindSafe(run));
        done.unwrap_or_else(|_| error("internal", "something is wrong in Wax itself; please report it"))
            .to_string()
    }

    fn answer(&self, r: Request) -> crate::Result<Value> {
        let ms = |d: Duration| d.as_secs_f64() * 1e3;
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
                };
                let ids = self.remember_all(&memories.into_iter().map(new).collect::<Vec<_>>())?;
                json!(names(&ids))
            }
            Request::Correct { id, text, who } => {
                json!(self.correct(id.parse()?, &text, who.into())?.to_string())
            }
            Request::Forget { ids } => {
                let ids: Vec<Id> = ids.iter().map(|i| i.parse()).collect::<crate::Result<_>>()?;
                let f = self.forget(&ids)?;
                json!({"ids": names(&f.ids), "complete": f.complete})
            }
            Request::Recall {
                question,
                spaces,
                who,
                thread,
                not_thread,
                since,
                until,
                limit,
                patience,
                explain,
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
                    ..or
                })?;
                let Answer { hits, complete, passages, took } = a;
                json!({
                    "hits": hits.iter().map(hit).collect::<Vec<_>>(),
                    "complete": complete,
                    "passages": passages,
                    "took": {
                        "waiting": ms(took.waiting),
                        "reading": ms(took.reading),
                        "searching": ms(took.searching),
                        "fetching": ms(took.fetching),
                    },
                })
            }
            Request::Get { id } => self.get(id.parse()?)?.as_ref().map_or(Value::Null, entry),
            Request::History { id } => self.history(id.parse()?)?.iter().map(entry).collect(),
            Request::List { space, before, ended, limit } => {
                let page = Page { space: space.as_deref(), before, ended, most: limit.unwrap_or(50) };
                self.list(page)?.iter().map(entry).collect()
            }
            Request::Spaces {} => {
                self.spaces()?.iter().map(|(name, n)| json!({"name": name, "current": n})).collect()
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
            Request::Settle { patience } => json!(self.settle(Duration::from_millis(patience))?),
            Request::ImportClaudeCode { folder } => {
                let i = self.import_claude_code(folder.as_ref())?;
                json!({"conversations": i.conversations, "messages": i.messages, "new": i.new})
            }
            Request::Check {} => json!(self.check()?),
        };
        Ok(json!({ "ok": ok }))
    }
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
    })
}

fn hit(h: &Hit) -> Value {
    let range = |r: &std::ops::Range<usize>| json!([r.start, r.end]);
    let mut v = json!({"entry": entry(&h.entry), "score": h.score, "passage": range(&h.passage)});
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
        Error::Newer => "newer",
        Error::Changed => "changed",
        Error::Model(_) => "model",
        Error::NotFound(_) => "not_found",
        Error::Invalid(_) => "invalid",
    };
    error(kind, &e.to_string())
}

fn error(kind: &str, message: &str) -> Value {
    json!({"error": {"kind": kind, "message": message}})
}
