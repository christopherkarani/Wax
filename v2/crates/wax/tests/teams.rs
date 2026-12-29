//! Memories that several people share.

use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
use tempfile::TempDir;
use wax::*;
use wax_server::{Settings, serve};

const LONG: Duration = Duration::from_secs(30);

fn open(dir: &Path, name: &str) -> Wax {
    Wax::open(&dir.join(name), Reader::bundled()).unwrap()
}
fn say(text: &str) -> New {
    New { text: text.into(), ..New::default() }
}
fn on(space: &str, text: &str) -> New {
    New { space: space.into(), ..say(text) }
}
fn ask(question: &str) -> Ask {
    Ask { patience: LONG, ..Ask::new(question) }
}
fn sync(wax: &Wax, team: u64) -> Synced {
    wax.team(team).unwrap().sync(LONG, false).unwrap().expect("there was time enough")
}
fn texts(all: &[Entry]) -> Vec<&str> {
    all.iter().map(|e| e.text.as_deref().unwrap()).collect()
}
fn listed(wax: &Wax) -> Vec<String> {
    let all = wax.list(Page { most: 999, ..Page::default() }).unwrap();
    all.into_iter().map(|e| e.text.unwrap()).collect()
}
fn found(wax: &Wax, a: &Ask) -> Vec<String> {
    wax.recall(a).unwrap().hits.into_iter().map(|h| h.entry.text.unwrap()).collect()
}
fn within(most: Duration, what: impl Fn() -> bool) {
    let begun = Instant::now();
    while !what() {
        assert!(begun.elapsed() < most, "it does not happen");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// Two people and a team.
struct Two {
    dir: TempDir,
    folder: PathBuf,
    ana: Wax,
    ben: Wax,
}
fn two() -> Two {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("shared");
    let (ana, ben) = (open(dir.path(), "ana"), open(dir.path(), "ben"));
    let team = ana.begin_team("Garden", "Ana", &Through::Folder(folder.clone())).unwrap();
    assert_eq!(team, Team { number: 1, name: "Garden".into(), me: "Ana".into() });
    let invitation = ana.team(1).unwrap().invitation().unwrap();
    assert!(invitation.starts_with("wax-team-"));
    ben.join_team(&invitation, "Ben", Some(&folder)).unwrap();
    Two { dir, folder, ana, ben }
}

#[test]
fn a_team_remembers_together() {
    let t = two();
    let ids = t.ana.remember_all(&[
        say("The key to the shed is under the third flower pot."),
        say("My salary is 7,300 a month."),
        on("beds", "We plant the tomatoes in the second week of May."),
    ]);
    let ids = ids.unwrap().ids;
    let saved = t.ana.share_with(1, &[ids[0], ids[2]], None).unwrap();
    assert_eq!(saved.new, 2);
    // Once is enough.
    assert_eq!(t.ana.share_with(1, &[ids[0], ids[2]], None).unwrap(), Saved { new: 0, ..saved.clone() });
    sync(&t.ana, 1);
    assert_eq!(sync(&t.ben, 1).new, 2);

    // Ben finds it like his own, and who said it.
    let a = t.ben.recall(&ask("where is the key of the shed?")).unwrap();
    let e = &a.hits[0].entry;
    assert_eq!((e.who, e.team.as_deref(), e.by.as_deref()), (Who::Member, Some("Garden"), Some("Ana")));
    assert!(e.text.as_ref().unwrap().contains("flower pot") && e.meta.is_none());
    assert_eq!(a.hits.len(), 2, "nothing else is his to see");
    assert!(e.seq > 1_000_000_000 && t.ben.numbered(e.seq).unwrap().as_ref() == Some(e));
    assert_eq!(t.ben.get(e.id).unwrap().as_ref(), Some(e));
    let brief = t.ben.brief(&ask("where is the key of the shed?"), Room { tokens: 500, ..Room::default() });
    let brief = brief.unwrap().text;
    assert!(brief.contains(", in the team Garden\n[m1] Teammate Ana: The key to the shed"), "{brief}");
    assert!(brief.contains(", in beds of the team Garden\n"), "{brief}");
    assert!(!brief.contains("User"), "{brief}");
    // In his own store there is nothing of it.
    assert!(listed(&t.ben).is_empty() && t.ben.spaces().unwrap().is_empty());
    assert_eq!(t.ben.stats().unwrap().ever, 0);
    assert!(found(&t.ben, &Ask { only_own: true, ..ask("the shed") }).is_empty());
    // Whoever asks for the user's words does not get those of others.
    let whose = |who| Ask { shelves: Shelves { who, ..Shelves::default() }, ..ask("the shed") };
    assert!(found(&t.ben, &whose(vec![Who::User])).is_empty());
    assert_eq!(found(&t.ben, &whose(vec![Who::Member])).len(), 2);

    // Ana has two copies, but is told of one.
    let own = t.ana.recall(&ask("where is the key of the shed?")).unwrap();
    assert_eq!(own.hits.iter().filter(|h| h.text().contains("shed")).count(), 1);
    assert_eq!(own.hits[0].entry.team, None);
    let brief = t.ana.brief(&ask("where is the key of the shed?"), Room { tokens: 500, ..Room::default() });
    assert_eq!(brief.unwrap().text.matches("flower pot").count(), 1);
    assert_eq!(t.ana.shared_with(ids[0]).unwrap()[0].id, saved.ids[0]);
    assert!(t.ana.shared_with(ids[1]).unwrap().is_empty());

    // The team has a memory of its own too, and anybody can correct what is in it.
    let garden = t.ben.team(1).unwrap();
    garden
        .remember(New { meta: Some(r#"{"from":"a letter"}"#.into()), ..say("The water is off on Monday.") })
        .unwrap();
    let new =
        t.ben.correct(saved.ids[1], "We plant the tomatoes in the last week of May.", Who::User).unwrap();
    let new = t.ben.get(new).unwrap().unwrap();
    assert_eq!((new.by.as_deref(), &*new.space), (Some("Ben"), "beds"));
    sync(&t.ben, 1);
    sync(&t.ana, 1);
    let a = t.ana.recall(&ask("when is there no water?")).unwrap();
    assert_eq!(
        (a.hits[0].entry.by.as_deref(), a.hits[0].text()),
        (Some("Ben"), "The water is off on Monday.")
    );
    assert_eq!(a.hits[0].entry.meta.as_deref(), Some(r#"{"from":"a letter"}"#));
    // What she had said stays as it is in her own store.
    assert_eq!(
        t.ana.get(ids[2]).unwrap().unwrap().text.unwrap(),
        "We plant the tomatoes in the second week of May."
    );
    assert_eq!(t.ana.history(new.id).unwrap().len(), 2);
}

#[test]
fn what_is_forgotten_is_gone_for_the_whole_team() {
    let t = two();
    let id = t.ana.remember(say("The gate code is QUARTZ-55.")).unwrap();
    let shared = t.ana.share_with(1, &[id], None).unwrap().ids[0];
    // What she corrects for herself stays the same for others until she shares it again.
    let new = t.ana.correct(id, "The gate code is QUARTZ-77.", Who::User).unwrap();
    assert_eq!(texts(&t.ana.shared_with(new).unwrap()), ["The gate code is QUARTZ-55."]);
    let again = t.ana.share_with(1, &[new], None).unwrap();
    assert!(again.new == 1 && again.ids[0] != shared);
    assert_eq!(texts(&t.ana.shared_with(new).unwrap()), ["The gate code is QUARTZ-77."]);
    sync(&t.ana, 1);
    sync(&t.ben, 1);
    assert_eq!(found(&t.ben, &ask("what is the gate code?")), ["The gate code is QUARTZ-77."]);

    let done = t.ana.forget(&[new]).unwrap();
    assert_eq!(done.ids.len(), 4, "both versions here and there");
    assert!(t.ana.shared_with(new).unwrap().is_empty());
    let done = sync(&t.ana, 1);
    assert_eq!(done.devices.iter().find(|d| !d.here).unwrap().to_forget, 2);
    assert_eq!(sync(&t.ben, 1).erased, 2);
    assert!(found(&t.ben, &ask("what is the gate code?")).is_empty());
    within(LONG, || {
        sync(&t.ben, 1);
        let done = sync(&t.ana, 1);
        done.clean && done.devices.iter().all(|d| d.to_forget == 0)
    });
    // It is nowhere on a disk any more.
    let garden = t.ben.team(1).unwrap();
    garden.settle(LONG).unwrap();
    within(LONG, || garden.forget(&[shared]).unwrap().complete);
    drop(garden);
    drop(t.ben);
    drop(t.ana);
    fn look(dir: &Path) {
        for f in std::fs::read_dir(dir).unwrap() {
            let path = f.unwrap().path();
            if path.is_dir() {
                look(&path);
            } else {
                let what = std::fs::read(&path).unwrap();
                assert!(!what.windows(6).any(|w| w == b"QUARTZ"), "in {}", path.display());
            }
        }
    }
    look(t.dir.path());
}

#[test]
fn others_only_suggest_rules() {
    let t = two();
    let rules = ["Always run the tests before you push.", "From now on, never deploy on a Friday."];
    let ids = rules.map(|r| t.ben.remember(on("beds", r)).unwrap());
    let shared = t.ben.share_with(1, &ids, None).unwrap().ids;
    let team = t.ben.team(1).unwrap();
    let wish = team.remember(New { rule: true, ..say("British spelling, please.") }).unwrap();
    assert!(t.ben.suggestions(&Shelves::default()).unwrap().is_empty(), "he does not suggest it to himself");
    assert_eq!(t.ben.rules(&Shelves::default()).unwrap().len(), 2);
    sync(&t.ben, 1);
    sync(&t.ana, 1);

    let beds = t.ana.remember(on("home/Beds", "The beds are 1.2 meters wide.")).unwrap();
    assert!(t.ana.rules(&Shelves::default()).unwrap().is_empty());
    let brief = |question| t.ana.brief(&ask(question), Room { tokens: 800, ..Room::default() }).unwrap();
    assert!(brief("may I deploy now?").sources.iter().all(|s| !s.rule));
    assert!(!brief("").text.contains("Rules of the user"));
    let suggested = t.ana.suggestions(&Shelves::default()).unwrap();
    assert_eq!(suggested.len(), 3);
    assert!(suggested.iter().all(|e| e.by.as_deref() == Some("Ben") && e.who == Who::Member));

    // Each of them decides for themselves.
    let own = t.ana.set_rule(shared[0], true).unwrap();
    assert!(own != shared[0]);
    t.ana.set_rule(shared[1], false).unwrap();
    assert_eq!(texts(&t.ana.suggestions(&Shelves::default()).unwrap()), ["British spelling, please."]);
    t.ana.set_rule(wish, true).unwrap();
    let all = t.ana.rules(&Shelves::default()).unwrap();
    assert_eq!(all.len(), 2);
    let own = all.into_iter().find(|r| r.entry.id == own).unwrap().entry;
    // It is about the project that has another name here.
    assert_eq!((&*own.space, own.who, &own.team), ("home/Beds", Who::User, &None));
    assert!(brief("how do I push?").text.contains("Rules of the user"));
    assert!(t.ana.get(beds).unwrap().is_some());
    // Neither that nor what is new in the team is told twice, although the team has it too.
    for question in ["how do I push?", "what about running tests?", ""] {
        assert_eq!(brief(question).text.matches("run the tests").count(), 1, "{}", brief(question).text);
    }
    assert!(brief("").text.contains("Teammate Ben: From now on, never deploy on a Friday."));
    assert_eq!(
        found(&t.ana, &ask("run the tests")).iter().filter(|t| t.contains("run the tests")).count(),
        1
    );
    let own_too = t.ben.brief(&ask("run the tests"), Room { tokens: 800, ..Room::default() }).unwrap();
    assert_eq!(own_too.text.matches("run the tests").count(), 1, "{}", own_too.text);
    // She can change her mind, both ways.
    t.ana.set_rule(own.id, false).unwrap();
    assert_eq!(t.ana.rules(&Shelves::default()).unwrap().len(), 1);
    assert_eq!(t.ana.set_rule(shared[0], true).unwrap(), own.id);
    assert_eq!(t.ana.rules(&Shelves::default()).unwrap().len(), 2);

    // If Ben forgets it, that reaches what was made from it, by itself.
    t.ben.forget(&[ids[0]]).unwrap();
    sync(&t.ben, 1);
    within(LONG, || t.ana.rules(&Shelves::default()).unwrap().len() == 1);
    assert_eq!(t.ana.get(own.id).unwrap().unwrap().text, None);
}

#[test]
fn a_question_about_a_project_finds_what_the_team_has_for_it() {
    let t = two();
    let garden = t.ben.team(1).unwrap();
    let all = [
        on("site", "The shop opens in spring."),
        on("Pond", "The shop for fish opens at nine."),
        say("Our shop has a till."),
    ];
    garden.remember_all(&all).unwrap();
    sync(&t.ben, 1);
    sync(&t.ana, 1);
    t.ana
        .remember_all(&[
            on("work/site", "My shop is blue."),
            on("pond", "My shop is green."),
            say("My shop is red."),
        ])
        .unwrap();
    let on = |spaces: &[&str]| {
        let shelves =
            Shelves { spaces: spaces.iter().map(|s| s.to_string()).collect(), ..Shelves::default() };
        let mut all = found(&t.ana, &Ask { shelves, ..ask("the shop") });
        all.sort();
        all
    };
    assert_eq!(on(&["work/site"]), ["My shop is blue.", "The shop opens in spring."]);
    assert_eq!(
        on(&["work/site", ""]),
        ["My shop is blue.", "My shop is red.", "Our shop has a till.", "The shop opens in spring."]
    );
    assert_eq!(on(&[]).len(), 6);
    // For somebody who has no such project, it would be hidden without a word.
    let look = |spaces: &[&str]| {
        let shelves =
            Shelves { spaces: spaces.iter().map(|s| s.to_string()).collect(), ..Shelves::default() };
        found(&t.ben, &Ask { shelves, ..ask("the shop") }).len()
    };
    assert_eq!((look(&["kitchen", ""]), look(&["kitchen"]), look(&["pond"])), (3, 0, 1));
    // One can also ask only the team.
    assert_eq!(found(&t.ana.team(1).unwrap(), &ask("the shop")).len(), 3);
}

/// What is in several stores is found as if it were in one.
#[test]
fn several_stores_answer_like_one() {
    let t = two();
    let all = [
        ("a", "I moved to Lisbon in March."),
        ("a", "Nice! How is the flat?"),
        ("a", "Small, but it has a balcony over the river."),
        ("b", "We chose Postgres over MySQL because of its JSON support."),
        ("b", "And what about backups?"),
        ("b", "They run every night at two."),
        ("c", "Mira is allergic to peanuts and carries an EpiPen."),
        ("c", "I will remember that for the party."),
        ("d", "The boat is called Seabird and needs new paint."),
        ("d", "Which color?"),
        ("d", "Red, like the first one my grandfather had."),
    ];
    let new = |(thread, text): &(&str, &str)| New { thread: thread.to_string(), ..say(text) };
    let whole = open(t.dir.path(), "whole");
    whole.remember_all(&all.iter().map(new).collect::<Vec<_>>()).unwrap();
    let part = |of: &[&str]| all.iter().filter(|a| of.contains(&a.0)).map(new).collect::<Vec<_>>();
    t.ana.remember_all(&part(&["a", "c"])).unwrap();
    t.ana.team(1).unwrap().remember_all(&part(&["b", "d"])).unwrap();
    for question in [
        "what color was the boat of my grandfather?",
        "when do the backups run?",
        "where do I live?",
        "what must Mira not eat?",
    ] {
        let results = |wax: &Wax| -> Vec<(String, i64)> {
            let a = wax.recall(&Ask { limit: 99, ..ask(question) }).unwrap();
            a.hits.into_iter().map(|h| (h.entry.text.unwrap(), (h.score * 1e4).round() as i64)).collect()
        };
        assert_eq!(results(&t.ana), results(&whole), "{question}");
        let sources = |wax: &Wax| {
            // Little enough that it matters what comes first.
            let b = wax.brief(&ask(question), Room { tokens: 150, ..Room::default() }).unwrap();
            let mut all: Vec<_> = b.sources.into_iter().map(|s| (s.score, s.entry.text.unwrap())).collect();
            all.sort_by(|a, b| b.0.total_cmp(&a.0));
            all.into_iter().map(|s| s.1).take(3).collect::<Vec<_>>()
        };
        assert_eq!(sources(&t.ana), sources(&whole), "{question}");
    }
}

#[test]
fn leaving_a_team_and_keeping_somebody_out() {
    let t = two();
    let invitation = t.ana.team(1).unwrap().invitation().unwrap();
    assert!(t.ben.join_team(&invitation, "Ben", Some(&t.folder)).is_err(), "he is in it already");
    assert!(
        t.ben.join_team(&invitation, "Ben", None).is_err()
            && t.ben.join_team("wax-team-x", "Ben", None).is_err()
    );
    for wrong in ["", "  ", "a\u{202e}b", &"x".repeat(41)] {
        assert!(t.ben.begin_team(wrong, "Ben", &Through::Folder(t.dir.path().join("b"))).is_err());
        assert!(t.ben.begin_team("B", wrong, &Through::Folder(t.dir.path().join("b"))).is_err());
    }
    // One that cannot be begun leaves nothing behind.
    assert!(t.ben.begin_team("B", "Ben", &Through::Folder(t.folder.clone())).is_err());
    assert_eq!(std::fs::read_dir(t.dir.path().join("ben/teams")).unwrap().count(), 2);

    // Another program that has the store open notices it.
    let also = open(t.dir.path(), "ben");
    let id = t.ana.team(1).unwrap().remember(say("The spade is broken.")).unwrap();
    sync(&t.ana, 1);
    within(LONG, || found(&also, &ask("which tool is broken?")).len() == 1);
    assert!(t.ben.leave_team(1).unwrap());
    assert!(also.teams().unwrap().is_empty() && t.ben.teams().unwrap().is_empty());
    assert!(found(&also, &ask("which tool is broken?")).is_empty() && also.get(id).unwrap().is_none());
    #[cfg(unix)]
    assert!(!t.dir.path().join("ben/teams/1").exists());
    // The number stays free, as something may still name a memory by it.
    let again = also.join_team(&invitation, "Benjamin", Some(&t.folder)).unwrap();
    assert_eq!((again.number, t.ben.teams().unwrap().len()), (2, 1));
    sync(&also, 2);
    assert_eq!(found(&t.ben, &ask("which tool is broken?")).len(), 1);
    assert_eq!(t.ben.get(id).unwrap().unwrap().seq, 2_000_000_001);

    // With another code, whoever has only the old one gets nothing new.
    let cleo = open(t.dir.path(), "cleo");
    cleo.join_team(&invitation, "Cleo", Some(&t.folder)).unwrap();
    assert_eq!(sync(&cleo, 1).new, 1);
    let garden = t.ana.team(1).unwrap();
    garden.renew(&Through::Folder(t.dir.path().join("elsewhere"))).unwrap();
    let new = garden.invitation().unwrap();
    assert_ne!(new, invitation);
    garden.remember(say("The new spade is behind the door.")).unwrap();
    sync(&t.ana, 1);
    assert_eq!(cleo.join_team(&new, "Cleo", Some(&t.dir.path().join("elsewhere"))).unwrap().number, 1);
    assert_eq!(sync(&cleo, 1).new, 1);
    sync(&t.ben, 2);
    assert_eq!((listed(&cleo.team(1).unwrap()).len(), listed(&t.ben.team(2).unwrap()).len()), (2, 1));

    // While the program sleeps, no file of a team is open either.
    t.ana.pause();
    assert!(matches!(t.ana.teams(), Err(Error::Paused)) && matches!(garden.stats(), Err(Error::Paused)));
    t.ana.resume();
    assert_eq!(garden.stats().unwrap().current, 2);
}

#[test]
fn a_team_in_other_languages_and_on_a_server() {
    let dir = tempfile::tempdir().unwrap();
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let settings = Settings {
        database: dir.path().join("server.db"),
        key: Some("k-1".into()),
        most_each: 1 << 30,
        most: 1 << 30,
    };
    let listener = runtime.block_on(tokio::net::TcpListener::bind("127.0.0.1:0")).unwrap();
    let address = format!("http://k-1@{}", listener.local_addr().unwrap());
    runtime.spawn(async move {
        serve(listener, settings, std::future::pending()).await.map_err(|e| e.to_string())
    });

    let (ana, ben) = (open(dir.path(), "ana"), open(dir.path(), "ben"));
    let call = |wax: &Wax, what: Value| -> Value {
        let reply: Value = serde_json::from_str(&wax.call(&what.to_string())).unwrap();
        assert!(reply["error"].is_null(), "{reply}");
        reply["ok"].clone()
    };
    let begun = call(&ana, json!({"do": "begin_team", "name": "Garden", "me": "Ana", "server": address}));
    assert_eq!(begun["team"], json!({"number": 1, "name": "Garden", "me": "Ana"}));
    // The invitation is all that it takes, also if the server wants a key.
    let joined = call(&ben, json!({"do": "join_team", "invitation": begun["invitation"], "me": "Ben"}));
    assert_eq!(joined["team"]["number"], 1);
    let id = call(
        &ana,
        json!({"do": "remember", "memories": [{"text": "The hose is in the garage.", "space": "~"}]}),
    )["ids"][0]
        .clone();
    let there = call(&ana, json!({"do": "share_with", "team": 1, "ids": [id]}));
    assert_eq!(there["new"], 1);
    assert_eq!(call(&ana, json!({"do": "sync", "team": 1, "patience": 20000}))["done"], true);
    assert_eq!(call(&ben, json!({"do": "sync", "team": 1, "patience": 20000}))["new"], 1);
    let hits = call(&ben, json!({"do": "recall", "question": "where is the hose?", "patience": 20000}));
    let e = &hits["hits"][0]["entry"];
    assert_eq!(
        (&e["who"], &e["by"], &e["team"], &e["space"]),
        (&json!("member"), &json!("Ana"), &json!("Garden"), &json!(""))
    );
    let own = json!({"do": "recall", "question": "where is the hose?", "only_own": true});
    assert_eq!(call(&ben, own)["hits"], json!([]));
    assert_eq!(call(&ana, json!({"do": "shared_with", "id": id}))["memories"][0]["id"], there["ids"][0]);
    assert_eq!(call(&ben, json!({"do": "list", "team": 1}))["memories"].as_array().unwrap().len(), 1);
    let sharing = call(&ben, json!({"do": "sharing", "team": 1}));
    assert_eq!(sharing["sharing"]["devices"].as_array().unwrap().len(), 2);
    let new = call(&ana, json!({"do": "renew_team", "team": 1, "server": address}));
    assert_eq!(new, call(&ana, json!({"do": "invitation", "team": 1})));
    assert_ne!(new["invitation"], begun["invitation"]);
    assert_eq!(call(&ben, json!({"do": "leave_team", "team": 1}))["told"], true);
    assert_eq!(call(&ben, json!({"do": "teams"}))["teams"], json!([]));
    for wrong in [
        json!({"do": "list", "team": 1}),
        json!({"do": "list", "team": "x"}),
        json!({"do": "stats", "team": -1}),
    ] {
        let reply: Value = serde_json::from_str(&ben.call(&wrong.to_string())).unwrap();
        assert_eq!(reply["error"]["kind"], "invalid");
    }
}
