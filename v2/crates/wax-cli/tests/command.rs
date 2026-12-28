//! The command as people and agents use it.

use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Write},
    path::Path,
    process::{Child, Command, Stdio},
    sync::mpsc::{Receiver, channel},
    time::Duration,
};

fn wax(store: &Path, args: &[&str]) -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
    c.arg("--store").arg(store).args(args).stdin(Stdio::null());
    c
}
/// What a command prints if it works, or its complaint if it does not.
fn run(mut c: Command) -> Result<String, String> {
    let done = c.output().unwrap();
    let text = |b: Vec<u8>| String::from_utf8(b).unwrap().replace("\r\n", "\n");
    if done.status.success() { Ok(text(done.stdout)) } else { Err(text(done.stderr)) }
}

#[test]
fn for_people() {
    let dir = tempfile::tempdir().unwrap();
    let store = dir.path().join("a.wax");
    let run = |args: &[&str]| run(wax(&store, args));
    assert!(run(&["list"]).unwrap_err().contains("there is no store in"));
    assert!(!store.exists());
    assert_eq!(run(&["remember", "The cat is called Miso.", "--space", "home"]).unwrap(), "m1\n");
    let mut c = wax(&store, &["remember", "--who", "agent"]);
    let mut c = c.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    c.stdin.take().unwrap().write_all("Rent is due\n\x1b[2Jon the first. \n".as_bytes()).unwrap();
    assert_eq!(c.wait_with_output().unwrap().stdout, b"m2\n");

    let list = run(&["list"]).unwrap();
    let lines: Vec<_> = list.lines().collect();
    assert!(
        lines[0].starts_with("m2 ") && lines[0].ends_with("agent    -: Rent is due [2Jon the first."),
        "{list}"
    );
    assert!(
        lines[1].starts_with("m1 ") && lines[1].ends_with("user     home: The cat is called Miso."),
        "{list}"
    );
    assert_eq!(run(&["list", "--before", "m2"]).unwrap().lines().collect::<Vec<_>>(), lines[1..]);

    let found = run(&["recall", "what is the name of the cat?", "--space", "home"]).unwrap();
    assert!(found.ends_with("[m1] User: The cat is called Miso.\n"), "{found}");
    assert_eq!(run(&["recall", "cat", "--until", "2001-01-01"]).unwrap(), "");
    assert!(run(&["recall", "cat", "--since", "yesterday"]).unwrap_err().contains("like 2026-12-28"));

    assert_eq!(run(&["correct", "[m1]", "The cat is called Tofu."]).unwrap(), "m3\n");
    let old = run(&["correct", "m1", "x"]).unwrap_err();
    assert_eq!(old, "wax: m1 was replaced by m3, which says: The cat is called Tofu.\n");
    let all = run(&["show", "3"]).unwrap();
    assert!(all.contains(", replaced since\nThe cat is called Miso.\n\nm3 "), "{all}");
    assert_eq!(
        run(&["forget", "m3"]).unwrap_err().lines().last().unwrap().split("] ").nth(1),
        Some("wax: nothing was erased")
    );
    assert_eq!(run(&["forget", "m3", "--yes"]).unwrap(), "Erased 2 memories.\n");
    for gone in ["m1", "m3", "m99", "m99999999999999999999"] {
        assert!(run(&["show", gone]).is_err(), "{gone}");
    }
    assert!(run(&["show", "the cat"]).unwrap_err().contains("a name looks like m12"));
    assert_eq!(run(&["spaces"]).unwrap(), "       1  (none)\n");
    assert!(run(&["stats"]).unwrap().contains("1 memory in 1 space\n0 not read yet\n"));
    assert_eq!(run(&["check"]).unwrap(), "Everything is as it should be.\n");
    assert!(run(&["import", "no/such/folder"]).unwrap_err().starts_with("wax: no/such/folder: "));
}

