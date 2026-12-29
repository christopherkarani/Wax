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

/// Answers one request. With whom the memories are shared is for the user to say, so an agent cannot change
/// that in this way either, or learn what it takes to read them. Nor can it change what others in a team rely on.
pub fn answer(wax: &Wax, request: &str) -> String {
    let what = if is_agent() { object(request).ok() } else { None };
    match what.as_ref().and_then(|r| r.get("do")?.as_str()) {
        Some(
            "share" | "join_sharing" | "remove_device" | "stop_sharing" | "begin_team" | "join_team"
            | "leave_team" | "invitation" | "renew_team" | "share_with",
        ) => failure(&Error::Invalid(
            "an agent runs this program, and only the user can decide with whom memories are shared",
        ))
        .to_string(),
        Some("correct" | "forget") if what.as_ref().is_some_and(|r| is_for_others(wax, r)) => {
            failure(&Error::Invalid(
                "an agent runs this program, and only the user can change what belongs to a team",
            ))
            .to_string()
        }
        Some("sharing") => {
            let mut reply: Value = serde_json::from_str(&wax.call(request)).unwrap_or_default();
            if let Some(code) = reply.pointer_mut("/ok/sharing/code") {
                *code = Value::Null;
            }
            reply.to_string()
        }
        _ => wax.call(request),
    }
}

/// Whether something that a request names by its `id` or in its `ids` is lost to others too if it goes.
fn is_for_others(wax: &Wax, request: &Map<String, Value>) -> bool {
    let many = request.get("ids").and_then(Value::as_array).into_iter().flatten();
    let ids = request.get("id").into_iter().chain(many).filter_map(|id| id.as_str()?.parse().ok());
    // What cannot be looked up now is not changed either.
    ids.into_iter().any(|id: Id| wax.get(id).map_or(true, |e| e.is_some_and(|e| e.team.is_some())))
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
