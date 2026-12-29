//! Requests of another program, line by line: how the libraries for other languages use Wax.

use crate::is_agent;
use serde_json::{Map, Value};
use std::{
    io::{self, BufRead, Write},
    sync::{Arc, Mutex, mpsc::channel},
    thread::scope,
};
use wax::{
    Error, Id, Wax,
    json::{failure, object},
};

/// How many requests are worked on at the same time.
const AT_ONCE: usize = 8;

/// Answers one request. What only the user can decide or say, an agent cannot do in this way either.
pub fn answer(wax: &Wax, request: &str) -> String {
    if !is_agent() {
        return wax.call(request);
    }
    // What cannot be read is wrong for everybody.
    let Ok(mut what) = object(request) else { return wax.call(request) };
    if let Err(why) = is_for_agents(wax, &mut what) {
        return failure(&Error::Invalid(why)).to_string();
    }
    let is_sharing = what.get("do").is_some_and(|d| d == "sharing");
    let reply = wax.call(&Value::Object(what).to_string());
    if !is_sharing {
        return reply;
    }
    // It takes no more than this to read them.
    let mut reply: Value = serde_json::from_str(&reply).unwrap_or_default();
    if let Some(code) = reply.pointer_mut("/ok/sharing/code") {
        *code = Value::Null;
    }
    reply.to_string()
}

/// Why an agent may not ask for this, if it may not. Whatever it saves without saying who said it is not the user's.
fn is_for_agents(wax: &Wax, request: &mut Map<String, Value>) -> Result<(), &'static str> {
    let what = request.get("do").and_then(Value::as_str).unwrap_or("").to_owned();
    match &*what {
        "share" | "join_sharing" | "remove_device" | "stop_sharing" | "begin_team" | "join_team"
        | "leave_team" | "invitation" | "renew_team" | "share_with" => {
            Err("an agent runs this program, and only the user can decide with whom memories are shared")
        }
        "remember" if request.contains_key("team") => {
            Err("an agent runs this program, and only the user can decide what others get to see")
        }
        "correct" | "forget" if is_for_others(wax, request, what == "forget") => {
            Err("an agent runs this program, and only the user can change what belongs to a team")
        }
        "set_rule" => Err("an agent runs this program, and only the user can say what is a rule"),
        "next_note" | "save_note" => {
            Err("an agent runs this program, and only the user can decide who writes notes")
        }
        "remember" => {
            let all = request.get_mut("memories").and_then(Value::as_array_mut).into_iter().flatten();
            all.filter_map(Value::as_object_mut).try_for_each(not_the_user)
        }
        "correct" => not_the_user(request),
        "forget" | "recall" | "brief" | "rules" | "suggestions" | "get" | "history" | "list" | "spaces"
        | "stats" | "settle" | "check" | "sharing" | "sync" | "teams" | "shared_with" | "has_secrets"
        | "notes_wanted" | "pause" | "wait_for_pause" | "resume" => Ok(()),
        // It could have made up what the user says in there.
        "import_claude_code" | "import_codex" | "import_wax_1" => {
            Err("an agent runs this program, and only the user can bring in conversations")
        }
        // Something new is for the user until it says otherwise here. What there is not gets the usual answer.
        _ if wax::json::knows(&what) => Err("an agent runs this program, and only the user can ask for this"),
        _ => Ok(()),
    }
}

fn not_the_user(said: &mut Map<String, Value>) -> Result<(), &'static str> {
    match said.get("who") {
        None | Some(Value::Null) => {
            said.insert("who".into(), "agent".into());
            Ok(())
        }
        Some(who) if who == "user" => {
            Err("an agent runs this program, so it cannot be the user who says this")
        }
        Some(_) => Ok(()),
    }
}

/// Whether something that a request names by its `id` or in its `ids` is lost to others too if it goes.
fn is_for_others(wax: &Wax, request: &Map<String, Value>, goes: bool) -> bool {
    let many = request.get("ids").and_then(Value::as_array).into_iter().flatten();
    let mut ids = request.get("id").into_iter().chain(many).filter_map(|id| id.as_str()?.parse().ok());
    let is = |id: Id| -> wax::Result<bool> {
        let e = wax.get(id)?;
        Ok(e.is_some_and(|e| e.team.is_some()) || goes && wax.is_changed_by_others(id)?)
    };
    // What cannot be looked up now is not changed either.
    ids.any(|id| is(id).unwrap_or(true))
}

/// Answers each line of `lines` with one line. Requests with a `call` in them, which may be anything, are
/// answered as soon as they are done, with the same `call`, and the others one after the other.
pub fn serve(wax: &Wax, lines: impl BufRead, out: impl Write + Send) -> io::Result<()> {
    let out = Mutex::new(out);
    let say = |line: &str| -> io::Result<()> {
        let mut out = out.lock().unwrap_or_else(|e| e.into_inner());
        writeln!(out, "{line}")?;
        // The other side may wait for it before it goes on.
        out.flush()
    };
    let (give, take) = channel::<(Value, String)>();
    let take = Arc::new(Mutex::new(take));
    scope(|s| {
        for _ in 0..AT_ONCE {
            let (take, say) = (take.clone(), &say);
            s.spawn(move || {
                loop {
                    // Not in the condition of the loop, which would hold the lock until it is done.
                    let next = take.lock().unwrap_or_else(|e| e.into_inner()).recv();
                    let Ok((call, request)) = next else { return };
                    let reply = answer(wax, &request);
                    // If nobody listens any more, reading the next line ends it.
                    let _ = say(&format!("{{\"call\":{call},{}", &reply[1..]));
                }
            });
        }
        let give = give;
        for line in lines.split(b'\n') {
            let line = line?;
            if line.trim_ascii().is_empty() {
                continue;
            }
            let Ok(line) = str::from_utf8(&line) else {
                say(&failure(&Error::Invalid("the request is not UTF-8 text")).to_string())?;
                continue;
            };
            match object(line) {
                Ok(mut request) if request.contains_key("call") => {
                    let call = request.remove("call").unwrap_or_default();
                    let _ = give.send((call, Value::Object(request).to_string()));
                }
                _ => say(&answer(wax, line))?,
            }
        }
        Ok(())
    })
}
