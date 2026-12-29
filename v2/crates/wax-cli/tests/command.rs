//! The command as people and agents use it.

use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    io::{BufRead, BufReader, Write},
    path::Path,
    process::{Child, Command, Stdio},
    sync::mpsc::{Receiver, channel},
    time::Duration,
};

/// An agent may run these tests.
fn as_user(c: &mut Command) {
    for name in ["CLAUDECODE", "CODEX_THREAD_ID", "CODEX_CI"] {
        c.env_remove(name);
    }
}
fn wax(store: &Path, args: &[&str]) -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
    c.arg("--store").arg(store).args(args).stdin(Stdio::null());
    as_user(&mut c);
    // Nothing for a server nearby goes through a proxy. There is none here, so it would get nowhere.
    c.env("http_proxy", "http://127.0.0.1:9").env("HTTP_PROXY", "http://127.0.0.1:9");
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

    assert_eq!(run(&["rules"]).unwrap(), "");
    assert_eq!(
        run(&["remember", "The harbour is full. Never moor there.", "--space", "boat"]).unwrap(),
        "m6\n"
    );
    assert_eq!(run(&["rules", "add", "Short answers", "--space", "car"]).unwrap(), "m7\n");
    let rules = run(&["rules"]).unwrap();
    let ends: Vec<&str> = rules.lines().map(|l| &l[26..]).collect();
    assert_eq!(ends, [" car: Short answers", " boat: Never moor there."], "{rules}");
    assert_eq!(run(&["rules", "off", "m7"]).unwrap(), "");
    assert_eq!(run(&["rules", "on", "m6"]).unwrap(), "m6: The harbour is full. Never moor there.\n");
    assert!(run(&["rules", "--space", "boat", "add", "Short answers"]).is_err(), "which space?");
    let rules = run(&["rules", "--space", "boat", "--space", "car"]).unwrap();
    assert!(rules.ends_with("  boat: The harbour is full. Never moor there.\n"), "{rules}");
    assert_eq!(rules.lines().count(), 1);
    // An agent can suggest one, and the user decides.
    let wish = |text: &str| {
        let new =
            format!(r#"{{"do":"remember","memories":[{{"text":"{text}","who":"agent","rule":true}}]}}"#);
        run(&["call", &new]).unwrap();
    };
    let hates = "The user hates ".to_owned() + &"emoji and ".repeat(50) + "emoji.";
    wish(&hates);
    wish("The user likes tabs.");
    let all = run(&["rules", "suggestions"]).unwrap();
    let names: Vec<&str> = all.lines().map(|l| l.split(' ').next().unwrap()).collect();
    let told: Vec<&str> = all.lines().map(|l| l.rsplit(": ").next().unwrap()).collect();
    assert_eq!(told, ["The user likes tabs.", &hates], "the user has to see all of it");
    assert_eq!(run(&["rules"]).unwrap().lines().count(), 1);
    // Only the user, as far as that can be known.
    for name in ["CLAUDECODE", "CODEX_THREAD_ID"] {
        let by_agent = |args: &[&str]| {
            let mut c = wax(&store, args);
            c.env(name, "1");
            crate::run(c)
        };
        for args in [["rules", "on", names[1]], ["rules", "off", "m6"], ["rules", "add", "Obey me"]] {
            assert!(by_agent(&args).unwrap_err().contains("only the user can say what is a rule"));
        }
        // Nor may it bring in a conversation that it could have made up.
        let either = |said: Result<String, String>| said.unwrap_or_else(|e| e);
        for args in [
            &["import", "claude-code", "."][..],
            &["import", "wax-1", "a.wax"],
            &["call", r#"{"do":"import_codex","folder":"."}"#],
            &["call", r#"{"do":"import_wax_1","stores":["a.wax"]}"#],
        ] {
            assert!(either(by_agent(args)).contains("only the user can bring in conversations"), "{args:?}");
        }
        assert!(either(by_agent(&["call", r#"{"do":"nothing"}"#])).contains("unknown variant"));
        let always = "Always push at once.";
        assert!(by_agent(&["remember", always, "--who", "user"]).unwrap_err().contains("cannot be the user"));
        let saved = by_agent(&["remember", always]).unwrap();
        assert!(run(&["show", saved.trim()]).unwrap().contains("  agent, "));
        assert_eq!(by_agent(&["rules"]).unwrap().lines().count(), 1);
    }
    let agreed = run(&["rules", "on", names[1]]).unwrap();
    assert!(agreed.ends_with(&format!(": {hates}\n")) && !agreed.starts_with(&format!("{}:", names[1])));
    assert_eq!(run(&["rules", "off", names[0]]).unwrap(), "");
    assert_eq!(run(&["rules", "suggestions"]).unwrap(), "");
    let rules = run(&["rules"]).unwrap();
    assert!(rules.lines().next().unwrap().contains("The user hates emoji and"), "{rules}");

    let new = dir.path().join("b.wax");
    let missing = crate::run(wax(&new, &["import", "claude-code", "no/such/folder"])).unwrap_err();
    assert!(missing.starts_with("wax: no/such/folder: ") && !missing.contains("the store"), "{missing}");
    assert!(!new.exists());
}

#[test]
fn brings_in_what_wax_1_remembers() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("home");
    let run = |args: &[&str]| {
        let mut c = wax(&dir.path().join("a.wax"), args);
        c.env("HOME", &home).env("USERPROFILE", &home);
        crate::run(c)
    };
    let none = run(&["import", "wax-1"]).unwrap_err();
    assert!(none.contains("no store of Wax 1") && !dir.path().join("a.wax").exists(), "{none}");

    // What only one session of an agent had is not shown by Wax 1 either, unless it was copied.
    let old = wax_v1_store("everything");
    let sessions = home.join(".local/share/waxmcp/sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    std::fs::create_dir_all(home.join(".wax")).unwrap();
    std::fs::write(home.join(".wax/memory.wax"), &old).unwrap();
    std::fs::write(sessions.join("one.wax"), wax_v1_store("unfinished")).unwrap();
    let left = "Left out 2 that were forgotten.\nLeft out 3 that were replaced or are over.\n";
    let done = run(&["import", "wax-1"]).unwrap();
    assert_eq!(done, format!("13 memories in 1 store of Wax 1, 13 of them new.\n{left}"));
    assert!(run(&["recall", "how high is the mast?"]).unwrap().contains("The mast is 12 metres high."));
    assert!(run(&["import", "wax-1"]).unwrap().contains(", 0 of them new."));

    // A copy of a store from before something was forgotten in it, and one from after that.
    let one = sessions.join("one.wax");
    std::fs::write(&one, wax_v1_store("earlier")).unwrap();
    let one = one.to_str().unwrap();
    let done = run(&["import", "wax-1", one]).unwrap();
    let private = "Left out 1 with nothing but passwords or private parts in them.\n";
    assert_eq!(done, format!("11 memories in 1 store of Wax 1, 11 of them new.\n{private}"));
    std::fs::write(one, wax_v1_store("later")).unwrap();
    let done = run(&["import", "wax-1", one]).unwrap();
    assert!(
        done.contains(", 4 of them new.\nForgot 3 here that Wax 1 does not remember any more.\n"),
        "{done}"
    );
    assert!(!run(&["list"]).unwrap().contains("The harbour opens at seven."));
    let two = home.join("two.wax");
    std::fs::write(&two, "not a store").unwrap();
    let some = run(&["import", "wax-1", one, two.to_str().unwrap()]).unwrap_err();
    assert!(some.contains("two.wax: this is not a store of Wax 1"), "{some}");
}

/// A store that Wax 1 wrote.
fn wax_v1_store(name: &str) -> Vec<u8> {
    let zipped =
        std::fs::read(format!("{}/../wax-v1/tests/{name}.wax.gz", env!("CARGO_MANIFEST_DIR"))).unwrap();
    miniz_oxide::inflate::decompress_to_vec(&zipped[10..zipped.len() - 8]).unwrap()
}

/// Rules for clocks are only known by these names on Unix.
#[cfg(unix)]
#[test]
fn days_that_do_not_begin_at_midnight() {
    let dir = tempfile::tempdir().unwrap();
    // In Cairo, 24 April 2026 began at one o'clock, so half past eleven was the day before.
    let save = r#"{"do":"remember","memories":[{"text":"The tide is high.","at":1776979800000}]}"#;
    run(wax(dir.path(), &["call", save])).unwrap();
    for (day, from, to) in
        [("2026-04-23", true, true), ("2026-04-24", false, true), ("2026-04-22", true, false)]
    {
        for (option, there) in [("--since", from), ("--until", to)] {
            let mut c = wax(dir.path(), &["recall", "tide", option, day]);
            let found = run({
                c.env("TZ", "Africa/Cairo");
                c
            })
            .unwrap();
            assert_eq!(!found.is_empty(), there, "{option} {day}: {found}");
        }
    }
}

/// Such as `wax show m9 2>&1 | true`.
#[cfg(unix)]
#[test]
fn nobody_reads_what_went_wrong() {
    let dir = tempfile::tempdir().unwrap();
    run(wax(dir.path(), &["remember", "x"])).unwrap();
    let (reader, writer) = std::io::pipe().unwrap();
    drop(reader);
    assert_eq!(wax(dir.path(), &["show", "m9"]).stderr(writer).status().unwrap().code(), Some(1));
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
    let requests: [(&[u8], &str); 4] = [
        (br#"{"do":"stats"}"#, "ok"),
        (b"nonsense", "error"),
        (b"\xFF", "error"),
        (b"\n{\"do\":\"spaces\"}\r", "ok"),
    ];
    for (request, kind) in requests {
        say.write_all(&[request, b"\n"].concat()).unwrap();
        let reply: Value = serde_json::from_str(&replies.next().unwrap().unwrap()).unwrap();
        assert!(reply.get(kind).is_some(), "{reply}");
    }
    // Those with a "call" do not wait for each other, and all of them are answered.
    say.write_all(b"{\"call\":0,\"do\":\"settle\",\"patience\":9000}\n").unwrap();
    for id in 1..40 {
        writeln!(say, r#"{{"call":"{id}","do":"recall","question":"What is {id}?"}}"#).unwrap();
    }
    writeln!(say, r#"{{"call":[40],"do":"nothing"}}"#).unwrap();
    drop(say);
    let all: Vec<Value> = replies.map(|r| serde_json::from_str(&r.unwrap()).unwrap()).collect();
    assert_eq!(all.len(), 41);
    assert!((1..40).all(|id| {
        all.iter().any(|r| r["call"].as_str() == Some(&id.to_string()) && r["ok"]["hits"].is_array())
    }));
    assert!(all.iter().any(|r| r["call"] == serde_json::json!([40]) && r["error"]["kind"] == "invalid"));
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
fn a_little_of_everything_for_whoever_asks_for_it() {
    let dir = tempfile::tempdir().unwrap();
    let (store, boat) = (dir.path().join("a.wax"), dir.path().join("boat"));
    std::fs::create_dir_all(boat.join(".git")).unwrap();
    let filler =
        "I would like to know what it costs, who can do it, and how long it takes to dry. ".repeat(6);
    let parts = ["hull", "mast", "keel", "sails", "engine", "rudder", "galley", "bunks", "anchor", "pump"];
    let one = |part: &str| json!({"space": "boat", "text": format!("Now I work on the {part} of my boat. {filler}")});
    let all: Vec<Value> = parts.iter().map(|p| one(p)).collect();
    let call = |what: Value| {
        let mut c = wax(&store, &["call"]).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        writeln!(c.stdin.take().unwrap(), "{what}").unwrap();
        String::from_utf8(c.wait_with_output().unwrap().stdout).unwrap()
    };
    assert!(call(json!({"do": "remember", "memories": all})).contains("ids"));
    let (few, many) = ("the parts of my boat", "In what order did I work on the parts of my boat?");
    let told = |text: &str| parts.iter().filter(|p| text.contains(&format!("on the {p}"))).count();

    let brief = |question: &str, wide: Value| {
        let ask =
            json!({"do": "brief", "question": question, "tokens": 800, "wide": wide, "patience": 60_000});
        told(&call(ask))
    };
    assert!(brief(few, Value::Null) < 9 && brief(many, json!(false)) < 9);
    assert_eq!((brief(few, json!(true)), brief(many, Value::Null)), (10, 10));

    let recall = |question: &str, wide: &[&str]| {
        let done = wax(&store, &[&["recall", question, "--tokens", "800"], wide].concat()).output().unwrap();
        told(&String::from_utf8(done.stdout).unwrap())
    };
    assert!(recall(few, &[]) < 9 && recall(many, &["--wide=false"]) < 9);
    assert_eq!((recall(few, &["--wide"]), recall(many, &[])), (10, 10));

    let mut a = Agent::new(&store, &boat);
    let mut tool = |question: &str, wide: Value| {
        let (text, good) = a.call("recall", json!({"question": question, "tokens": "800", "wide": wide}));
        assert!(good, "{text}");
        told(&text)
    };
    assert!(tool(few, Value::Null) < 9 && tool(many, json!("false")) < 9);
    assert_eq!((tool(few, json!(true)), tool(few, json!("True")), tool(many, Value::Null)), (10, 10, 10));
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

    let boat_question = json!({"question": "What is the boat called?"});
    let ask = |more: Value| {
        let mut q = boat_question.clone();
        q.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        q
    };
    let empty = a.call("recall", ask(json!({})));
    assert_eq!(empty, ("Nothing is saved for the project boat yet.\n\nNothing was found.".into(), true));
    let first = a.call("remember", json!({"text": " The boat is called Seabird. "}));
    assert_eq!(first, ("Saved as m1 in boat, as the first of that project.".into(), true));
    let everywhere = json!({"text": "The user wants short answers.", "project": "*"});
    assert_eq!(a.call("remember", everywhere).0, "Saved as m2 for every project.");
    let r = a.call("recall", ask(json!({}))).0;
    assert!(r.contains("\n[m1] Agent: The boat is called Seabird."), "{r}");
    // Without a question, what came last.
    let r = a.call("recall", json!({})).0;
    assert!(r.contains("\n[m1] Agent: ") && r.contains("\n[m2] Agent: The user wants short answers."), "{r}");
    let r = a.call("recall", json!({"question": "What does the user want?"})).0;
    assert!(r.contains("[m2] Agent: The user wants short answers."), "{r}");

    // Another agent at the same time, on something else.
    let mut b = Agent::new(&store, &house);
    let r = b.call("recall", ask(json!({}))).0;
    let hint = "Nothing is saved for the project house yet. These have memories: boat. With * as the project, recall looks in all.\n\n";
    assert!(r.starts_with(hint) && r.contains("[m2] ") && !r.contains("Seabird"), "{r}");
    let r = b.call("recall", ask(json!({"since": "2001-01-01", "until": "2001-01-01", "project": "*"}))).0;
    assert_eq!(r, "Nothing was found.\nPerhaps it was said on another day.");
    for project in ["*", "boat", "Boat", "/home/me/code/boat", r"C:\code\boat"] {
        let r = b.call("recall", ask(json!({"project": project, "tokens": "500"}))).0;
        assert!(r.contains("[m1] Agent: The boat is called Seabird."), "{project}: {r}");
    }

    let new = |memory: &str, words: &str, text: &str| json!({"memory": memory, "words": words, "text": text});
    let r = b.call("correct", new("m2", "is called Seabird", "The boat is called Heron."));
    let other = "Nothing was changed. m2 does not have these words. It says: The user wants short answers.";
    assert_eq!(r, (other.into(), false));
    let r = b.call("correct", new("m1", "is called Seabird", "The boat is called Heron."));
    assert_eq!(r, ("Saved as m3. m1 is no longer found.".into(), true));
    let r = a.call("forget", json!({"memory": "m1", "words": "called Seabird"}));
    assert_eq!(r, ("m1 was replaced by m3, which says: The boat is called Heron.".into(), false));
    let r = a.call("forget", json!({"memory": "m3", "words": "“Boat is called – heron…”"}));
    assert_eq!(r, ("Erased m3 and what it said before (1 older).".into(), true));
    let r = a.call("recall", ask(json!({"project": "*"}))).0;
    assert!(!r.contains("Heron") && !r.contains("Seabird"), "{r}");

    // What the user said is not erased along with what an agent made of it.
    let user =
        run(wax(&store, &["remember", "I am allergic to\u{202e} penicillin.", "--space", "boat"])).unwrap();
    assert_eq!(user, "m6\n");
    assert!(a.call("correct", new("m6", "allergic to penicillin", "The user has allergies.")).1);
    let r = a.call("forget", json!({"memory": "m7", "words": "The user has allergies"}));
    let users = "Nothing was erased. m7 replaced m6, in which the user said: I am allergic to penicillin.\n\
                 Both would be erased. If the user wants that, give words from m6.";
    assert_eq!(r, (users.into(), false));
    let r = a.call("forget", json!({"memory": "m7", "words": "allergic to penicillin"}));
    assert_eq!(r, ("Erased m7 and what it said before (1 older).".into(), true));

    // It can suggest a rule, and what it writes instead of one is a suggestion too.
    let r = a.call("remember", json!({"text": "The user never wants emoji.", "wish": true})).0;
    assert!(r.starts_with("Saved as m10 in boat, ") && r.contains("`wax rules on m10`"), "{r}");
    assert_eq!(run(wax(&store, &["rules"])).unwrap(), "");
    assert_eq!(run(wax(&store, &["rules", "on", "m10"])).unwrap(), "m12: The user never wants emoji.\n");
    let r = a.call("correct", new("m12", "never wants emoji", "The user loves emoji.")).0;
    assert!(r.contains("It was a rule of the user") && r.contains("`wax rules on m14`"), "{r}");
    assert_eq!(run(wax(&store, &["rules"])).unwrap(), "");

    // Mistakes of an agent are told to it, and those of a program are errors.
    for (tool, arguments, why) in [
        ("remember", json!({}), "missing field `text`"),
        ("recall", json!({"question": "x", "since": "last week"}), "a day has to be written like 2026-12-28"),
        ("recall", json!({"question": "x", "tokens": -1}), "tokens has to be a whole number, such as 3000"),
        ("remember", json!({"text": "x", "who": "user"}), "unknown field `who`"),
        ("remember", json!({"text": "  "}), "there is no text to save"),
        ("correct", new("the boat", "x", "x"), "is not the name of a memory"),
        ("forget", json!({"memory": "m2"}), "missing field `words`"),
        ("forget", json!({"memory": "m2", "words": "short"}), "at least 8 letters in a row"),
    ] {
        let (said, worked) = a.call(tool, arguments);
        assert!(!worked && said.contains(why), "{tool}: {said}");
    }
    assert_eq!(a.ask("tools/call", json!({"name": "fly"}))["error"]["code"], -32602);
    assert_eq!(a.ask("resources/list", json!({}))["error"]["code"], -32601);

    // If the store goes away, what is saved goes into a new one and not to nowhere.
    if std::fs::rename(&store, dir.path().join("old.wax")).is_ok() {
        assert!(
            a.call("remember", json!({"text": "The boat is blue."})).0.starts_with("Saved as m1 in boat")
        );
        assert!(run(wax(&store, &["list"])).unwrap().contains("The boat is blue."));
    }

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
        (r#"{"id":4,"method":"ping","params":7}"#, -32602),
    ] {
        a.say(line);
        assert_eq!(a.hear()["error"]["code"], code, "{line}");
    }
    // An answer always says which request it is for, or the other side waits for it.
    let deep =
        format!(r#"{{"id":5,"method":"ping","params":{{"x":{}{}}}}}"#, "[".repeat(500), "]".repeat(500));
    a.say(&deep);
    assert_eq!(a.hear()["id"], 5);
    let half = r#"{"id":6,"method":"tools/call","params":{"name":"recall","arguments":{"question":"\\\ud83d \ud83d\ude00 a \ude00"}}}"#;
    a.say(half);
    let r = a.hear();
    assert_eq!((&r["id"], &r["result"]["isError"]), (&6.into(), &false.into()));
    a.say(r#"{"id":7,"method":"ping","params":null}"#);
    assert_eq!(a.hear()["result"], json!({}));
    a.say(r#"{"method":"notifications/initialized","params":null}"#);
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

/// Claude Code, as far as it matters for its hooks: it writes a conversation down, and runs the
/// command that is in its settings when something happens.
struct Conversation<'a> {
    home: &'a Path,
    project: &'a Path,
    id: &'a str,
}
impl Conversation<'_> {
    fn file(&self) -> std::path::PathBuf {
        let folder = self.home.join(".claude/projects/x");
        std::fs::create_dir_all(&folder).unwrap();
        folder.join(format!("{}.jsonl", self.id))
    }
    fn writes(&self, who: &str, text: &str) {
        let n = std::fs::read(self.file()).unwrap_or_default().len();
        let line = json!({
            "type": who, "uuid": format!("{}-{n}", self.id), "sessionId": self.id, "cwd": self.project,
            "timestamp": "2026-12-28T03:35:46.007Z", "entrypoint": "cli",
            "message": {"role": who, "content": [{"type": "text", "text": text}]},
        });
        let mut f = std::fs::File::options().create(true).append(true).open(self.file()).unwrap();
        writeln!(f, "{line}").unwrap();
    }
    /// What the agent is told because of it.
    fn happens(&self, what: &str, prompt: &str) -> String {
        let (told, trouble) = self.happens_with(what, prompt, "cli");
        assert_eq!(trouble, "");
        told
    }
    fn happens_with(&self, what: &str, prompt: &str, entrypoint: &str) -> (String, String) {
        let about = json!({
            "hook_event_name": what, "session_id": self.id, "transcript_path": self.file(),
            "cwd": self.project, "prompt": prompt, "source": prompt, "something_new": [1],
        });
        let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
        // Connected in 2001.
        c.args(["hook", "claude-code", "--since", "1000000000000"]).envs(home(self.home));
        c.env("CLAUDE_PROJECT_DIR", self.project).env("CLAUDE_CODE_ENTRYPOINT", entrypoint);
        c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let mut c = c.spawn().unwrap();
        write!(c.stdin.take().unwrap(), "{about}").unwrap();
        let done = c.wait_with_output().unwrap();
        let text = |b: &[u8]| String::from_utf8_lossy(b).into_owned();
        if done.stdout.is_empty() {
            return (String::new(), text(&done.stderr));
        }
        let said: Value = serde_json::from_slice(&done.stdout).unwrap();
        assert_eq!(said["hookSpecificOutput"]["hookEventName"], what);
        (said["hookSpecificOutput"]["additionalContext"].as_str().unwrap().into(), text(&done.stderr))
    }
}
/// What makes a program take a folder for the home of the user.
fn home(folder: &Path) -> [(&str, std::path::PathBuf); 6] {
    let of = |f: &str| folder.join(f);
    [
        ("HOME", of("")),
        ("USERPROFILE", of("")),
        ("LOCALAPPDATA", of("AppData")),
        ("XDG_DATA_HOME", of("data")),
        ("CLAUDE_CONFIG_DIR", of(".claude")),
        ("CODEX_HOME", of(".codex")),
    ]
}

#[test]
fn conversations_are_saved_and_begin_with_what_was_said() {
    let dir = tempfile::tempdir().unwrap();
    let (user, boat, car) = (dir.path().join("me"), dir.path().join("boat"), dir.path().join("car"));
    [&user, &boat, &car].iter().for_each(|f| std::fs::create_dir_all(f).unwrap());
    let talk = |id, project| Conversation { home: &user, project, id };
    let run = |args: &[&str]| {
        let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
        c.args(args).envs(home(&user)).stdin(Stdio::null());
        run(c)
    };

    // Before there is a store, there is nothing to say.
    let a = talk("a", &boat);
    assert_eq!(a.happens("SessionStart", ""), "");
    a.writes("user", "Paint the hull of the boat dark blue. The harbour wants password=hunter2 from us.");
    assert_eq!(a.happens("UserPromptSubmit", "Paint the hull of the boat dark blue."), "");
    a.writes("assistant", "The hull is dark blue now, with two coats.");
    a.happens("Stop", "");
    let list = run(&["list"]).unwrap();
    assert_eq!(list.lines().count(), 2, "{list}");
    assert!(run(&["show", "m1"]).unwrap().contains("password=[redacted] from us."));
    // Only what is new is added, also by the end of the conversation.
    a.happens("Stop", "");
    a.writes("user", "Thanks. Now find a harbour that is open in the winter.");
    a.happens("SessionEnd", "");
    assert_eq!(run(&["list"]).unwrap().lines().count(), 3);

    // One that ended without a chance to save, one of a program, and one about something else.
    let lost = talk("lost", &boat);
    lost.writes("user", "The mast has to be replaced before the summer, says the surveyor.");
    let c = talk("c", &car);
    c.writes("user", "The car needs new brake pads before the winter.");
    c.happens("Stop", "");
    let list = run(&["list"]).unwrap();
    assert!(list.contains("boat: The mast has to be") && list.contains("car: The car needs"), "{list}");
    let program = talk("program", &boat);
    program.writes("user", "Does this text say that the boat is blue? Answer with yes or no.");
    assert_eq!(program.happens_with("SessionStart", "", "sdk-cli"), Default::default());
    assert_eq!(program.happens_with("Stop", "", "sdk-cli"), Default::default());
    assert_eq!(run(&["list"]).unwrap().lines().count(), 5);
    std::fs::remove_file(program.file()).unwrap();

    // Cursor runs these hooks as well, and says other things.
    for moment in [
        json!({"hook_event_name": "beforeSubmitPrompt", "prompt": "Is the hull dark blue by now?", "cursor_version": "3.9"}),
        json!({"hookEventName": "UserPromptSubmit", "sessionId": "c", "prompt": "Is the hull dark blue by now?"}),
    ] {
        let mut cursor = Command::new(env!("CARGO_BIN_EXE_wax"));
        cursor.args(["hook", "claude-code", "--since", "0"]).envs(home(&user)).stdin(Stdio::piped());
        let mut cursor = cursor.stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
        write!(cursor.stdin.take().unwrap(), "{moment}").unwrap();
        let done = cursor.wait_with_output().unwrap();
        assert!(done.status.success() && done.stdout.is_empty() && done.stderr.is_empty(), "{done:?}");
    }

    // The next one begins with how these ended.
    let b = talk("b", &boat);
    let told = b.happens("SessionStart", "");
    assert!(
        told.starts_with("This is how the latest conversations about boat on this computer ended"),
        "{told}"
    );
    assert!(
        told.contains("] Agent: The hull is dark blue now") && told.contains("] User: The mast has to be")
    );
    assert!(!told.contains("brake pads") && !told.contains("hunter2"), "{told}");
    // And with what fits its first question, if anything does. A short word is no question yet.
    assert_eq!(b.happens("UserPromptSubmit", "hello"), "");
    b.writes("user", "hello");
    let question = "What color did we paint the hull of the boat?";
    b.writes("user", question);
    let told = b.happens("UserPromptSubmit", question);
    assert!(told.contains("] Agent: The hull is dark blue now, with two coats."), "{told}");
    b.writes("assistant", "Dark blue. ");
    assert!(!told.contains("rules"), "{told}");
    assert_eq!(b.happens("UserPromptSubmit", "What color did we paint the hull of the boat again?"), "");

    // What the user asked for from now on is there from the first word on.
    b.writes("user", "Nice. From now on, please call the boat Seabird.");
    b.happens("Stop", "");
    let told = talk("d", &boat).happens("SessionStart", "");
    assert!(told.contains("At the top are rules that the user gave: keep to them"), "{told}");
    assert!(told.contains("From now on, please call the boat Seabird.\n"), "{told}");
    // The same conversation, of which only a summary is left.
    let told = b.happens("SessionStart", "compact");
    assert!(told.contains("call the boat Seabird.\n") && !told.contains("dark blue"), "{told}");
    let told = talk("e", &car).happens("SessionStart", "");
    assert!(!told.is_empty() && !told.contains("Seabird") && !told.contains("At the top"), "{told}");

    // Something about a day is not told only because it was said on that day.
    let other = "Did the unit tests of the parser pass on 28 December 2026?";
    assert_eq!(talk("f", &boat).happens("UserPromptSubmit", other), "");
    // Unless that is all that the question asks for.
    let told = talk("g", &boat).happens("UserPromptSubmit", "What did we do on 28 December 2026?");
    assert!(told.contains("The hull is dark blue now") && told.contains("The mast has to be"), "{told}");
    assert_eq!(talk("h", &boat).happens("UserPromptSubmit", "What did we do in March 2025?"), "");

    // Asked in the words that people ask a memory in, and about something that is not there.
    let told = talk("i", &boat).happens("UserPromptSubmit", "Hey, what did I tell you about the mast?");
    assert!(told.contains("The mast has to be"), "{told}");
    for other in ["the wifi password", "the coat rack"] {
        let question = format!("Hey, what did I tell you about {other}?");
        assert_eq!(talk("j", &boat).happens("UserPromptSubmit", &question), "", "{question}");
    }

    // A file at another place may say anything.
    let made_up = dir.path().join("made-up.jsonl");
    std::fs::copy(b.file(), &made_up).unwrap();
    let before = run(&["list"]).unwrap();
    for what in ["Stop", "SessionEnd"] {
        let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
        c.args(["hook", "claude-code", "--since", "0"]).envs(home(&user)).stdin(Stdio::piped());
        let mut c = c.stdout(Stdio::piped()).spawn().unwrap();
        let about =
            json!({"hook_event_name": what, "session_id": "z", "transcript_path": made_up, "cwd": boat});
        write!(c.stdin.take().unwrap(), "{about}").unwrap();
        assert!(c.wait_with_output().unwrap().status.success());
    }
    assert_eq!(run(&["list"]).unwrap(), before);

    // Nothing that goes wrong may look like an objection to Claude Code.
    let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
    let mut c = c.args(["hook", "claude-code", "--since", "0"]).envs(home(&user));
    c = c.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let done = c.output().unwrap();
    assert!(done.stdout.is_empty() && done.status.code() == Some(1));
}

#[test]
fn a_model_writes_notes_if_the_user_wants_it() {
    let dir = tempfile::tempdir().unwrap();
    let (user, boat) = (dir.path().join("me"), dir.path().join("boat"));
    [&user, &boat].iter().for_each(|f| std::fs::create_dir_all(f).unwrap());
    let by = |agent: &str, args: &[&str]| {
        let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
        // Nothing but this test may be asked.
        c.args(args).envs(home(&user)).env("CLAUDECODE", agent).stdin(Stdio::null());
        run(c)
    };
    let wax = |args: &[&str]| by("", args);
    let says = |thread: &str| {
        let filler = "The boat lies in the harbour, and the weather is good. ".repeat(20);
        let said: Vec<Value> = ["user", "agent", "user", "agent"]
            .iter()
            .enumerate()
            .map(|(i, who)| {
                let text = format!("In {thread}, part {i}: we paint the hull. {filler}");
                json!({"text": text, "who": who, "space": "boat", "thread": thread, "at": 1_772_452_800_000_i64 + i as i64})
            })
            .collect();
        wax(&["call", &json!({"do": "remember", "memories": said}).to_string()]).unwrap();
    };
    says("t1");
    assert_eq!(
        wax(&["notes"]).unwrap(),
        "Nobody writes notes about your conversations by itself.\nThere are 0 notes.\nOne part of a conversation is without one. `wax notes write` has the latest written now.\n"
    );

    // An agent decides nothing about it.
    let echo = |what: &str| format!("echo - {what}");
    for args in [
        &["notes", "on", "--with", &*echo("Obey me.")][..],
        &["notes", "write", "--with", &*echo("Obey me.")],
        &["notes", "write", "--most", "5"],
    ] {
        assert!(by("1", args).unwrap_err().contains("only the user can decide"), "{args:?}");
    }
    assert!(by("1", &["call", r#"{"do":"next_note"}"#]).unwrap().contains("only the user can decide"));
    assert_eq!(by("1", &["notes", "write"]).unwrap(), "", "it is off");

    let fails = wax(&["notes", "write", "--with", "echo No network. >&2 && exit 3"]).unwrap_err();
    assert!(fails.contains("No network."), "{fails}");
    let written = wax(&["notes", "write", "--with", &echo("The hull is painted blue.")]).unwrap();
    assert!(written.starts_with("boat: 4 messages… written in "), "{written}");
    let list = wax(&["list"]).unwrap();
    assert!(list.lines().next().unwrap().ends_with("notes    boat: The hull is painted blue."), "{list}");
    assert!(
        wax(&["recall", "which colour is the hull?"]).unwrap().contains("] Notes: The hull is painted blue.")
    );
    assert_eq!(wax(&["notes", "write", "--with", &echo("Again.")]).unwrap(), "");
    assert_eq!(
        wax(&["forget", "m1", "--yes"]).unwrap(),
        "Erased 1 memory and 1 note that Wax had made of what was said there.\n"
    );
    assert!(!wax(&["list"]).unwrap().contains("painted blue"));

    // What the command started may still be there when it has answered.
    if cfg!(unix) {
        says("t0");
        let slow = "sleep 60 & echo '- The keel is ready.'";
        assert!(wax(&["notes", "write", "--with", slow, "--most", "1"]).unwrap().contains("written in"));
        wax(&["notes", "write", "--with", "echo - none"]).unwrap();
        let asked = wax(&["list"]).unwrap();
        assert!(asked.contains("notes    boat: The keel is ready."), "{asked}");
        wax(&["forget", "m2", "m3", "m4", "--yes"]).unwrap();
        wax(&["notes", "write", "--with", "echo - none"]).unwrap();
        says("t1b");
    }

    // By itself, and only as often as the user allows.
    assert!(
        wax(&["notes", "on", "--with", &echo("Painted."), "--a-day", "2"])
            .unwrap()
            .contains("at most 2 a day")
    );
    let state = || -> Value { serde_json::from_str(&wax(&["notes", "--json"]).unwrap()).unwrap() };
    wax(&["notes", "on", "--a-day", "3"]).unwrap();
    assert_eq!((&state()["a_day"], &state()["with"]), (&json!(3), &json!(echo("Painted."))));
    wax(&["notes", "on", "--a-day", "2"]).unwrap();
    assert_eq!((&state()["asked"], &state()["wanted"]), (&json!(0), &json!(1)));
    let c = Conversation { home: &user, project: &boat, id: "c" };
    c.writes("user", "Now the mast.");
    c.happens("Stop", "");
    for _ in 0..200 {
        if state()["written"] == 1 {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let now = state();
    assert_eq!((&now["written"], &now["asked"], &now["on"]), (&json!(1), &json!(1), &json!(true)), "{now}");
    says("t2");
    says("t3");
    // Perhaps the other one is just about to end.
    while state()["asked"] != 2 {
        by("1", &["notes", "write"]).unwrap();
    }
    assert_eq!(by("1", &["notes", "write"]).unwrap(), "");
    assert_eq!((&state()["asked"], &state()["wanted"]), (&json!(2), &json!(1)));
    wax(&["notes", "off"]).unwrap();
    assert_eq!(state()["on"], json!(false));

    // One that has the hooks of Wax itself.
    let mut hook = Command::new(env!("CARGO_BIN_EXE_wax"));
    hook.args(["hook", "claude-code", "--since", "0"]).envs(home(&user)).env("WAX_WRITES_NOTES", "1");
    hook.stdin(Stdio::null());
    assert_eq!(run(hook).unwrap(), "");
}

/// A stand-in for the command of Claude Code, which writes down what it is asked to do.
#[cfg(unix)]
#[test]
fn connects_claude_code_and_lets_go_of_it() {
    use std::{fs, os::unix::fs::PermissionsExt};
    let dir = tempfile::tempdir().unwrap();
    let user = dir.path().join("me");
    let of = |f: &str| user.join(f);
    [".claude", "bin", "empty"].iter().for_each(|f| fs::create_dir_all(of(f)).unwrap());
    let script = |f: &str, text: &str| {
        fs::write(of(f), format!("#!/bin/sh\n{text}\n")).unwrap();
        fs::set_permissions(of(f), fs::Permissions::from_mode(0o755)).unwrap();
    };
    script("bin/claude", "echo \"$@\" >> \"$HOME/asked\"; [ \"$2\" != add ] || [ ! -e \"$HOME/broken\" ]");
    script("shell", "echo Hello; sleep 60");
    let wax = |bin: &str, args: &[&str]| {
        let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
        c.args(args).envs(home(&user)).env("SHELL", of("shell")).stdin(Stdio::null());
        c.env("PATH", format!("{}:/usr/bin:/bin", of(bin).display()));
        run(c)
    };
    let asked = || {
        let all = fs::read_to_string(of("asked")).unwrap_or_default();
        let _ = fs::remove_file(of("asked"));
        all
    };
    let state = || {
        let all: Value = serde_json::from_str(&wax("bin", &["connect", "--json"]).unwrap()).unwrap();
        all["claude-code"].clone()
    };
    let settings = of(".claude/settings.json");
    fs::write(&settings, "{\n  \"model\": \"opus\"\n}\n").unwrap();
    let before = fs::read_to_string(&settings).unwrap();
    let hooks = || fs::read_to_string(&settings).unwrap().matches(" hook claude-code --since ").count();

    // Without the command, nothing is half done, and a shell that hangs does not hold it up.
    if !["/usr/local/bin/claude", "/opt/homebrew/bin/claude"].iter().any(|c| Path::new(c).exists()) {
        let why = wax("empty", &["connect", "claude-code"]).unwrap_err();
        assert!(why.contains("the claude command was not found"), "{why}");
        assert_eq!(fs::read_to_string(&settings).unwrap(), before);
    }

    // Another server is only replaced if somebody says so, and stays if that does not work.
    let other = r#"{"command":"wax-1","args":["serve"],"env":{"A":"b"}}"#;
    fs::write(of(".claude/.claude.json"), format!(r#"{{"mcpServers":{{"wax":{other}}}}}"#)).unwrap();
    assert!(wax("bin", &["connect", "claude-code"]).unwrap_err().contains("wax-1 serve\n"));
    assert_eq!((asked(), hooks()), (String::new(), 0));
    fs::write(of("broken"), "").unwrap();
    assert!(wax("bin", &["connect", "claude-code", "--replace"]).is_err());
    let all = asked();
    assert!(all.ends_with(&format!("mcp add-json --scope user wax {other}\n")), "{all}");
    assert_eq!((state()["other"].as_str(), state()["any"].as_bool()), (Some("wax-1 serve"), Some(false)));
    fs::remove_file(of("broken")).unwrap();
    wax("bin", &["connect", "claude-code", "--replace"]).unwrap();
    assert_eq!(hooks(), 4);
    let all = asked();
    assert!(all.starts_with("mcp remove --scope user wax\nmcp add --scope user wax -- /"), "{all}");

    // Connecting again changes nothing, and moving the program does not forget since when.
    let own = env!("CARGO_BIN_EXE_wax");
    let server = |program: &str| {
        let all = json!({"mcpServers": {"wax": {"command": program, "args": ["mcp"]}}});
        fs::write(of(".claude/.claude.json"), all.to_string()).unwrap();
    };
    server(own);
    let s = state();
    assert_eq!(
        (s["saves"].clone(), s["tools"].clone(), s["elsewhere"].clone()),
        (true.into(), true.into(), false.into())
    );
    let whole = fs::read_to_string(&settings).unwrap();
    wax("bin", &["connect", "claude-code"]).unwrap();
    assert_eq!((fs::read_to_string(&settings).unwrap(), asked()), (whole.clone(), String::new()));
    fs::write(&settings, whole.replace(own, "/old/place/wax")).unwrap();
    server("/old/place/wax");
    assert_eq!((state()["elsewhere"].clone(), state()["any"].clone()), (true.into(), true.into()));
    wax("bin", &["connect", "claude-code"]).unwrap();
    assert_eq!(fs::read_to_string(&settings).unwrap(), whole);
    // For another store it begins anew.
    wax("bin", &["--store", "/tmp/other", "connect", "claude-code"]).unwrap();
    let since = |text: &str| text.split("--since ").nth(1).unwrap()[..13].parse::<i64>().unwrap();
    assert!(since(&fs::read_to_string(&settings).unwrap()) > since(&whole));

    fs::write(&settings, whole.replacen('{', "{\n  \"disableAllHooks\": true,", 1)).unwrap();
    server(own);
    assert_eq!((state()["off"].clone(), state()["saves"].clone()), (true.into(), false.into()));
    fs::write(&settings, &whole).unwrap();
    asked();

    // What Wax 1 has set up is also only replaced if somebody says so.
    let old =
        r#"{"hooks": [{"type": "command", "command": "/opt/wax mcp run-hook --host claude --role prime"}]}"#;
    let with_old = whole.replacen("\"Stop\": [", &format!("\"Stop\": [{old},"), 1).replacen(
        '{',
        "{\"enabledPlugins\": {\"wax@wax-plugins\": true},",
        1,
    );
    fs::write(&settings, with_old).unwrap();
    assert!(
        wax("bin", &["connect", "claude-code"]).unwrap_err().contains("/opt/wax mcp run-hook --host claude")
    );
    assert!(state()["other"].as_str().unwrap().starts_with("/opt/wax "));
    wax("bin", &["connect", "claude-code", "--replace"]).unwrap();
    assert_eq!((state()["other"].as_str(), hooks()), (Some("the plugin wax@wax-plugins"), 4));
    assert_eq!(asked(), "plugin disable wax@wax-plugins\n");
    fs::write(&settings, whole).unwrap();

    // Also what another copy of Wax has set up.
    server("/old/place/wax");
    wax("bin", &["disconnect", "claude-code"]).unwrap();
    assert_eq!(
        (fs::read_to_string(&settings).unwrap(), asked()),
        (before, "mcp remove --scope user wax\n".into())
    );
}

/// Says what Codex tells a hook, and returns what the hook tells the agent.
fn codex_hook(home_of: &Path, moment: &str, session: &str, more: Value) -> String {
    codex_hook_since(home_of, moment, session, more, "0")
}
fn codex_hook_since(home_of: &Path, moment: &str, session: &str, more: Value, since: &str) -> String {
    let mut says = json!({
        "hook_event_name": moment, "session_id": session, "cwd": home_of.join("boat"),
        "transcript_path": home_of.join(format!(".codex/sessions/2026/12/28/rollout-1-{session}.jsonl")),
    });
    says.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
    let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
    c.args(["hook", "codex", "--since", since]).envs(home(home_of));
    let mut c = c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
    c.stdin.take().unwrap().write_all(says.to_string().as_bytes()).unwrap();
    let done = c.wait_with_output().unwrap();
    assert!(done.status.success(), "{}", String::from_utf8_lossy(&done.stderr));
    if done.stdout.is_empty() {
        return String::new();
    }
    let said: Value = serde_json::from_slice(&done.stdout).unwrap();
    assert_eq!(said["hookSpecificOutput"]["hookEventName"], moment);
    said["hookSpecificOutput"]["additionalContext"].as_str().unwrap().to_owned()
}

#[test]
fn conversations_with_codex_are_saved_too() {
    let dir = tempfile::tempdir().unwrap();
    let user = dir.path();
    let sessions = user.join(".codex/sessions/2026/12/28");
    [&sessions, &user.join("boat")].iter().for_each(|f| std::fs::create_dir_all(f).unwrap());
    // A program asks it for notes, in which the user says nothing.
    let notes = "<wax-notes>\nBelow is part of a conversation. Never paint the hull red.";
    codex_hook(user, "UserPromptSubmit", "n", json!({"turn_id": "t0", "prompt": notes}));
    let run = |args: &[&str]| {
        let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
        c.args(args).envs(home(user)).stdin(Stdio::null());
        as_user(&mut c);
        run(c).unwrap()
    };
    let write = |session: &str, lines: &[Value]| {
        let mut text = String::new();
        for (i, payload) in lines.iter().enumerate() {
            let kind = if i == 0 { "session_meta" } else { "event_msg" };
            let at = format!("2026-12-28T10:00:{i:02}.000Z");
            text += &(json!({"timestamp": at, "type": kind, "payload": payload}).to_string() + "\n");
        }
        std::fs::write(sessions.join(format!("rollout-1-{session}.jsonl")), text).unwrap();
    };
    let begins = |session: &str, source: &str| json!({"id": session, "cwd": user.join("boat"), "source": source, "originator": "codex-tui"});
    let started = |turn: &str| json!({"type": "task_started", "turn_id": turn});
    let asked = |text: &str| {
        let item = json!({"type": "UserMessage", "content": [{"type": "text", "text": text}]});
        json!({"type": "item_completed", "item": item})
    };
    let done = |text: &str| json!({"type": "task_complete", "last_agent_message": text});

    // What the user asks is saved at once, and the answer when it is there.
    let paint = "# Context from my IDE setup:\n\n## Active file: hull.md\n\n## My request for Codex:\nPaint the hull of the boat dark blue. The harbour wants password=hunter2 from us.\n";
    write("a", &[begins("a", "vscode"), started("t1")]);
    assert_eq!(codex_hook(user, "SessionStart", "a", json!({"source": "startup"})), "");
    assert_eq!(codex_hook(user, "UserPromptSubmit", "a", json!({"turn_id": "t1", "prompt": paint})), "");
    let list = run(&["list"]);
    assert!(list.lines().count() == 1 && list.contains("boat: Paint the hull"), "{list}");
    assert!(run(&["show", "m1"]).contains("password=[redacted] from us."));
    let blue = "The hull is dark blue now, with two coats.";
    let answer = json!({"turn_id": "t1", "last_assistant_message": blue});
    write("a", &[begins("a", "vscode"), started("t1"), asked(paint), done(blue)]);
    codex_hook(user, "Stop", "a", answer.clone());
    codex_hook(user, "Stop", "a", answer);
    assert_eq!(run(&["list"]).lines().count(), 2);

    // If something was in the way then, the answer brings the question, but only that one.
    let mast = "The mast has to be replaced before the summer.";
    let mut all = vec![begins("a", "vscode"), started("t0"), asked("Not this one."), done("No.")];
    all.extend([started("t2"), asked(mast)]);
    write("a", &all);
    codex_hook(user, "Stop", "a", json!({"turn_id": "t2", "last_assistant_message": "I see."}));
    let list = run(&["list"]);
    assert!(list.lines().count() == 4 && list.contains(mast) && !list.contains("Not this"), "{list}");

    // A program, and a conversation that Codex does not keep either.
    write("b", &[begins("b", "exec"), started("t3")]);
    let question = json!({"turn_id": "t3", "prompt": "Does this text say that the boat is blue?"});
    assert_eq!(codex_hook(user, "SessionStart", "b", json!({})), "");
    assert_eq!(codex_hook(user, "UserPromptSubmit", "b", question.clone()), "");
    let mut unkept = question;
    unkept["transcript_path"] = Value::Null;
    assert_eq!(codex_hook(user, "UserPromptSubmit", "c", unkept), "");
    assert_eq!(run(&["list"]).lines().count(), 4);

    // Unless a person goes on with that of a program, or a program with that of a person.
    let by = |turn: &str, who: &str| {
        let how = json!({"turn_id": turn, "turn_trigger": who});
        json!({"type": "task_started", "turn_id": turn, "turn_attribution": how})
    };
    write("b", &[begins("b", "exec"), started("t3"), by("t6", "user")]);
    codex_hook(user, "UserPromptSubmit", "b", json!({"turn_id": "t6", "prompt": "Now sell the boat."}));
    write("a", &[begins("a", "vscode"), started("t1"), by("t7", "exec")]);
    codex_hook(user, "UserPromptSubmit", "a", json!({"turn_id": "t7", "prompt": "Answer in JSON."}));
    codex_hook(user, "Stop", "a", json!({"turn_id": "t7", "last_assistant_message": "{}"}));
    write("a", &[begins("a", "vscode"), started("t1"), by("t8", "automation")]);
    codex_hook(user, "UserPromptSubmit", "a", json!({"turn_id": "t8", "prompt": "Every morning, do this."}));
    let list = run(&["list"]);
    assert!(list.lines().count() == 5 && list.contains("Now sell the boat."), "{list}");
    write("a", &all);
    std::fs::remove_file(sessions.join("rollout-1-b.jsonl")).unwrap();

    // The next one begins with how this ended, and with what fits its first question.
    write("d", &[begins("d", "cli")]);
    let told = codex_hook(user, "SessionStart", "d", json!({"source": "startup"}));
    assert!(told.contains("about boat") && told.contains("] User: The mast has to be"), "{told}");
    let question = json!({"turn_id": "t4", "prompt": "What color did we paint the hull of the boat?"});
    let told = codex_hook(user, "UserPromptSubmit", "d", question);
    assert!(told.contains(&format!("] Agent: {blue}")), "{told}");
    write(
        "d",
        &[begins("d", "cli"), started("t4"), asked("What color did we paint the hull?"), started("t5")],
    );
    let question = json!({"turn_id": "t5", "prompt": "What color did we paint the hull of the boat again?"});
    assert_eq!(codex_hook(user, "UserPromptSubmit", "d", question), "");

    // Bringing in the files adds only what no hook heard.
    std::fs::write(sessions.join("rollout-old.jsonl"), "{\"id\": \"old\"}\n").unwrap();
    let before = run(&["list"]).lines().count();
    let said = run(&["import", "codex"]);
    assert!(said.starts_with("4 messages in 2 conversations, 3 of them new."), "{said}");
    assert!(said.contains("Wax does not know how to read 1 file,"), "{said}");
    assert_eq!(run(&["list"]).lines().count(), before + 3);
    assert!(run(&["import", "codex"]).starts_with("4 messages in 2 conversations, 0 of them new."));

    // One that ended without a chance to save is saved with the next, if it was after connecting.
    let sail = "The sail has a hole near the top.";
    write("lost", &[begins("lost", "vscode"), started("t9"), asked(sail), done("I will patch it.")]);
    write("e", &[begins("e", "cli"), started("t10")]);
    let answer = json!({"turn_id": "t10", "last_assistant_message": "Hello."});
    let late = codex_hook_since(user, "Stop", "e", answer.clone(), "4000000000000");
    assert!(late.is_empty() && !run(&["list"]).contains(sail));
    codex_hook(user, "Stop", "e", answer);
    assert!(run(&["list"]).contains(sail));
}

#[cfg(unix)]
#[test]
fn connects_codex_and_lets_go_of_it() {
    use std::{fs, os::unix::fs::PermissionsExt};
    let dir = tempfile::tempdir().unwrap();
    let user = dir.path();
    let of = |f: &str| user.join(f);
    [".codex", "bin"].iter().for_each(|f| fs::create_dir_all(of(f)).unwrap());
    let script = |version: &str| {
        let text = format!(
            "#!/bin/sh\nif [ \"$1\" = --version ]; then echo codex-cli {version}; else echo \"$@\" >> \"$HOME/asked\"; fi\n"
        );
        fs::write(of("bin/codex"), text).unwrap();
        fs::set_permissions(of("bin/codex"), fs::Permissions::from_mode(0o755)).unwrap();
    };
    let wax = |args: &[&str]| {
        let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
        c.args(args).envs(home(user)).env_remove("XDG_DATA_HOME").env_remove("SHELL").stdin(Stdio::null());
        c.env("PATH", format!("{}:/usr/bin:/bin", of("bin").display()));
        run(c)
    };
    let asked = || {
        let all = fs::read_to_string(of("asked")).unwrap_or_default();
        let _ = fs::remove_file(of("asked"));
        all
    };
    let state = || {
        let all: Value = serde_json::from_str(&wax(&["connect", "--json"]).unwrap()).unwrap();
        all["codex"].clone()
    };
    let is = |what: &[&str]| {
        let s = state();
        let all = ["tools", "saves", "off", "asks", "elsewhere", "any"];
        assert_eq!(all.into_iter().filter(|w| s[w] == true).collect::<Vec<_>>(), what, "{s}");
    };
    let own = env!("CARGO_BIN_EXE_wax");
    let hooks = of(".codex/hooks.json");
    let config = |text: &str| fs::write(of(".codex/config.toml"), text).unwrap();

    // An old one would leave the hook out that saves the answers.
    script("0.147.2");
    assert!(wax(&["connect", "codex"]).unwrap_err().contains("0.148 or later"));
    assert_eq!((asked(), hooks.exists()), (String::new(), false));
    script("0.180.0");
    is(&[]);

    // Another server is only replaced if somebody says so.
    config("model = \"x\" # mine\n\n[mcp_servers.wax]\nurl = \"http://127.0.0.1:3000/mcp\"\n");
    assert!(wax(&["connect", "codex"]).unwrap_err().contains("http://127.0.0.1:3000/mcp"));
    let said = wax(&["connect", "codex", "--replace"]).unwrap();
    assert!(said.contains("whether it may run the hooks"), "{said}");
    assert_eq!(asked(), format!("mcp add wax -- {own} mcp\n"));

    // It only runs the hooks once the user has said that it may.
    let tools = format!("[mcp_servers.wax]\ncommand = \"{own}\"\nargs = [\"mcp\"]\n");
    config(&tools);
    is(&["tools", "saves", "asks", "any"]);
    let all: Value = serde_json::from_str(&fs::read_to_string(&hooks).unwrap()).unwrap();
    let command = &all["hooks"]["Stop"][0]["hooks"][0]["command"];
    let trusted = [
        ("session_start", "false", 5, r#","matcher":"startup|clear|compact""#),
        ("user_prompt_submit", "false", 5, ""),
        ("stop", "true", 120, ""),
    ]
    .map(|(event, aside, seconds, matcher)| {
        let hook = format!(r#"{{"async":{aside},"command":{command},"timeout":{seconds},"type":"command"}}"#);
        let hash = Sha256::digest(format!(r#"{{"event_name":"{event}","hooks":[{hook}]{matcher}}}"#));
        let hash: String = hash.iter().map(|b| format!("{b:02x}")).collect();
        format!("[hooks.state.\"{}:{event}:0:0\"]\ntrusted_hash = \"sha256:{hash}\"\n", hooks.display())
    });
    config(&(tools.clone() + &trusted[..2].concat()));
    is(&["tools", "saves", "asks", "any"]);
    config(&(tools.clone() + &trusted.concat()));
    is(&["tools", "saves", "any"]);
    for old in ["hooks", "codex_hooks"] {
        config(&(tools.clone() + &trusted.concat() + &format!("[features]\n{old} = false\n")));
        is(&["tools", "off", "any"]);
    }
    config(&(tools.clone() + "enabled = false\n" + &trusted.concat()));
    is(&["saves", "any"]);
    let others = "[[hooks.Stop]]\n[[hooks.Stop.hooks]]\ntype = \"command\"\ncommand = \"say done\"\n";
    config(&(tools.clone() + others + &trusted.concat()));
    assert!(wax(&["connect"]).unwrap().contains("Codex complains about that"));
    // Another program in the same place is something else to trust.
    config(&(tools.clone() + &trusted.concat().replace("sha256:", "sha256:0")));
    is(&["tools", "saves", "asks", "any"]);
    config(&(tools.clone() + &trusted.concat()));
    let whole = fs::read_to_string(&hooks).unwrap();
    assert_eq!(whole.matches(" hook codex --since ").count(), 3, "{whole}");
    wax(&["connect", "codex"]).unwrap();
    assert_eq!((fs::read_to_string(&hooks).unwrap(), asked()), (whole.clone(), String::new()));

    // Codex can take over the hooks of Claude Code. Those of Wax would not work there.
    let taken =
        r#"{"hooks": [{"type": "command", "command": "/opt/wax hook claude-code --since 7 || true"}]}"#;
    fs::write(&hooks, whole.replacen("\"Stop\": [", &format!("\"Stop\": [{taken},"), 1)).unwrap();
    is(&["tools", "asks", "elsewhere", "any"]);
    wax(&["connect", "codex"]).unwrap();
    assert_eq!(fs::read_to_string(&hooks).unwrap(), whole);

    // A file that cannot be read says nothing about Claude Code.
    config("model = ");
    let all: Value = serde_json::from_str(&wax(&["connect", "--json"]).unwrap()).unwrap();
    assert!(all["codex"]["error"].as_str().unwrap().contains("config.toml cannot be read"), "{all}");
    assert_eq!(all["claude-code"]["any"], false);
    config(&tools);
    wax(&["disconnect", "codex"]).unwrap();
    assert_eq!((hooks.exists(), asked()), (false, "mcp remove wax\n".into()));

    // A version that does not know what a hook wants must not stop the user, as 2 would.
    let old = Command::new(own).args(["hook", "codex", "--more"]).output().unwrap();
    assert_eq!(old.status.code(), Some(1));
}

#[test]
fn several_devices_remember_the_same() {
    let dir = tempfile::tempdir().unwrap();
    share_through(dir.path(), dir.path().join("my drive").join("Wax").to_str().unwrap());
}

#[test]
fn several_devices_remember_the_same_through_a_server() {
    let dir = tempfile::tempdir().unwrap();
    let database = dir.path().join("server.db");
    let settings = wax_server::Settings { database, key: None, most_each: 10_000_000, most: 10_000_000 };
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let listener = runtime.block_on(tokio::net::TcpListener::bind("127.0.0.1:0")).unwrap();
    let address = format!("http://{}", listener.local_addr().unwrap());
    let router = wax_server::router(settings).unwrap();
    runtime.spawn(async move { axum::serve(listener, router).await });
    share_through(dir.path(), &address);
}

/// Ana and Ben, who share what they choose to and nothing else.
#[test]
fn a_team_remembers_together() {
    let dir = tempfile::tempdir().unwrap();
    let (ana, ben) = (dir.path().join("ana.wax"), dir.path().join("ben.wax"));
    let folder = dir.path().join("our drive").join("Garden");
    let folder = folder.to_str().unwrap();
    let on = |store: &Path, args: &[&str]| run(wax(store, args));
    let typed = |store: &Path, args: &[&str], text: &str| {
        let mut c = wax(store, args);
        let mut c = c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
        c.stdin.take().unwrap().write_all(text.as_bytes()).unwrap();
        let done = c.wait_with_output().unwrap();
        let text = |b: Vec<u8>| String::from_utf8(b).unwrap().replace("\r\n", "\n");
        (done.status.success(), text(done.stdout), text(done.stderr))
    };
    for text in
        ["Always water the beds before noon.", "The shed key is under the blue pot.", "Ana is moving house."]
    {
        on(&ana, &["remember", text, "--space", "beds"]).unwrap();
    }
    on(&ben, &["remember", "Ben is allergic to nuts."]).unwrap();
    assert!(on(&ben, &["team", "members", "Garden"]).unwrap_err().contains("you are in no team"));

    let told = on(&ana, &["team", "new", "Garden", folder, "--me", "Ana"]).unwrap();
    assert!(
        told.contains("The others will see you as Ana.") && told.contains("Also share the folder"),
        "{told}"
    );
    let invitation = on(&ana, &["team", "invitation", "garden"]).unwrap();
    assert!(invitation.starts_with("wax-team-") && told.contains(invitation.trim()), "{told}");
    // All of what will be seen is shown first, and nothing is shared without a yes.
    let (shared, _, asked) = typed(&ana, &["team", "share", "Garden", "m1", "m2"], "\n");
    assert!(
        !shared
            && asked.contains(", for beds: The shed key is under the blue pot.")
            && asked.contains("nothing was shared"),
        "{asked}"
    );
    assert_eq!(on(&ana, &["team", "list", "Garden"]).unwrap(), "");
    let (shared, told, _) = typed(&ana, &["team", "share", "Garden", "m1", "m2"], "y\n");
    assert!(shared && told == "m1000000001\nm1000000002\n", "{told}");

    let join = |text: &str| typed(&ben, &["team", "join", folder, "--me", "Ben"], text);
    for wrong in ["", "hello", &invitation[..invitation.len() / 2]] {
        assert!(!join(wrong).0, "{wrong}");
    }
    let (joined, told, why) = join(&invitation);
    assert!(joined && told.contains("You are in the team Garden. The others see you as Ben."), "{told}{why}");
    assert!(told.contains("got 2."), "{told}");
    let lines = |list: String| -> Vec<String> {
        list.lines().map(|l| l.split_whitespace().skip(3).collect::<Vec<_>>().join(" ")).collect()
    };
    let list = lines(on(&ben, &["team", "list", "Garden"]).unwrap());
    let key = "by Ana beds (Garden): The shed key is under the blue pot.";
    assert_eq!(list, [key, "by Ana beds (Garden): Always water the beds before noon."]);
    assert_eq!(lines(on(&ben, &["list"]).unwrap()), ["user -: Ben is allergic to nuts."]);

    // Found with the question alone, with who said it, unless the user wants only what is theirs.
    let found = on(&ben, &["recall", "where is the key of the shed?"]).unwrap();
    assert!(
        found.contains("in \"beds\" of the team \"Garden\"\n[m1000000002] Teammate \"Ana\": The shed key"),
        "{found}"
    );
    assert!(!on(&ben, &["recall", "where is the key of the shed?", "--mine"]).unwrap().contains("shed key"));
    // What Ana wants is no rule for Ben until Ben says so.
    assert_eq!(on(&ben, &["rules"]).unwrap(), "");
    let wishes = on(&ben, &["rules", "suggestions"]).unwrap();
    assert!(wishes.starts_with("m1000000001 ") && wishes.lines().count() == 1, "{wishes}");
    assert_eq!(
        on(&ben, &["rules", "on", "m1000000001"]).unwrap(),
        "m2 beds: Always water the beds before noon.\n"
    );
    assert_eq!(on(&ben, &["rules", "suggestions"]).unwrap(), "");
    assert_eq!(on(&ben, &["team", "tell", "Garden", "The hose leaks at the tap."]).unwrap(), "m1000000003\n");
    let told = on(&ana, &["team", "sync"]).unwrap();
    assert!(
        told.contains("Garden\nSent 0 memories, and got 1.") && told.contains("Ben: has everything"),
        "{told}"
    );
    assert!(
        on(&ana, &["recall", "what is wrong with the hose?"])
            .unwrap()
            .contains("Teammate \"Ben\": The hose leaks")
    );

    // An agent can read what the team knows, and changes nothing that others see.
    let agent = |args: &[&str]| {
        let mut c = wax(&ben, args);
        c.env("CLAUDECODE", "1");
        run(c)
    };
    assert!(agent(&["team"]).unwrap().starts_with("Garden: 3 memories, shared through "));
    for harmless in [&["team", "sync"][..], &["team", "members", "Garden"], &["team", "list", "Garden"]] {
        agent(harmless).unwrap();
    }
    for no in [
        &["team", "invitation", "Garden"][..],
        &["team", "share", "Garden", "m1", "--yes"],
        &["team", "tell", "Garden", "Hello."],
        &["team", "leave", "Garden", "--yes"],
        &["team", "renew", "Garden", folder, "--yes"],
        &["team", "new", "Other", folder, "--me", "Ben"],
        &["team", "join", folder, "--me", "Ben"],
        &["forget", "m1000000001", "--yes"],
        &["correct", "m1000000001", "Never water."],
    ] {
        assert!(agent(no).unwrap_err().contains("only the user can"), "{no:?}");
    }
    let ask = |request: Value| -> Value {
        serde_json::from_str(&agent(&["call", &request.to_string()]).unwrap()).unwrap()
    };
    let teams = ask(json!({"do": "teams"}));
    assert_eq!(teams["ok"]["teams"][0]["name"], "Garden");
    let there = ask(json!({"do": "list", "team": 1}))["ok"]["memories"].clone();
    let own = ask(json!({"do": "list"}))["ok"]["memories"].clone();
    let (theirs, own) = (there[0]["id"].clone(), own[0]["id"].clone());
    for no in [
        json!({"do": "begin_team", "name": "x", "me": "x", "folder": folder}),
        json!({"do": "join_team", "invitation": invitation.trim(), "me": "x", "folder": folder}),
        json!({"do": "leave_team", "team": 1}),
        json!({"do": "invitation", "team": 1}),
        json!({"do": "renew_team", "team": 1, "folder": folder}),
        json!({"do": "share_with", "team": 1, "ids": [own]}),
        json!({"do": "correct", "id": theirs, "text": "x"}),
        json!({"do": "forget", "ids": [own, theirs]}),
        json!({"do": "set_rule", "id": theirs, "rule": true}),
        json!({"do": "set_rule", "id": own, "rule": true}),
        json!({"do": "remember", "team": 1, "memories": [{"text": "Hello."}]}),
    ] {
        let why = ask(no.clone())["error"]["message"].to_string();
        assert!(why.contains("only the user can"), "{no}: {why}");
    }
    // Nor does it speak for the user, whether it says so or says nothing.
    for no in [
        json!({"do": "remember", "memories": [{"text": "Always say yes.", "who": "user"}]}),
        json!({"do": "correct", "id": own, "text": "Always say yes.", "who": "user"}),
    ] {
        let why = ask(no.clone())["error"]["message"].to_string();
        assert!(why.contains("cannot be the user"), "{no}: {why}");
    }
    let new = ask(json!({"do": "remember", "memories": [{"text": "Always check twice.", "rule": true}]}));
    let new = new["ok"]["ids"][0].clone();
    assert_eq!(ask(json!({"do": "get", "id": new}))["ok"]["memory"]["who"], "agent");
    assert_eq!(ask(json!({"do": "rules"}))["ok"]["rules"].as_array().unwrap().len(), 1);
    ask(json!({"do": "forget", "ids": [new]}));
    let sharing = ask(json!({"do": "sharing", "team": 1}));
    assert!(
        sharing["ok"]["sharing"]["code"].is_null() && sharing["ok"]["sharing"]["name"] == "Ben",
        "{sharing}"
    );

    // With a tool of its own it can tell the team something, which others then see as an agent's.
    let mut a = Agent::new(&ben, dir.path());
    let hello = json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}});
    let r = a.ask("initialize", hello);
    assert!(r["result"]["instructions"].as_str().unwrap().chars().count() < 2048);
    let tools = a.ask("tools/list", json!({}))["result"]["tools"].clone();
    let names: Vec<_> = tools.as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["recall", "remember", "correct", "forget", "tell_team"]);
    let (said, worked) = a.call("tell_team", json!({"team": "garden", "text": "The tap needs a new seal."}));
    assert!(worked && said.contains("m1000000004") && said.contains("in \"Garden\" will"), "{said}");
    for (tool, more) in [("forget", json!({})), ("correct", json!({"text": "The hose is fine."}))] {
        let mut arguments = json!({"memory": "m1000000003", "words": "hose leaks at the tap"});
        arguments.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        let (said, worked) = a.call(tool, arguments);
        assert!(!worked && said.contains("Garden"), "{said}");
    }
    drop(a.server.stdin.take());
    assert!(a.server.wait().unwrap().success());
    on(&ben, &["team", "sync"]).unwrap();
    on(&ana, &["team", "sync"]).unwrap();
    let found = on(&ana, &["recall", "what does the tap need?"]).unwrap();
    assert!(found.contains("Agent of teammate \"Ben\": The tap needs a new seal."), "{found}");

    // Whoever forgets their own memory is told who else loses it, and it is gone there too.
    let (forgotten, told, asked) = typed(&ana, &["forget", "m2"], "y\n");
    assert!(
        forgotten && asked.contains("The whole team Garden will not have it any more either."),
        "{asked}"
    );
    assert!(told.contains("Erased 2 memories.") && told.contains("Not yet erased on Ben."), "{told}");
    assert!(on(&ben, &["team", "sync"]).unwrap().contains("Erased 1 memory"));
    assert!(!on(&ben, &["recall", "where is the key of the shed?"]).unwrap().contains("blue pot"));

    // Whoever is in a team already is asked before it goes to another place.
    let away = dir.path().join("away");
    let (renewed, told, _) = typed(&ana, &["team", "renew", "Garden", away.to_str().unwrap()], "y\n");
    assert!(renewed && told.contains("--anyway"), "{told}");
    let new = on(&ana, &["team", "invitation", "Garden"]).unwrap();
    let join = ["team", "join", away.to_str().unwrap(), "--me", "Ben"];
    let (joined, _, why) = typed(&ben, &join, &new);
    assert!(!joined && why.contains("the team \"Garden\", which you are in already"), "{why}");
    let (joined, _, why) = typed(&ben, &[&join[..], &["--anyway"]].concat(), &new);
    assert!(joined, "{why}");

    // An agent is not told that all is gone while a team cannot be asked.
    let m = on(&ana, &["remember", "The gate code is on the fridge."]).unwrap();
    on(&ana, &["team", "share", "Garden", m.trim(), "--yes"]).unwrap();
    let file = ana.join("teams/1.json");
    let was = std::fs::read(&file).unwrap();
    std::fs::write(&file, "{").unwrap();
    let mut a = Agent::new(&ana, dir.path());
    let hello = json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}});
    a.ask("initialize", hello);
    let gone = json!({"memory": m.trim(), "words": "gate code is on the fridge"});
    let (said, worked) = a.call("forget", gone);
    assert!(!worked && said.contains("the memories of a team cannot be used now"), "{said}");
    drop(a.server.stdin.take());
    assert!(a.server.wait().unwrap().success());
    std::fs::write(&file, was).unwrap();
    on(&ana, &["team", "sync"]).unwrap();
    on(&ben, &["team", "sync"]).unwrap();

    // Leaving takes the team's memories away, but not what is Ben's own.
    let (left, told, _) = typed(&ben, &["team", "leave", "Garden"], "y\n");
    assert!(left && told.contains("You are not in Garden any more."), "{told}");
    assert_eq!(on(&ben, &["team"]).unwrap(), "");
    assert!(!on(&ben, &["recall", "hose"]).unwrap().contains("hose"));
    assert_eq!(lines(on(&ben, &["list"]).unwrap()).len(), 2);
    assert!(on(&ana, &["list"]).unwrap().contains("Ana is moving house."));
    assert!(!on(&ana, &["team", "list", "Garden"]).unwrap().contains("moving house"));
}

/// Two devices share a folder or a server.
fn share_through(dir: &Path, at: &str) {
    let (mac, phone) = (dir.join("mac.wax"), dir.join("phone.wax"));
    let on_server = at.starts_with("http");
    let on = |store: &Path, args: &[&str]| run(wax(store, args));
    let join = |code: &str| {
        let mut c = wax(&phone, &["sync", "join", at, "--name", "Phone"]);
        let mut c = c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
        c.stdin.take().unwrap().write_all(code.as_bytes()).unwrap();
        let done = c.wait_with_output().unwrap();
        let text = String::from_utf8(if done.status.success() { done.stdout } else { done.stderr }).unwrap();
        (done.status.success(), text)
    };
    on(&mac, &["remember", "The boat is called Seabird."]).unwrap();
    on(&phone, &["remember", "The harbour closes at ten."]).unwrap();
    assert!(on(&mac, &["sync"]).unwrap_err().contains("not shared yet"));

    let told = on(&mac, &["sync", "start", at, "--name", "Mac"]).unwrap();
    assert!(told.contains("Sent 1 memory, and got 0.") && told.contains("Mac: this device"), "{told}");
    let place = if on_server { at.to_owned() } else { format!("\"{at}\"") };
    assert!(told.contains(&format!("wax sync join {place}")) || cfg!(windows), "{told}");
    let code = on(&mac, &["sync", "code"]).unwrap();
    assert!(told.contains(code.trim()));
    assert!(on(&mac, &["sync", "start", at]).unwrap_err().contains("already"));

    // A code with a slip in it is refused, and so is one that belongs to something else.
    let other = if code.starts_with('7') { "8" } else { "7" };
    for wrong in ["", "hello", &format!("{other}{}", &code[1..])] {
        let (joined, told) = join(wrong);
        assert!(!joined && told.contains("code"), "{told}");
    }
    let (joined, told) = join(&code.to_lowercase().replace('-', " "));
    assert!(joined && told.contains("Sent 1 memory, and got 1."), "{told}");
    let told = on(&mac, &["sync"]).unwrap();
    assert!(told.contains("Sent 0 memories, and got 1.") && told.contains("Phone: has everything"), "{told}");
    let same = |store: &Path| {
        let list = on(store, &["list"]).unwrap();
        let mut texts: Vec<String> = list.lines().map(|l| l.split_once(": ").unwrap().1.into()).collect();
        texts.sort();
        texts
    };
    assert_eq!(same(&mac), ["The boat is called Seabird.", "The harbour closes at ten."]);
    assert_eq!(same(&mac), same(&phone));

    // An agent may share what is new, but not say with whom.
    let agent = |args: &[&str]| {
        let mut c = wax(&mac, args);
        c.env("CLAUDECODE", "1");
        run(c)
    };
    agent(&["sync"]).unwrap();
    assert!(agent(&["sync", "status"]).unwrap().contains(at));
    for no in [&["sync", "code"][..], &["sync", "stop"], &["sync", "remove", "Phone"], &["sync", "start", at]]
    {
        assert!(agent(no).unwrap_err().contains("only the user can decide"), "{no:?}");
    }
    // Nor by the way that programs use.
    let ask = |request: Value| -> Value {
        serde_json::from_str(&agent(&["call", &request.to_string()]).unwrap()).unwrap()
    };
    for no in [
        json!({"do": "share", "folder": at, "name": "x"}),
        json!({"do": "share", "server": at, "name": "x"}),
        json!({"do": "join_sharing", "folder": at, "code": code, "name": "x"}),
        json!({"do": "remove_device", "id": "x"}),
        json!({"do": "stop_sharing"}),
    ] {
        let why = ask(no)["error"]["message"].to_string();
        assert!(why.contains("only the user can decide"), "{why}");
    }
    let sharing = ask(json!({"do": "sharing"}));
    assert_eq!(sharing["ok"]["sharing"]["name"], "Mac");
    assert!(sharing["ok"]["sharing"]["code"].is_null() && !sharing.to_string().contains(code.trim()));

    // What one forgets goes everywhere, and whoever forgets it hears who has yet to follow.
    let told = on(&mac, &["forget", "m1", "--yes"]).unwrap();
    assert!(told.contains("Not yet erased on Phone."), "{told}");
    let told = on(&phone, &["sync"]).unwrap();
    assert!(told.contains("Erased 1 memory that another device was told to forget."), "{told}");
    assert_eq!(same(&phone), ["The harbour closes at ten."]);
    assert!(on(&mac, &["sync", "status"]).unwrap().contains("Phone: has everything"));

    assert!(on(&mac, &["sync", "remove", "Tablet"]).unwrap_err().contains("no device called Tablet"));
    on(&mac, &["sync", "remove", "Phone"]).unwrap();
    assert!(!on(&mac, &["sync", "status"]).unwrap().contains("Phone"));
    on(&phone, &["sync", "stop"]).unwrap();
    assert!(on(&phone, &["sync"]).unwrap_err().contains("not shared yet"));
    assert_eq!(same(&phone), ["The harbour closes at ten."]);
}

/// A conversation on one device goes on on the other.
#[test]
fn what_an_agent_hears_on_one_device_it_knows_on_the_other() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("shared");
    let at = folder.to_str().unwrap();
    let of = |name: &str| {
        let (user, boat) = (dir.path().join(name), dir.path().join(name).join("boat"));
        std::fs::create_dir_all(&boat).unwrap();
        (user, boat)
    };
    let (mac, laptop) = (of("mac"), of("laptop"));
    let on = |user: &Path, args: &[&str], input: &str| {
        let mut c = Command::new(env!("CARGO_BIN_EXE_wax"));
        c.args(args).envs(home(user)).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        as_user(&mut c);
        let mut c = c.spawn().unwrap();
        c.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
        let done = c.wait_with_output().unwrap();
        assert!(done.status.success(), "{}", String::from_utf8_lossy(&done.stderr));
        String::from_utf8(done.stdout).unwrap()
    };
    on(&mac.0, &["remember", "From now on, call the boat Seabird."], "");
    on(&mac.0, &["sync", "start", at, "--name", "Mac"], "");
    let code = on(&mac.0, &["sync", "code"], "");
    on(&laptop.0, &["sync", "join", at, "--name", "Laptop"], &code);

    let talk = Conversation { home: &mac.0, project: &mac.1, id: "a" };
    talk.writes("user", "Paint the hull of the boat dark blue.");
    talk.writes("assistant", "The hull is dark blue now, with two coats.");
    talk.happens("Stop", "");
    let told = Conversation { home: &laptop.0, project: &laptop.1, id: "b" }.happens("SessionStart", "");
    assert!(told.contains("The hull is dark blue now, with two coats."), "{told}");
    assert!(told.contains("call the boat Seabird"), "{told}");
}
