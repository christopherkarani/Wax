//! Notes about conversations, with a language model that is played by the test.

use serde_json::{Value, json};
use std::time::Duration;
use wax::*;

const LONG: Duration = Duration::from_secs(120);
const DAY: i64 = 86_400_000;
/// Noon on 2026-03-02.
const MONDAY: i64 = 1_772_452_800_000;

/// A conversation about a boat, which takes three days.
fn talk() -> Vec<New> {
    let filler = "The boat lies in the harbour, and the weather was good for the season. ".repeat(12);
    let said = [
        (Who::User, format!("Please plan how we paint the hull of Seabird green. {filler}")),
        (Who::Agent, format!("First sand it, then two coats. {filler}")),
        (Who::User, format!("It is sanded. For the shop, password: hunter2-Zebra {filler}")),
        (Who::Agent, format!("Then order four litres. {filler}")),
        (Who::User, format!("I changed my mind, it is to be blue. {filler}")),
        (Who::Agent, "Blue it is.".into()),
    ];
    let new = |(i, (who, text)): (usize, (Who, String))| New {
        text,
        who,
        space: "boat".into(),
        thread: "t1".into(),
        at: Some(MONDAY + i as i64 / 2 * DAY + i as i64 * 1000),
        ..New::default()
    };
    said.into_iter().enumerate().map(new).collect()
}

const ANSWER: &str = "Here are my notes:
- 2026-03-02: The user wants to paint the hull of the boat Seabird green.
- 2026-03-03: The hull is sanded.
- 2026-03-04: The user changed the colour of the hull from green to blue.";

#[test]
fn a_model_writes_them_and_they_are_found() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let ids = wax.remember_all(&talk()).unwrap().ids;
    assert_eq!(wax.notes_wanted().unwrap(), 1);
    let wanted = wax.next_note().unwrap().unwrap();
    assert_eq!((&*wanted.space, wanted.messages), ("boat", 6));
    let p = &wanted.prompt;
    assert!(p.contains("two coats") && p.contains("it is to be blue"), "{p}");
    assert!(p.contains("several days") && p.contains(" user, 2026-03-0"), "{p}");
    assert!(!p.contains("hunter2"), "{p}");
    // Nobody else is asked at the same time, unless the model was not there.
    assert_eq!(wax.next_note().unwrap(), None);
    assert_eq!(wax.save_note(wanted.ticket, None).unwrap(), None);
    let wanted = wax.next_note().unwrap().unwrap();
    assert!(wax.save_note(wanted.ticket, Some("I cannot do this.")).is_err());
    let note = wax.save_note(wanted.ticket, Some(ANSWER)).unwrap().unwrap();
    assert_eq!((wax.notes_wanted().unwrap(), wax.next_note().unwrap()), (0, None));

    let e = wax.get(note).unwrap().unwrap();
    assert_eq!((e.who, &*e.space, &*e.thread, e.at), (Who::Note, "boat", "t1", talk()[5].at.unwrap()));
    assert_eq!(e.text.unwrap().lines().count(), 3);
    let ask = Ask { patience: LONG, ..Ask::new("How did the colour of the boat change?") };
    let b = wax.brief(&ask, Room { tokens: 4000, ahead: Some(0), lasting: false }).unwrap();
    assert!(b.text.contains("Notes") && b.text.contains("from green to blue"), "{}", b.text);
    // For a question about all of it, notes come first, even if other things fit a little better.
    let day = |i: i64| New {
        at: Some(MONDAY - i * DAY),
        space: "boat".into(),
        text: format!("Summary of the work on the boat on day {i}: nothing was done but talk about paint."),
        ..New::default()
    };
    let days = wax.remember_all(&(1..40).map(day).collect::<Vec<_>>()).unwrap().ids;
    let brief = |wide| {
        let ask = Ask { wide, patience: LONG, ..Ask::new("Give me a summary of the work on the boat") };
        wax.brief(&ask, Room { tokens: 500, ahead: Some(0), lasting: false }).unwrap()
    };
    let (all, few) = (brief(None), brief(Some(false)));
    assert!(all.text.contains("from green to blue") && all.sources.len() > 5, "{}", all.text);
    assert!(!few.text.contains("from green to blue"), "{}", few.text);
    wax.forget(&days).unwrap();
    assert!(wax.rules(&Shelves::default()).unwrap().is_empty());
    assert!(wax.correct(note, "The hull is red.", Who::User).is_err() && wax.set_rule(note, true).is_err());
    assert!(wax.remember(New { text: "The hull is red.".into(), who: Who::Note, ..New::default() }).is_err());

    // It rests on everything that the model was shown.
    let gone = wax.forget(&ids[3..4]).unwrap();
    assert_eq!((gone.notes, gone.complete), (1, true));
    let b = wax.brief(&ask, Room { tokens: 4000, ahead: Some(0), lasting: false }).unwrap();
    assert!(!b.text.contains("from green to blue"), "{}", b.text);
    let again = wax.next_note().unwrap().unwrap();
    assert!(again.messages == 5 && !again.prompt.contains("four litres"));
    // It goes while the model writes.
    wax.forget(&ids[..1]).unwrap();
    assert_eq!(wax.save_note(again.ticket, Some(ANSWER)).unwrap(), None);
    assert!(wax.save_note(again.ticket, Some(ANSWER)).is_err(), "only once");
}

#[test]
fn other_languages_can_do_it_too() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let call = |what: Value| -> Value {
        let reply: Value = serde_json::from_str(&wax.call(&what.to_string())).unwrap();
        reply["ok"].clone()
    };
    assert_eq!(call(json!({"do": "next_note"})), json!({"note": null}));
    wax.remember_all(&talk()).unwrap();
    assert_eq!(call(json!({"do": "notes_wanted"})), json!({"wanted": 1}));
    let note = call(json!({"do": "next_note"}))["note"].take();
    assert_eq!((&note["space"], &note["messages"]), (&json!("boat"), &json!(6)));
    let id = call(json!({"do": "save_note", "ticket": note["ticket"], "answer": ANSWER}))["id"].take();
    let list = call(json!({"do": "list", "limit": 1}))["memories"].take();
    assert_eq!((&list[0]["id"], &list[0]["who"]), (&id, &json!("note")));
    let only = json!({"do": "recall", "question": "the hull", "who": ["note"], "patience": 60_000});
    assert_eq!(call(only)["hits"].as_array().unwrap().len(), 1);
}