#[test]
fn for_programs() {
    let dir = tempfile::tempdir().unwrap();
    let one = run(wax(dir.path(), &["call", r#"{"do":"remember","memories":[{"text":"A."}]}"#])).unwrap();
    assert!(one.starts_with(r#"{"ok":{"ids":["#), "{one}");
    let mut c = wax(dir.path(), &["call"]);
    let mut c = c.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    let mut say = c.stdin.take().unwrap();
    let mut replies = BufReader::new(c.stdout.take().unwrap()).lines();
    // Each reply comes before the next request.
    for (request, kind) in
        [(r#"{"do":"stats"}"#, "ok"), ("nonsense", "error"), ("\n{\"do\":\"spaces\"}", "ok")]
    {
        writeln!(say, "{request}").unwrap();
        let reply: Value = serde_json::from_str(&replies.next().unwrap().unwrap()).unwrap();
        assert!(reply.get(kind).is_some(), "{request}: {reply}");
    }
    drop(say);
    assert!(c.wait().unwrap().success());
}

/// An agent that is connected to Wax.
struct Agent {
    server: Child,
    replies: Receiver<String>,
    id: u64,
}
impl Agent {
    fn new(store: &Path, folder: &Path) -> Self {
        let mut c = wax(store, &["mcp"]);
        c.current_dir(folder).env_remove("CLAUDE_PROJECT_DIR");
        let mut server = c.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        let lines = BufReader::new(server.stdout.take().unwrap()).lines();
        let (to, replies) = channel();
        std::thread::spawn(move || lines.map_while(Result::ok).try_for_each(|l| to.send(l)));
        Self { server, replies, id: 0 }
    }
    fn say(&mut self, line: &str) {
        writeln!(self.server.stdin.as_ref().unwrap(), "{line}").unwrap();
    }
    fn hear(&mut self) -> Value {
        serde_json::from_str(&self.replies.recv_timeout(Duration::from_secs(60)).unwrap()).unwrap()
    }
    fn ask(&mut self, method: &str, params: Value) -> Value {
        self.id += 1;
        let id = self.id;
        self.say(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string());
        let reply = self.hear();
        assert_eq!((&reply["jsonrpc"], &reply["id"]), (&"2.0".into(), &id.into()));
        reply
    }
    /// What a tool says, and whether it worked.
    fn call(&mut self, tool: &str, arguments: Value) -> (String, bool) {
        let r = self.ask("tools/call", json!({"name": tool, "arguments": arguments}));
        let r = &r["result"];
        (r["content"][0]["text"].as_str().unwrap().to_owned(), !r["isError"].as_bool().unwrap())
    }
}
impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.server.kill();
        let _ = self.server.wait();
    }
}

#[test]
fn for_agents() {
    let dir = tempfile::tempdir().unwrap();
    let store = dir.path().join("a.wax");
    let (boat, house) = (dir.path().join("boat"), dir.path().join("house"));
    std::fs::create_dir_all(boat.join(".git")).unwrap();
    std::fs::create_dir_all(boat.join("src")).unwrap();
    std::fs::create_dir_all(&house).unwrap();

    let mut a = Agent::new(&store, &boat.join("src"));
    let hello = json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}});
    let r = a.ask("initialize", hello);
    assert_eq!(r["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(r["result"]["serverInfo"]["name"], "wax");
    assert!(r["result"]["instructions"].as_str().unwrap().chars().count() < 2048);
    a.say(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#);
    assert_eq!(a.ask("ping", json!({}))["result"], json!({}));
    let tools = a.ask("tools/list", json!({}))["result"].clone();
    let names: Vec<_> =
        tools["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["recall", "remember", "correct", "forget"]);
    assert!(tools.get("resultType").is_none());

    let empty = a.call("recall", json!({"question": "What is the boat called?"}));
    assert_eq!(empty, ("Nothing was found.".into(), true));
    assert_eq!(
        a.call("remember", json!({"text": " The boat is called Seabird. "})),
        ("Saved as m1.".into(), true)
    );
    let everywhere = json!({"text": "The user wants short answers.", "project": "*"});
    assert_eq!(a.call("remember", everywhere).0, "Saved as m2.");
    let r = a.call("recall", json!({"question": "What is the boat called?"})).0;
    assert!(r.contains("\n[m1] Agent: The boat is called Seabird.\n"), "{r}");
    let r = a.call("recall", json!({"question": "What does the user want?"})).0;
    assert!(r.contains("[m2] Agent: The user wants short answers.\n"), "{r}");

    // Another agent at the same time, on something else.
    let mut b = Agent::new(&store, &house);
    let r = b.call("recall", json!({"question": "What is the boat called?"})).0;
    assert!(r.contains("[m2] ") && !r.contains("Seabird"), "{r}");
    let r = b
        .call(
            "recall",
            json!({"question": "What is the boat called?", "since": "2001-01-01", "until": "2001-01-01"}),
        )
        .0;
    assert!(
        r.starts_with("Nothing was found. Perhaps it was said on another day.")
            && r.contains("others: boat."),
        "{r}"
    );
    for project in ["*", "boat"] {
        let r = b.call("recall", json!({"question": "What is the boat called?", "project": project})).0;
        assert!(r.contains("[m1] Agent: The boat is called Seabird.\n"), "{r}");
    }

    let r = b.call("correct", json!({"memory": "m1", "text": "The boat is called Heron."}));
    assert_eq!(r, ("Saved as m3. m1 is no longer found. It said: The boat is called Seabird.".into(), true));
    let r = a.call("forget", json!({"memory": "m1", "words": "called Seabird"}));
    assert_eq!(r, ("m1 was replaced by m3, which says: The boat is called Heron.".into(), false));
    let r = a.call("forget", json!({"memory": "m2", "words": "boat is called Heron"}));
    assert!(!r.1 && r.0.starts_with("Nothing was erased. m2 does not have these words."), "{r:?}");
    let r = a.call("forget", json!({"memory": "m3", "words": "“Boat is called – heron…”"}));
    assert_eq!(r, ("Erased m3 and what it said before (1 older).".into(), true));
    let r = a.call("recall", json!({"question": "What is the boat called?", "project": "*"})).0;
    assert!(!r.contains("Heron") && !r.contains("Seabird"), "{r}");

    // Mistakes of an agent are told to it, and those of a program are errors.
    for (tool, arguments, why) in [
        ("recall", json!({}), "missing field `question`"),
        ("recall", json!({"question": "x", "since": "last week"}), "a day has to be written like 2026-12-28"),
        ("remember", json!({"text": "x", "who": "user"}), "unknown field `who`"),
        ("remember", json!({"text": "  "}), "there is no text to save"),
        ("correct", json!({"memory": "the boat", "text": "x"}), "is not the name of a memory"),
        ("forget", json!({"memory": "m2"}), "missing field `words`"),
        ("forget", json!({"memory": "m2", "words": ""}), "Nothing was erased"),
    ] {
        let (said, worked) = a.call(tool, arguments);
        assert!(!worked && said.contains(why), "{tool}: {said}");
    }
    assert_eq!(a.ask("tools/call", json!({"name": "fly"}))["error"]["code"], -32602);
    assert_eq!(a.ask("resources/list", json!({}))["error"]["code"], -32601);

    // It stops by itself once nobody is there.
    drop(a.server.stdin.take());
    assert!(a.server.wait().unwrap().success());
}

#[test]
fn for_agents_without_a_handshake() {
    let dir = tempfile::tempdir().unwrap();
    let mut a = Agent::new(&dir.path().join("a.wax"), dir.path());
    let meta = |version: &str| {
        json!({"_meta": {
            "io.modelcontextprotocol/protocolVersion": version,
            "io.modelcontextprotocol/clientCapabilities": {},
        }})
    };
    let now = meta("2026-07-28");
    let r = a.ask("server/discover", now.clone())["result"].clone();
    assert_eq!((&r["resultType"], &r["cacheScope"]), (&"complete".into(), &"public".into()));
    assert_eq!(r["supportedVersions"][0], "2026-07-28");
    assert_eq!(r["_meta"]["io.modelcontextprotocol/serverInfo"]["name"], "wax");
    let r = a.ask("tools/list", now.clone())["result"].clone();
    assert!(r["ttlMs"].is_u64() && r["tools"].is_array());
    let mut call = now.clone();
    (call["name"], call["arguments"]) = ("remember".into(), json!({"text": "The tide is high at noon."}));
    let r = a.ask("tools/call", call)["result"].clone();
    assert_eq!((&r["resultType"], &r["isError"]), (&"complete".into(), &false.into()));

    let r = a.ask("tools/list", meta("2031-01-01"))["error"].clone();
    assert_eq!((&r["code"], &r["data"]["requested"]), (&(-32022).into(), &"2031-01-01".into()));
    assert!(r["data"]["supported"].as_array().unwrap().contains(&"2026-07-28".into()));
    let half = json!({"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28"}});
    assert_eq!(a.ask("tools/list", half)["error"]["code"], -32602);
    assert_eq!(a.ask("server/discover", json!({}))["error"]["code"], -32602);
    assert_eq!(a.ask("ping", now)["error"]["code"], -32601);

    // What is not a request gets an answer only if it may be one.
    for (line, code) in [
        ("{", -32700),
        ("[]", -32600),
        ("7", -32600),
        (r#"{"id":1}"#, -32600),
        (r#"{"id":null,"method":"ping"}"#, -32600),
        (r#"{"id":4,"method":"ping","params":7}"#, -32600),
    ] {
        a.say(line);
        assert_eq!(a.hear()["error"]["code"], code, "{line}");
    }
    a.say(r#"{"method":"notifications/cancelled","params":{"requestId":1}}"#);
    a.say(r#"{"id":1,"result":{}}"#);
    a.say(r#"[{"id":"a","method":"ping"},{"method":"notifications/x"},{"id":"b","method":"ping"}]"#);
    let r = a.hear();
    assert_eq!((r.as_array().unwrap().len(), &r[1]["id"]), (2, &"b".into()));
}

#[test]
fn says_why_the_store_cannot_be_used() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("notes.txt"), "mine").unwrap();
    assert!(run(wax(dir.path(), &["list"])).unwrap_err().contains("is not a Wax store"));
    let mut a = Agent::new(dir.path(), dir.path());
    let (said, worked) = a.call("recall", json!({"question": "Is it there?"}));
    assert!(!worked && said.contains("is not a Wax store"), "{said}");
}
