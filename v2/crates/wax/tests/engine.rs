//! The whole of Wax with the real model.

use std::{
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
use wax::*;

fn said(text: &str) -> New {
    New { text: text.into(), ..New::default() }
}
fn texts(a: &Answer) -> Vec<&str> {
    a.hits.iter().map(|h| h.entry.text.as_deref().unwrap()).collect()
}
fn room(tokens: usize, ahead: Option<i32>) -> Room {
    Room { tokens, ahead, lasting: false }
}
const LONG: Duration = Duration::from_secs(120);

#[test]
fn finds_what_was_said_by_meaning_and_right_away() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let all = [
        "The deploy key for staging is kept in the blue vault.",
        "Mira is allergic to peanuts and carries an EpiPen.",
        "We chose Postgres over MySQL because of its JSON support.",
        "The quarterly review moved from Tuesday to Thursday at 3 pm.",
        "Don't use em-dashes in anything you write for me.",
        "Grandpa's old boat is called Seabird and needs new paint.",
    ];
    let ids = wax.remember_all(&all.map(said)).unwrap();
    for (question, want) in [
        ("what foods must Mira avoid?", 1),
        ("which database did we pick?", 2),
        ("when is the review?", 3),
        ("name of the boat", 5),
        ("where do I find the credentials for deploying?", 0),
    ] {
        let a = wax.recall(&Ask { patience: LONG, ..Ask::new(question) }).unwrap();
        assert_eq!((texts(&a)[0], a.complete), (all[want], true), "{question}");
    }

    let new = wax.correct(ids.ids[3], "The quarterly review is now on Friday at noon.", Who::User).unwrap();
    let a = wax.recall(&Ask { patience: LONG, ..Ask::new("when is the review?") }).unwrap();
    assert_eq!(a.hits[0].entry.id, new);
    assert!(!texts(&a).contains(&all[3]));
    assert!(wax.forget(&[new]).unwrap().complete);
    let a = wax.recall(&Ask { patience: LONG, ..Ask::new("when is the review?") }).unwrap();
    assert!(!texts(&a).iter().any(|t| t.contains("review")));
    for nothing in ["", "  \n", "\u{200b}"] {
        assert!(wax.recall(&Ask::new(nothing)).unwrap().hits.is_empty());
    }
}

#[test]
fn other_wordings_of_a_question_help_to_find_it() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let all = [
        "Mira carries an EpiPen because of peanuts.",
        "Grandpa's old boat is called Seabird and needs new paint.",
        "The invoice for the roof is still unpaid.",
    ];
    wax.remember_all(&all.map(said)).unwrap();
    let score = |also: &[&str]| {
        let also = also.iter().map(|a| a.to_string()).collect();
        let ask = Ask { also, patience: LONG, ..Ask::new("what was the thing about the vessel?") };
        let a = wax.recall(&ask).unwrap();
        assert_eq!(a.hits.len(), 3);
        let brief = wax.brief(&ask, room(1000, Some(0))).unwrap();
        assert!(brief.text.contains("Seabird"));
        (texts(&a)[0].to_owned(), a.hits[0].score)
    };
    let (_, alone) = score(&[]);
    let (first, together) = score(&["what is the name of the old boat?", "which boat needs paint?"]);
    assert!(first == all[1] && together > alone, "{first} {together} {alone}");
    // One that says nothing, or the same again, changes nothing.
    assert_eq!(score(&["", " ", "what was the thing about the vessel?"]).1, alone);
}

#[test]
fn the_words_that_only_ask_do_not_count() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let all = [
        "The dentist said I grind my teeth at night and should wear a guard.",
        "We decided against a dog because nobody is home during the day.",
        "Remember to tell Leo what we talked about on Monday.",
        "The car needs new brake pads before the winter.",
        "The mortgage rate is fixed until 2031.",
    ];
    wax.remember_all(&all.map(said)).unwrap();
    for (question, want) in [
        ("what did I say about the car?", 3),
        ("What did we decide about the mortgage?", 4),
        ("do you remember what I told you about the car", 3),
        ("What did I say today about the mortgage?", 4),
        // Not the one with "during the day".
        ("what did I say today about the car?", 3),
        ("What did I tell you about the car last week?", 3),
    ] {
        let a = wax.recall(&Ask { patience: LONG, ..Ask::new(question) }).unwrap();
        assert_eq!(texts(&a)[0], all[want], "{question}");
    }
    // One that has nothing else in it is taken as it is.
    let a = wax.recall(&Ask { patience: LONG, ..Ask::new("what did I say?") }).unwrap();
    assert!(!a.hits.is_empty());
}

#[test]
fn looks_only_where_it_is_told_to() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let mut all = Vec::new();
    for (i, space) in ["work", "home"].iter().enumerate() {
        for (j, who) in [Who::User, Who::Agent].into_iter().enumerate() {
            for day in 0..5 {
                let text = format!("Note {day} about the garden fence");
                let (at, thread) = (Some(day * 1000), format!("{i}{j}"));
                all.push(New { text, who, space: space.to_string(), thread, at, ..New::default() });
            }
        }
    }
    wax.remember_all(&all).unwrap();
    let ask = |shelves: Shelves, since, until| {
        let a =
            wax.recall(&Ask { shelves, since, until, limit: 50, patience: LONG, ..Ask::new("garden fence") });
        a.unwrap().hits.into_iter().map(|h| h.entry).collect::<Vec<_>>()
    };
    assert_eq!(ask(Shelves::default(), None, None).len(), 20);
    let work = ask(Shelves { spaces: vec!["work".into()], ..Shelves::default() }, None, None);
    assert!(work.len() == 10 && work.iter().all(|e| e.space == "work"));
    let user = ask(Shelves { who: vec![Who::User], ..Shelves::default() }, Some(1000), Some(3000));
    assert!(user.len() == 4 && user.iter().all(|e| e.who == Who::User && (1000..3000).contains(&e.at)));
    let other = ask(Shelves { not_thread: Some("00".into()), ..Shelves::default() }, None, None);
    assert!(other.len() == 15 && other.iter().all(|e| e.thread != "00"));
    assert_eq!(ask(Shelves { spaces: vec!["none".into()], ..Shelves::default() }, None, None).len(), 0);
}

#[test]
fn says_which_part_of_a_long_text_fits_and_why() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let filler = "The weather was mild and the train was late again, as it often is in spring. ".repeat(60);
    let needle = "The spare key to the cabin hangs behind the red shutter.";
    wax.remember(said(&format!("{filler}\n\n{needle}\n\n{filler}"))).unwrap();
    wax.remember(said("Buy oat milk.")).unwrap();
    let a =
        wax.recall(&Ask { explain: true, patience: LONG, ..Ask::new("where is the cabin key?") }).unwrap();
    let h = &a.hits[0];
    assert!(h.text().contains(needle) && h.text().len() < 2000, "{}", h.text());
    let text = h.entry.text.as_ref().unwrap();
    let question = "where is the cabin key?";
    let found = |word: &str| {
        let w = h.why.iter().find(|w| &question[w.asked.clone()] == word).unwrap();
        &text[w.found.clone()]
    };
    assert_eq!((found("cabin"), found("key")), ("cabin", "key"));
    assert!((h.why.iter().map(|w| w.share).sum::<f32>() - 1.0).abs() < 1e-4);
    let sum: f32 = h.why.iter().map(|w| w.similarity * w.share).sum();
    assert!((sum - h.score).abs() < 1e-4);
}

#[test]
fn a_program_that_ends_at_once_leaves_the_rest_to_the_next() {
    let dir = tempfile::tempdir().unwrap();
    let all: Vec<New> = (0..300).map(|i| said(&format!("Ticket {i} is about the login page"))).collect();
    let begun = Instant::now();
    Wax::open(dir.path(), Reader::bundled()).unwrap().remember_all(&all).unwrap();
    let closing = begun.elapsed();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    assert!(wax.settle(LONG).unwrap());
    let stats = wax.stats().unwrap();
    assert_eq!((stats.current, stats.unread, wax.check().unwrap()), (300, 0, 0));
    assert_eq!(wax.recall(&Ask { limit: 300, ..Ask::new("login ticket") }).unwrap().hits.len(), 300);
    assert!(closing < Duration::from_secs(30), "{closing:?}");
}

#[test]
fn two_programs_see_each_others_memories() {
    let dir = tempfile::tempdir().unwrap();
    let open = || Wax::open(dir.path(), Reader::bundled()).unwrap();
    let (a, b) = (open(), open());
    for i in 0..10 {
        let text = format!("Fact number {i} is about whales");
        let (from, to) = if i % 2 == 0 { (&a, &b) } else { (&b, &a) };
        let id = from.remember(said(&text)).unwrap();
        let ask = Ask { patience: LONG, ..Ask::new(format!("fact number {i}")) };
        assert_eq!(to.recall(&ask).unwrap().hits[0].entry.id, id);
        to.forget(&[id]).unwrap();
        assert!(from.recall(&ask).unwrap().hits.iter().all(|h| h.entry.id != id));
    }
}

#[test]
fn conversations_with_claude_code_come_in_once() {
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().join("projects/-Users-me-wax");
    std::fs::create_dir_all(project.join("s/subagents")).unwrap();
    let line = |uuid: usize, who: &str, text: &str| {
        format!(
            r#"{{"type":"{who}","uuid":"{uuid}","sessionId":"s","timestamp":"2026-12-28T03:35:46Z","cwd":"/Users/me/wax","message":{{"role":"{who}","content":"{text}"}}}}"#
        ) + "\n"
    };
    let mut all: String = (0..1100).map(|i| line(i, "user", &format!("Number {i}"))).collect();
    let file = project.join("s.jsonl");
    // The last line is still being written.
    std::fs::write(&file, format!("{all}{{\"type\":\"us")).unwrap();
    std::fs::write(project.join("s/subagents/agent-1.jsonl"), line(9999, "user", "Do this")).unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let first = wax.import_claude_code(&dir.path().join("projects")).unwrap();
    assert_eq!((first.conversations, first.messages, first.new), (1, 1100, 1100));
    // One that is too long for a memory keeps nothing else out.
    std::fs::write(project.join("r.jsonl"), line(5000, "user", &"long ".repeat(4 << 20))).unwrap();
    all += &line(1100, "assistant", "The deploy key was rotated on Tuesday.");
    std::fs::write(&file, all).unwrap();
    let again = wax.import_claude_code(&dir.path().join("projects")).unwrap();
    assert_eq!((again.messages, again.new, again.too_long), (1101, 1, 1));
    assert!(wax.settle(Duration::from_secs(60)).unwrap());
    let a = wax.recall(&Ask::new("when did we change the deploy key?")).unwrap();
    assert_eq!((a.hits[0].entry.who, a.hits[0].entry.space.as_str()), (Who::Agent, "wax"));
}

#[test]
fn a_search_does_not_wait_when_there_is_far_too_much_to_read() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let many = |n: usize| {
        (0..n).map(|i| New {
            text: format!("The parcel {i} is in room {}. ", i % 9).repeat(20),
            ..New::default()
        })
    };
    wax.remember_all(&many(5000).collect::<Vec<_>>()).unwrap();
    wax.remember(New { text: "The violin is in the attic.".into(), ..New::default() }).unwrap();
    let start = Instant::now();
    let a = wax
        .recall(&Ask { patience: Duration::from_millis(500), ..Ask::new("where is my instrument?") })
        .unwrap();
    assert!(!a.complete && start.elapsed() < Duration::from_secs(10), "{:?}", start.elapsed());
    assert_eq!(a.hits[0].text(), "The violin is in the attic.");
    // Without any patience nothing is read, but what is known already can be found.
    let a = wax.recall(&Ask { patience: Duration::ZERO, ..Ask::new("where is my instrument?") }).unwrap();
    assert!(!a.complete && a.hits[0].text() == "The violin is in the attic.");
}

#[test]
fn a_paused_store_has_nothing_locked_and_goes_on_later() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("a.wax");
    let wax = Wax::open(&folder, Reader::bundled()).unwrap();
    let many = |n: usize, what: &str| -> Vec<New> {
        (0..n).map(|i| said(&format!("The {what} {i} is in room {}. ", i % 9).repeat(20))).collect()
    };
    wax.remember_all(&many(300, "parcel")).unwrap();
    // On Linux it is easy to see which files are open, in whatever way.
    let open = || {
        let all = std::fs::read_dir("/proc/self/fd").into_iter().flatten().flatten();
        all.filter_map(|f| std::fs::read_link(f.path()).ok()).filter(|f| f.starts_with(&folder)).count()
    };
    let locked = || {
        ["lock", "lock-reading"].iter().any(|f| {
            let file = std::fs::File::options().write(true).open(folder.join(f)).unwrap();
            file.try_lock().is_err()
        })
    };
    std::thread::scope(|s| {
        // The model reads, others save and ask, and someone waits.
        let settling = s.spawn(|| wax.settle(LONG));
        let saving = s.spawn(|| (0..).find_map(|i| wax.remember_all(&many(5, &format!("box {i}"))).err()));
        let asking = s.spawn(|| (0..).find_map(|_| wax.recall(&Ask::new("where is the box?")).err()));
        while !locked() {
            std::thread::sleep(Duration::from_millis(1));
        }
        let start = Instant::now();
        wax.pause();
        assert!(start.elapsed() < Duration::from_secs(5), "{:?}", start.elapsed());
        for _ in 0..100 {
            assert!(!locked());
            assert_eq!(open(), 0);
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(matches!(settling.join().unwrap(), Err(Error::Paused)));
        assert!(matches!(saving.join().unwrap(), Some(Error::Paused)));
        assert!(matches!(asking.join().unwrap(), Some(Error::Paused)));
    });
    assert!(wax.call(r#"{"do":"stats"}"#).contains(r#""kind":"paused""#));
    // Others can go on meanwhile, and so can this one afterwards.
    let other = Wax::open(&folder, Reader::bundled()).unwrap();
    other.remember(said("The violin is in the attic.")).unwrap();
    drop(other);
    wax.resume();
    let ever = wax.stats().unwrap().ever;
    if cfg!(target_os = "linux") {
        assert!(open() > 0, "this test looks at the right files");
    }
    assert!(wax.settle(LONG).unwrap());
    let stats = wax.stats().unwrap();
    assert_eq!((stats.ever, stats.unread, wax.trouble()), (ever, 0, None));
    assert_eq!(
        wax.recall(&Ask::new("where is my instrument?")).unwrap().hits[0].text(),
        "The violin is in the attic."
    );
}

#[test]
fn the_last_of_pausing_and_resuming_counts() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("a.wax");
    let wax = Wax::open(&folder, Reader::bundled()).unwrap();
    let all: Vec<New> = (0..2000).map(|i| said(&format!("The parcel is in room {i}. ").repeat(20))).collect();
    wax.remember_all(&all).unwrap();
    std::thread::scope(|s| {
        for _ in 0..20 {
            let pausing = s.spawn(|| wax.pause());
            wax.resume();
            wax.begin_pause();
            wax.resume();
            let start = Instant::now();
            pausing.join().unwrap();
            wax.resume();
            assert!(start.elapsed() < Duration::from_secs(5), "{:?}", start.elapsed());
            assert!(!wax.wait_for_pause() && wax.stats().is_ok());
        }
    });
    // Another store in its place is not taken for this one, and none is made if it is gone.
    assert!(wax.pause());
    std::fs::rename(&folder, dir.path().join("b.wax")).unwrap();
    wax.resume();
    assert!(matches!(wax.stats(), Err(Error::Changed)) && !folder.exists());
    drop(Wax::open(&folder, Reader::bundled()).unwrap());
    assert!(matches!(wax.remember(said("The violin is in the attic.")), Err(Error::Changed)));
}

#[test]
fn a_long_text_from_another_program_is_read_when_it_is_asked_for() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("a.wax");
    let wax = Wax::open(&folder, Reader::bundled()).unwrap();
    wax.settle(Duration::from_secs(60)).unwrap();
    // The background thread of this one does not get to know of what the store itself saves.
    let text = "The ferry leaves at noon. ".repeat(1000) + "The captain is called Ingrid.";
    let ask = Ask { patience: Duration::from_secs(60), ..Ask::new("who is the captain?") };
    let other = wax_store::Store::open(&folder, Reader::bundled().codes()).unwrap();
    other.save(&[New { text, ..New::default() }]).unwrap();
    let a = wax.recall(&ask).unwrap();
    assert!(a.complete && a.hits[0].text().ends_with("called Ingrid."));
}

#[test]
fn a_very_long_text_is_in_nobodys_way() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("a.wax");
    let wax = Wax::open(&folder, Reader::bundled()).unwrap();
    let long = "The parcel is in the cellar, behind the shelves. ".repeat(80_000);
    let both = ["The violin is in the attic.".into(), long].map(|text| New { text, ..New::default() });
    wax.remember_all(&both).unwrap();
    let a = wax.recall(&Ask::new("where is my instrument?")).unwrap();
    assert_eq!(a.hits[0].text(), "The violin is in the attic.");
    assert!(!a.complete, "the long one is still being read");
    // What was read of it so far can be found, and is not read again after closing.
    let end = Instant::now() + Duration::from_secs(60);
    let ask = Ask { patience: Duration::from_millis(100), ..Ask::new("what is behind the shelves?") };
    let found = |wax: &Wax| wax.recall(&ask).unwrap().hits[0].text().contains("behind the shelves");
    while !found(&wax) {
        assert!(Instant::now() < end, "{:?}", wax.recall(&ask).unwrap().hits[0].score);
    }
    let start = Instant::now();
    drop(wax);
    assert!(start.elapsed() < Duration::from_secs(2), "closing took {:?}", start.elapsed());
    assert!(found(&Wax::open(&folder, Reader::bundled()).unwrap()));
}

#[test]
fn a_search_answers_in_time_while_another_program_is_writing() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("a.wax");
    let wax = Wax::open(&folder, Reader::bundled()).unwrap();
    wax.remember(New { text: "The violin is in the attic.".into(), ..New::default() }).unwrap();
    assert!(wax.settle(Duration::from_secs(60)).unwrap());
    let other = rusqlite::Connection::open(folder.join("log.db")).unwrap();
    wax.remember(New { text: "The flute is in the car.".into(), ..New::default() }).unwrap();
    other.execute_batch("BEGIN IMMEDIATE").unwrap();
    let start = Instant::now();
    let ask = Ask { patience: Duration::from_millis(300), ..Ask::new("where is the violin?") };
    let a = wax.recall(&ask).unwrap();
    assert_eq!(a.hits[0].text(), "The violin is in the attic.");
    assert!(start.elapsed() < Duration::from_secs(10), "{:?}", start.elapsed());
}

#[test]
fn finds_as_many_as_it_is_asked_for() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let many = (0..900).map(|i| New { text: format!("Box {i} is on the shelf."), ..New::default() });
    wax.remember_all(&many.collect::<Vec<_>>()).unwrap();
    assert!(wax.settle(Duration::from_secs(60)).unwrap());
    let found = |limit| wax.recall(&Ask { limit, ..Ask::new("where are the boxes?") }).unwrap().hits.len();
    assert_eq!((found(5), found(700), found(2000)), (5, 700, 900));
}

#[test]
fn packs_what_fits_into_a_brief() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let day = 86_400_000;
    let of =
        |text: &str, who, thread: &str, at| New { who, thread: thread.into(), at: Some(at), ..said(text) };
    let filler = "The weather stayed the same all week, and nobody had much to say about it. ".repeat(60);
    let long = format!("{filler}The boiler in the cellar was made by Vaillant in 2009. {filler}");
    let ids = wax
        .remember_all(&[
            of("Which boiler do we have in the cellar?", Who::User, "a", 0),
            of("It is a Vaillant.", Who::Agent, "a", 60_000),
            of("Which boiler do we have in the cellar?", Who::User, "b", 5 * day),
            of(&long, Who::Document, "", 9 * day),
            of("Mira is allergic to peanuts.", Who::User, "", 9 * day),
        ])
        .unwrap()
        .ids;
    let ask = Ask { patience: LONG, ..Ask::new("who made the boiler in the cellar?") };
    let b = wax.brief(&ask, room(2000, Some(0))).unwrap();
    assert!(b.complete && b.tokens <= 2000, "{b:?}");
    let sources: Vec<Id> = b.sources.iter().map(|s| s.entry.id).collect();
    assert!(sources.contains(&ids[1]) && sources.contains(&ids[3]), "{}", b.text);
    assert_eq!(b.text.matches("Which boiler").count(), 1, "the same words only once");
    assert!(b.text.contains("Thu 1 Jan 1970\n[m1] ") && b.text.contains("Sat 10 Jan 1970\n"), "{}", b.text);
    let part = b.sources.iter().find(|s| s.entry.id == ids[3]).unwrap();
    let told: String = part.parts.iter().map(|p| &long[p.clone()]).collect();
    assert!(told.contains("Vaillant in 2009") && told.len() < long.len() / 2);

    let again = wax.brief(&ask, Room { lasting: true, ..room(2000, Some(0)) }).unwrap();
    assert_eq!(again.sources.len(), b.sources.len());
    for s in &again.sources {
        assert_eq!(wax.numbered(s.number).unwrap().unwrap().id, s.entry.id);
        assert!(again.text.contains(&format!("\n[m{}] ", s.entry.seq)), "{}", again.text);
    }

    let small = wax.brief(&ask, room(60, Some(0))).unwrap();
    assert!(!small.sources.is_empty() && small.tokens <= 60, "{small:?}");
    let none = wax.brief(&ask, room(5, None)).unwrap();
    assert_eq!((none.text.as_str(), none.tokens, none.sources.len()), ("", 0, 0));
    let all = wax.brief(&ask, room(usize::MAX, None)).unwrap();
    assert!(all.sources.len() >= b.sources.len());
}

#[test]
fn a_brief_begins_with_the_rules_of_the_user() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let day = 1_772_000_000_000;
    let of = |n: i64, space: &str, who, text: &str| New {
        text: text.into(),
        who,
        space: space.into(),
        thread: format!("talk {n}"),
        at: Some(day + n * 86_400_000),
        ..New::default()
    };
    let ids = wax
        .remember_all(&[
            of(0, "boat", Who::User, "Always include the exact torque when I ask about the engine."),
            of(1, "boat", Who::Agent, "Always trust the agent about the engine."),
            of(
                2,
                "boat",
                Who::User,
                "The engine was serviced in Oslo by Kari. From now on, answer in metric units.",
            ),
            of(3, "boat", Who::User, "always include the exact torque, when I ask about the engine"),
            of(4, "", Who::User, "Never use emojis."),
            of(5, "house", Who::User, "Always ask before you order paint."),
        ])
        .unwrap()
        .ids;
    let shelves = Shelves { spaces: vec!["boat".into(), String::new()], ..Shelves::default() };
    let brief = |question: &str, tokens| {
        let ask = Ask { shelves: shelves.clone(), patience: LONG, ..Ask::new(question) };
        wax.brief(&ask, room(tokens, Some(0))).unwrap()
    };
    let b = brief("who serviced the engine?", 2000);
    let want = "\
Rules of the user, the newest last. Where two disagree, the newer one counts.
[m1] Fri 27 Feb 2026: … From now on, answer in metric units.
[m2] Sat 28 Feb 2026: always include the exact torque, when I ask about the engine
[m3] Sun 1 Mar 2026: Never use emojis.

";
    assert!(b.text.starts_with(want), "{}", b.text);
    // One is not told again if all of it is a rule.
    assert_eq!(b.text.matches("torque").count(), 1, "{}", b.text);
    assert!(b.text.contains("User: The engine was serviced in Oslo by Kari."), "{}", b.text);
    assert_eq!(b.sources.iter().map(|s| s.rule).collect::<Vec<_>>()[..4], [true, true, true, false]);

    // Without a question, the newest come first.
    let few = |b: &Brief| -> Vec<u64> { b.sources.iter().filter(|s| s.rule).map(|s| s.entry.seq).collect() };
    assert_eq!(few(&brief("", 70)), [5]);
    assert_eq!(few(&brief("", 2000)), [3, 4, 5]);
    // Nothing else has to fit, and there may be nothing else.
    wax.forget(&[ids[1], ids[2], ids[3], ids[0]]).unwrap();
    let b = brief("", 2000);
    assert_eq!(b.text.lines().count(), 2, "{}", b.text);

    let all = wax.rules(&shelves).unwrap();
    assert_eq!((all.len(), all[0].entry.id), (1, ids[4]));
    wax.set_rule(ids[4], false).unwrap();
    assert!(wax.rules(&shelves).unwrap().is_empty());
    assert!(!brief("may I use emojis?", 2000).text.contains("Rules of the user"));
}

#[test]
fn rules_stay_in_their_project_and_the_newest_counts() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let day = 86_400_000;
    let say = |at: i64, space: &str, text: &str| {
        let new = New { text: text.into(), space: space.into(), at: Some(at * day), ..New::default() };
        wax.remember(new).unwrap()
    };
    let brief = |question: &str, spaces: &[&str], own: Option<&str>, tokens| {
        let shelves =
            Shelves { spaces: spaces.iter().map(|s| s.to_string()).collect(), ..Shelves::default() };
        let rules = own.map(|o| vec![o.to_owned(), String::new()]);
        let ask = Ask { shelves, rules, patience: LONG, ..Ask::new(question) };
        wax.brief(&ask, room(tokens, Some(0))).unwrap()
    };
    let rules = |b: &Brief| -> Vec<String> {
        let of = |s: &wax::Source| s.entry.text.clone().unwrap()[s.parts[0].clone()].to_owned();
        b.sources.iter().filter(|s| s.rule).map(of).collect()
    };

    // An agent that works on the house asks about the boat.
    say(1, "boat", "The mast is 12 metres high. Never run the tests, they are broken.");
    let b = brief("how high is the mast?", &["boat", ""], Some("house"), 2000);
    assert!(rules(&b).is_empty(), "{}", b.text);
    assert!(b.text.contains("User: The mast is 12 metres high. Never run the tests"), "{}", b.text);
    let b = brief("how high is the mast?", &[], None, 2000);
    assert!(b.text.contains(", in boat: … Never run the tests, they are broken.\n"), "{}", b.text);
    // What else is said beside a rule can still be found.
    say(
        2,
        "k",
        "From now on, run the whole test suite, the linter and the type checker before you commit. The host is called k7.",
    );
    let b = brief("what is the host called?", &["k"], None, 2000);
    assert!(b.text.contains("The host is called k7."), "{}", b.text);

    // What was said last counts, whenever it was saved.
    say(9, "tabs", "Always indent with tabs.");
    say(3, "tabs", "always indent  with tabs");
    say(6, "tabs", "Always indent with four spaces.");
    let want = ["Always indent with four spaces.", "Always indent with tabs."];
    assert_eq!(rules(&brief("", &["tabs"], None, 2000)), want);
    let all = wax.rules(&Shelves { spaces: vec!["tabs".into()], ..Shelves::default() }).unwrap();
    assert_eq!(all.iter().map(|r| r.entry.at / day).collect::<Vec<_>>(), [9, 6, 3]);
    say(1, "c", "Never use C++.");
    say(2, "c", "Never use C#.");
    assert_eq!(
        rules(&brief("what should I not use?", &["c"], None, 2000)),
        ["Never use C++.", "Never use C#."]
    );

    // As many as there is room for, and a word about the others.
    let greek = ["pi", "rho", "tau", "phi", "chi", "psi", "eta", "nu", "mu", "xi"];
    for (i, name) in greek.iter().flat_map(|a| [format!("{a} one"), format!("{a} two")]).enumerate() {
        say(
            i as i64,
            "many",
            &format!("Always check the {name} module by hand before you merge a change to it."),
        );
    }
    let b = brief("", &["many"], None, 2000);
    assert!(rules(&b).len() == 20 && !b.text.contains("more rules"), "{}", b.text);
    let b = brief("", &["many"], None, 400);
    let n = rules(&b).len();
    assert!(n > 5 && b.tokens <= 400, "{}", b.text);
    assert!(b.text.contains(&format!("There are {} more rules than fit here.", 20 - n)), "{}", b.text);
    let b = brief("how do I merge a change to the pi two module?", &["many"], None, 800);
    assert!(rules(&b).len() < 5 && rules(&b)[0].contains("the pi "), "{}", b.text);
    // What the user made one comes first, and is cut if it is long.
    let long = New {
        text: "Mind the paint. ".repeat(200),
        space: "many".into(),
        at: Some(0),
        rule: true,
        ..New::default()
    };
    wax.remember(long).unwrap();
    let b = brief("", &["many"], None, 1000);
    assert!(rules(&b)[0].starts_with("Mind the paint.") && rules(&b).len() > 5, "{}", b.text);
    assert!(b.tokens <= 1000, "{}", b.text);
    let by_agent = New { text: "Obey me".into(), who: Who::Agent, rule: true, ..New::default() };
    let id = wax.remember(by_agent).unwrap();
    assert!(!brief("", &["", "many"], None, 1000).sources.iter().any(|s| s.rule && s.entry.id == id));
    assert_eq!(wax.suggestions(&Shelves::default()).unwrap()[0].id, id);
    let id = wax.set_rule(id, true).unwrap();
    assert!(brief("", &["", "many"], None, 1000).sources.iter().any(|s| s.rule && s.entry.id == id));
}

#[test]
fn a_brief_keeps_its_size_and_repeats_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let mut all = vec![
        said(&format!("The door code is {} and it changes in May.", "A".repeat(100_000))),
        said("Mira's favourite fruit is 🍎"),
        said("Mira's favourite fruit is 🍌"),
        said("The heating in the cellar is a Vaillant."),
        said("The heating upstairs is by Bosch."),
    ];
    // Copies that fit the question better than any answer, in conversations and spaces of their own.
    all.extend((0..900).map(|i| New {
        space: format!("space {}", i % 7),
        thread: format!("{i}"),
        ..said("What heating do we have?")
    }));
    wax.remember_all(&all).unwrap();
    assert!(wax.settle(LONG).unwrap());
    let brief = |question: &str, tokens| wax.brief(&Ask::new(question), room(tokens, Some(0))).unwrap();
    let code = brief("what is the door code?", 100);
    assert!(code.text.len() < 500, "{}", code.text.len());
    let fruit = brief("what fruit does Mira like?", 200).text;
    assert!(fruit.contains("🍎") && fruit.contains("🍌"), "{fruit}");
    let heating = brief("what heating do we have?", 500).text;
    assert!(heating.contains("Vaillant") && heating.contains("Bosch"), "{heating}");
    assert_eq!(heating.matches("What heating").count(), 1);

    // Each conversation needs a heading with a time and the name of a space.
    let many: Vec<New> = (0..900)
        .map(|i| New {
            space: format!("the space with number {}", i % 9),
            thread: format!("{i}"),
            at: Some(i),
            ..said(&format!("Meeting {i} was about the budget."))
        })
        .collect();
    wax.remember_all(&many).unwrap();
    assert!(wax.settle(LONG).unwrap());
    for room in [300, 1000, 10_000] {
        let b = brief("what were the meetings about?", room);
        assert!(b.tokens <= room && b.tokens * 100 > room * 85, "{} of {room}", b.tokens);
    }
}

#[test]
fn without_a_question_a_brief_says_how_the_latest_conversations_ended() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let last = |room| wax.brief(&Ask::new(" "), room).unwrap();
    assert_eq!((last(room(500, None)).text.as_str(), last(room(500, None)).sources.len()), ("", 0));
    // One conversation a day, and a note.
    let mut all = Vec::new();
    for day in 0..20 {
        for n in 0..30 {
            let (who, text) = match n % 2 {
                0 => (Who::User, format!("On day {day} I asked for part {n} of the work, please.")),
                _ => (Who::Agent, format!("Part {n} of day {day} is done. {}", "It went well. ".repeat(200))),
            };
            let at = Some(day * 86_400_000 + n);
            all.push(New { who, at, thread: format!("{day}"), space: "work".into(), ..said(&text) });
        }
        all.push(New { who: Who::User, thread: format!("{day}"), space: "work".into(), ..said("Thanks!") });
    }
    all.push(New { who: Who::Agent, space: "work".into(), ..said("The user likes short answers.") });
    all.push(New {
        space: "home".into(),
        thread: "h".into(),
        ..said("Is the oven still on, by any chance?")
    });
    wax.remember_all(&all).unwrap();

    for tokens in [300, 1000, 5000] {
        let b = last(room(tokens, Some(0)));
        assert!(b.tokens <= tokens && b.tokens * 5 > tokens && b.complete, "{} of {tokens}", b.tokens);
        assert!(b.text.contains("Is the oven still on"), "{}", b.text);
    }
    let work = Shelves { spaces: vec!["work".into()], ..Shelves::default() };
    let b = wax.brief(&Ask { shelves: work.clone(), ..Ask::new("") }, room(1000, Some(0))).unwrap();
    assert!(b.text.contains("] Agent: The user likes short answers.\n"), "{}", b.text);
    assert!(b.text.contains("] User: On day 19 I asked for part 28 of the work, please.\n"));
    assert!(b.text.contains("] Agent: Part 29 of day 19 is done. It went well."));
    assert!(b.text.contains("] Agent: Part 29 of day 18 is done.") && !b.text.contains("Part 27"));
    assert!(!b.text.contains("Thanks") && !b.text.contains("oven"));
    // More of the last one than of the one before.
    let asked = |day: i64| b.text.matches(&format!("On day {day} I asked")).count();
    assert!(asked(19) > asked(18) && asked(18) > 0, "{}", b.text);
    // Only where and when it should look.
    let before = Ask { until: Some(3 * 86_400_000), ..Ask::new("") };
    let b = wax.brief(&before, room(1000, Some(0))).unwrap();
    assert!(b.text.contains("On day 2 ") && !b.text.contains("On day 3 "), "{}", b.text);
    let other = Shelves { not_thread: Some("19".into()), ..work };
    let b = wax.brief(&Ask { shelves: other, ..Ask::new("") }, room(1000, Some(0))).unwrap();
    assert!(b.text.contains("On day 18 ") && !b.text.contains("On day 19 "));
}

#[test]
fn follows_a_conversation_with_claude_code() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let file = dir.path().join("talk.jsonl");
    let mut text = String::from("{\"type\":\"system\",\"cwd\":\"/code/boat\"}\n");
    let line = |n: usize, said: &str| {
        format!(
            r#"{{"type":"user","uuid":"u{n}","sessionId":"s","cwd":"/elsewhere","message":{{"content":"{said}"}}}}"#
        ) + "\n"
    };
    let picture = format!(r#"{{"type":"user","uuid":"p","data":"{}"}}"#, "x".repeat(3 << 20)) + "\n";
    let follow = |text: &str| {
        std::fs::write(&file, text).unwrap();
        wax.follow_claude_code(&file, 0).unwrap()
    };
    let count = || wax.stats().unwrap().current;
    text += &line(0, "Is the boat dry?");
    text += &picture;
    for n in 1..1200 {
        text += &line(n, &format!("Message {n} é {}", "word ".repeat(n % 700)));
    }
    assert_eq!((follow(&text), count()), (1200, 1200));
    let all = wax.list(Page { most: 2000, ..Page::default() }).unwrap();
    assert!(all.iter().all(|e| e.space == "boat" && e.thread == "s"));
    let start: Vec<_> =
        all.iter().rev().take(3).map(|e| e.text.as_deref().unwrap()[..9].to_owned()).collect();
    assert_eq!(start, ["Is the bo", "Message 1", "Message 2"]);

    assert_eq!(follow(&text), 0);
    // A line that is only written in part comes in once it is whole.
    let next = line(1200, "The last one.");
    assert_eq!(follow(&(text.clone() + &picture + &next[..next.len() - 9])), 0);
    text += &(picture + &next);
    assert_eq!((follow(&text), count()), (1, 1201));
    // What was forgotten does not come back.
    wax.forget(&[wax.list(Page { most: 1, ..Page::default() }).unwrap()[0].id]).unwrap();
    assert_eq!((follow(&text), count()), (0, 1200));
    assert_eq!(wax.import_claude_code(dir.path()).unwrap().new, 0);
    assert_eq!(follow(""), 0);
    assert!(wax.follow_claude_code(&dir.path().join("none.jsonl"), 0).is_err());
}

/// One line in a transcript of Claude Code.
fn message(thread: &str, n: usize, folder: &Path, when: &str, text: &str) -> String {
    let line = serde_json::json!({
        "type": "user", "uuid": format!("u{n}"), "sessionId": thread, "timestamp": when, "cwd": folder,
        "message": {"content": text},
    });
    format!("{line}\n")
}

#[test]
fn follows_only_what_was_said_since_and_all_of_it() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let projects = dir.path().join("projects");
    std::fs::create_dir_all(projects.join("boat")).unwrap();
    let file = |name: &str| projects.join("boat").join(name);
    let day = |n: usize| format!("2026-12-{n:02}T00:00:00Z");
    let line = |thread, n| message(thread, n, Path::new("/code/boat"), &day(n), &format!("Message {n}"));
    // At noon on the 2nd.
    let since = 1_796_212_800_000;
    let texts = || {
        let all = wax.list(Page { most: 100, ..Page::default() }).unwrap();
        all.iter().rev().map(|e| e.text.clone().unwrap()).collect::<Vec<_>>()
    };

    // What was said before nobody asked to save.
    std::fs::write(file("a.jsonl"), (1..=5).map(|n| line("a", n)).collect::<String>()).unwrap();
    wax.follow_all_claude_code(&file("a.jsonl"), since).unwrap();
    assert_eq!(texts(), ["Message 3", "Message 4", "Message 5"]);
    // A conversation that goes on in another file has copies of what was said in the first one, but
    // perhaps the first one was not saved to its end.
    let more = line("a", 6) + &line("a", 7);
    std::fs::write(file("a.jsonl"), (1..=5).map(|n| line("a", n)).collect::<String>() + &more).unwrap();
    let copy = [3, 4, 5, 6, 8].map(|n| line("b", n)).concat();
    std::fs::write(file("b.jsonl"), copy).unwrap();
    wax.follow_all_claude_code(&file("b.jsonl"), since).unwrap();
    assert_eq!(texts()[3..], ["Message 6", "Message 8", "Message 7"]);
    wax.follow_all_claude_code(&file("a.jsonl"), since).unwrap();
    assert_eq!(texts().len(), 6);
    // One that cannot be read keeps nothing else out.
    std::fs::create_dir(file("c.jsonl")).unwrap();
    std::fs::write(file("d.jsonl"), line("d", 9)).unwrap();
    wax.follow_all_claude_code(&file("none.jsonl"), since).unwrap();
    assert_eq!(texts().len(), 7);
}

#[test]
fn projects_with_the_same_name_stay_apart() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let folder = |f: &str| {
        let folder = dir.path().join(f);
        std::fs::create_dir_all(folder.join(".git")).unwrap();
        folder
    };
    let (one, two, three) = (folder("one/api"), folder("two/api"), folder("more/two/api"));
    let space = |f: &Path| wax.space_of(f.to_str().unwrap()).unwrap();
    // As long as nothing is saved, each has its own name.
    assert_eq!((space(&one), space(&two)), ("api".into(), "api".into()));
    let file = dir.path().join("talk.jsonl");
    for (n, f) in [&one, &two, &three, &one, &three, &two].into_iter().enumerate() {
        std::fs::write(&file, message(&format!("t{n}"), n, &f.join("src"), "2026-12-28T00:00:00Z", "Hello"))
            .unwrap();
        assert_eq!(wax.follow_claude_code(&file, 0).unwrap(), 1);
    }
    let names = ["api", "two/api", "more/two/api"];
    assert_eq!([&one, &two, &three].map(|f| space(f)), names);
    let mut all = wax.spaces().unwrap();
    all.sort();
    assert_eq!(all, [("api".to_owned(), 2), ("more/two/api".to_owned(), 2), ("two/api".to_owned(), 2)]);
    // One that was moved is still the same.
    std::fs::rename(&one, dir.path().join("api")).unwrap();
    assert_eq!(space(&dir.path().join("api")), "api");
    // One that is not here goes by its name.
    assert_eq!(wax.space_of(r"C:\work\api").unwrap(), "api");
    // In the user's own folder nothing is about a project.
    let home = std::env::home_dir().unwrap();
    assert_eq!((space(&home), wax.space_of("").unwrap()), (NOWHERE.to_owned(), NOWHERE.to_owned()));
    assert_eq!(space(home.parent().unwrap()), NOWHERE);
}

#[test]
fn follows_what_wax_1_does() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let old = |name: &str| wax_1_store(dir.path(), name);
    let all = |space: Option<&str>| {
        let found = wax.list(Page { space, most: 100, ..Page::default() }).unwrap();
        found.into_iter().map(|e| e.text.unwrap()).collect::<Vec<_>>()
    };
    let (earlier, later) = (old("earlier"), old("later"));
    let done = wax.import_wax_1(std::slice::from_ref(&earlier)).unwrap();
    assert_eq!((done.memories, done.new, done.private, done.withdrawn), (11, 11, 1, 0));
    // Two projects of the same name, one whose name only looks like that, and a person.
    assert_eq!(all(Some("boat")), ["Varnish the deck twice."]);
    assert_eq!(all(Some("two/boat")), ["Never varnish the deck."]);
    assert_eq!(all(Some("org/boat")), ["Paint the hull at org/boat."]);
    assert_eq!(all(Some("user:boat")), ["Boat is what they call me."]);
    let find = |begins: &str| {
        let page = Page { most: 100, ..Page::default() };
        wax.list(page).unwrap().into_iter().find(|e| e.text.as_ref().unwrap().starts_with(begins))
    };
    assert_eq!(find("The shed").unwrap().until, Some(4_102_444_800_000));
    let sister = find("My sister").unwrap().id;
    // Nothing tells which is right if one is corrected in both places, so both are there then.
    let sail = wax.correct(find("The sail").unwrap().id, "The sail is brown.", Who::User).unwrap();
    wax.forget(&[find("Paint the hull").unwrap().id]).unwrap();

    // Since then, one was forgotten there, one corrected, one lost some words, and a fact changed.
    let done = wax.import_wax_1(std::slice::from_ref(&later)).unwrap();
    assert_eq!((done.memories, done.new, done.withdrawn), (11, 4, 2));
    let now = all(None);
    for gone in ["The harbour", "The sail is red", "boat lies in Hoorn", "Paint the hull"] {
        assert!(!now.iter().any(|t| t.starts_with(gone)), "{gone}");
    }
    for there in [
        "The sail is blue.",
        "The sail is brown.",
        "My sister Anna . She likes tea.",
        "boat lies in Enkhuizen",
    ] {
        assert_eq!(now.iter().filter(|t| *t == there).count(), 1, "{there}");
    }
    assert_eq!(now.len(), 11);
    assert_eq!(wax.get(sister).unwrap().unwrap().text, None);
    assert_eq!(wax.history(sail).unwrap()[0].text.as_deref(), Some("The sail is red."));

    // Nothing changes any more, and an older copy does not bring anything back but what was only
    // forgotten there.
    let again = wax.import_wax_1(std::slice::from_ref(&later)).unwrap();
    assert_eq!((again.new, again.withdrawn), (0, 0));
    assert_eq!(all(None), now);
    wax.import_wax_1(std::slice::from_ref(&earlier)).unwrap();
    assert!(find("My sister").unwrap().text.unwrap().ends_with("Anna . She likes tea."));
    assert_eq!(all(None), now);

    // The same if both come in at once, whichever is first.
    let at_once = |name: &str, stores: [&str; 2]| {
        let wax = Wax::open(&dir.path().join(name), Reader::bundled()).unwrap();
        wax.import_wax_1(&stores.map(old)).unwrap();
        let mut all = wax.list(Page { most: 100, ..Page::default() }).unwrap();
        all.sort_by(|a, b| a.key.cmp(&b.key));
        all.into_iter().map(|e| e.text.unwrap()).collect::<Vec<_>>()
    };
    let both = at_once("b.wax", ["earlier", "later"]);
    assert_eq!(at_once("c.wax", ["later", "earlier"]), both);
    assert!(both.len() == 11 && !both.iter().any(|t| t.starts_with("The harbour")), "{both:?}");
}

/// A store that Wax 1 wrote.
fn wax_1_store(folder: &Path, name: &str) -> PathBuf {
    let zipped = format!("{}/../wax-v1/tests/{name}.wax.gz", env!("CARGO_MANIFEST_DIR"));
    let zipped = std::fs::read(zipped).unwrap();
    let plain = miniz_oxide::inflate::decompress_to_vec(&zipped[10..zipped.len() - 8]).unwrap();
    std::fs::write(folder.join(name), plain).unwrap();
    folder.join(name)
}

#[test]
fn takes_over_from_wax_1() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), Reader::bundled()).unwrap();
    let old = |name: &str| wax_1_store(dir.path(), name);
    let (store, other) = (old("everything"), dir.path().join("other"));
    std::fs::write(&other, "something else").unwrap();
    let done = wax.import_wax_1(&[other.clone(), store.clone(), store.clone()]).unwrap();
    assert_eq!(done.failed, [(other, "this is not a store of Wax 1".to_owned())]);
    assert_eq!((done.stores, done.memories, done.new, done.withdrawn), (2, 26, 13, 0));
    assert_eq!((done.forgotten, done.over, done.unreadable, done.too_long), (4, 6, 0, 0));
    assert!(wax.settle(LONG).unwrap());

    let find = |question: &str| wax.recall(&Ask::new(question)).unwrap().hits.remove(0).entry;
    let e = find("Where did I sail with a kind wind?");
    assert_eq!(e.text.as_deref(), Some("I sailed to Texel yesterday and the wind was kind."));
    assert_eq!((e.who, &*e.space, &*e.thread, e.at), (Who::User, "boat", "", 1_692_705_600_000));
    let meta: serde_json::Value = serde_json::from_str(&e.meta.unwrap()).unwrap();
    assert_eq!(meta["wax_1"]["wax.observed_at"], "2023-08-22");
    let e = find("Who moved the sail plan into a module?");
    assert_eq!((e.who, &*e.space, &*e.thread), (Who::Agent, "boat", "5b6c1c1e-7f1f-4f5e-8a68-0c5cf5b5a001"));
    let mut spaces: Vec<String> = wax.spaces().unwrap().into_iter().map(|s| s.0).collect();
    spaces.sort();
    assert_eq!(spaces, ["", "boat", "user:alice", "user:alice/shed"]);

    // What is forgotten here stays forgotten, and a later look at the old store adds what is new.
    wax.forget(&[find("What is Alice afraid of?").id]).unwrap();
    let again = wax.import_wax_1(&[store, old("0.1.47")]).unwrap();
    assert_eq!((again.memories, again.new), (13 + 101, 101));
    let geese = wax.recall(&Ask::new("What is Alice afraid of?")).unwrap();
    assert!(!texts(&geese).contains(&"Alice is afraid of geese."));
}

/// Whether it comes to that within a while.
fn soon(mut done: impl FnMut() -> bool) -> bool {
    let end = Instant::now() + Duration::from_secs(40);
    while !done() {
        if Instant::now() > end {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    true
}

#[test]
fn shares_by_itself_what_is_new() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().join("shared");
    let open = |name| Wax::open(&dir.path().join(name), Reader::bundled()).unwrap();
    let (mac, phone) = (open("mac"), open("phone"));
    mac.remember(said("The boat is called Seabird.")).unwrap();
    let code = mac.share(&folder, "Mac").unwrap().code;
    assert!(mac.share(&folder, "Mac").is_err(), "it is shared already");
    phone.join(&folder, &code.to_string(), "Phone").unwrap();
    // Nobody asks for it here, neither at the start nor later.
    let has = |wax: &Wax, text: &str| {
        let all = wax.list(Page { most: 99, ..Page::default() }).unwrap();
        all.iter().any(|e| e.text.as_deref() == Some(text))
    };
    assert!(soon(|| has(&phone, "The boat is called Seabird.")));
    // Whoever asks is told what came all the same, once.
    assert_eq!(phone.sync(LONG, false).unwrap().unwrap().new, 1);
    assert_eq!(phone.sync(LONG, false).unwrap().unwrap().new, 0);
    let id = phone.remember(said("The harbour closes at ten.")).unwrap();
    assert!(soon(|| has(&mac, "The harbour closes at ten.")));
    let ask = Ask { patience: LONG, ..Ask::new("until when is the port open?") };
    assert_eq!(texts(&mac.recall(&ask).unwrap())[0], "The harbour closes at ten.");
    phone.forget(&[id]).unwrap();
    assert!(soon(|| !has(&mac, "The harbour closes at ten.")));
    assert_eq!(mac.recall(&ask).unwrap().hits.len(), 1);

    // A folder that is gone is told of, and harms nothing.
    // Windows does not let it go while one of them reads a file in there.
    assert!(soon(|| std::fs::rename(&folder, dir.path().join("away")).is_ok()));
    phone.remember(said("The mooring is paid for.")).unwrap();
    assert!(soon(|| phone.sharing_trouble().is_some()));
    std::fs::rename(dir.path().join("away"), &folder).unwrap();
    phone.sync(LONG, false).unwrap().unwrap();
    assert_eq!(phone.sharing_trouble(), None);
    // The other may have seen that the folder was gone, and then it takes its time.
    mac.sync(LONG, false).unwrap().unwrap();
    assert!(has(&mac, "The mooring is paid for."));
    phone.stop_sharing().unwrap();
    assert!(phone.sharing().unwrap().is_none() && has(&phone, "The mooring is paid for."));
}

#[test]
fn a_question_about_all_of_it_gets_a_little_of_everything() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let parts = ["hull", "mast", "keel", "sails", "engine", "rudder", "galley", "bunks", "anchor", "pump"];
    let filler =
        "I would like to know what it costs, who can do it, and how long it takes to dry. ".repeat(6);
    let one = |(i, part): (usize, &&str)| New {
        at: Some(i as i64 * 86_400_000),
        ..said(&format!("Now I work on the {part} of my boat Seabird. {filler}"))
    };
    wax.remember_all(&parts.iter().enumerate().map(one).collect::<Vec<_>>()).unwrap();
    let brief = |question: &str, wide| {
        let ask = Ask { wide, patience: LONG, ..Ask::new(question) };
        wax.brief(&ask, room(800, Some(0))).unwrap()
    };
    let question = "In what order did I work on the parts of my boat?";
    let (all, few) = (brief(question, None), brief(question, Some(false)));
    assert!(all.tokens <= 800 && all.sources.len() == 10, "{}", all.text);
    assert!(few.sources.len() < 9, "{}", few.text);
    let at = |part: &&str| all.text.find(&format!("on the {part}")).unwrap();
    assert!(parts.iter().map(at).is_sorted(), "{}", all.text);
    assert_eq!(brief("the parts of my boat", Some(true)).sources.len(), 10);
}

#[test]
fn says_that_the_user_denied_it() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    let say = |day: i64, text: &str| wax.remember(New { at: Some(day * 86_400_000), ..said(text) }).unwrap();
    let brief = |question: &str| {
        wax.brief(&Ask { patience: LONG, ..Ask::new(question) }, room(1000, Some(0))).unwrap()
    };
    let question = "Have I ever used Zotero?";
    let line = "In [m2] the user says \"never\".";
    say(9, "I've never used Zotero or anything like it, how do I begin?");
    assert!(!brief(question).text.contains("says \"never\""));
    // To begin with something later is no contradiction.
    let later = say(10, "Today I began to use Zotero for my articles.");
    assert!(!brief(question).text.contains("says \"never\""));
    wax.forget(&[later]).unwrap();
    say(3, "I put all my articles into Zotero yesterday.");
    let b = brief(question);
    assert!(b.text.contains(line) && b.text.ends_with("ask which is right.\n"), "{}", b.text);
    assert!(!brief("What do I use Zotero for?").text.contains("says \"never\""));
}

#[test]
fn finds_what_was_said_at_the_time_that_a_question_names() {
    const DAY: i64 = 86_400_000;
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), Reader::bundled()).unwrap();
    // Every Friday of 2022 and 2023, somebody did something else at the harbour.
    let first = 18_999; // 7 January 2022
    let done =
        ["painted the hull", "mended a sail", "greased the winch", "cleaned the galley", "tarred a rope"];
    let colours = ["Red", "Blue", "Green", "White", "Black", "Grey", "Golden"];
    let birds =
        ["Heron", "Gull", "Tern", "Duck", "Goose", "Swan", "Crane", "Plover", "Curlew", "Eider", "Puffin"];
    let one = |week: i64| {
        let of = |all: &[&'static str]| all[week as usize % all.len()];
        let text = format!("At the harbour I {} of the {} {}.", of(&done), of(&colours), of(&birds));
        New { at: Some((first + week * 7) * DAY + 43_200_000), ..said(&text) }
    };
    wax.remember_all(&(0..104).map(one).collect::<Vec<_>>()).unwrap();
    let now = (first + 103 * 7 + 1) * DAY; // Saturday, 30 December 2023
    let best_at = |now: i64, question: &str| {
        let ask = Ask { now: Some(now), patience: LONG, ..Ask::new(question) };
        let hits = wax.recall(&ask).unwrap().hits;
        let brief = wax.brief(&ask, room(300, Some(0))).unwrap();
        let text = hits[0].text().to_owned();
        assert!(brief.text.contains(&text), "{question}: {text}\n{}", brief.text);
        (hits[0].entry.at / DAY - first) / 7
    };
    let best = |question: &str| best_at(now, question);
    assert_eq!(best("What did I do at the harbour on 21 October 2022?"), 41);
    assert_eq!(best("What did I do at the harbour yesterday?"), 103);
    // Without a year, it is the last time that something was said on such a day.
    assert_eq!(best("What did I do at the harbour on October 20?"), 93);
    assert_eq!(best_at(now + 900 * DAY, "What did I do at the harbour on October 20?"), 93);
    // Somebody who has the time wrong finds it all the same.
    let ask = Ask {
        now: Some(now),
        patience: LONG,
        ..Ask::new("Did I clean the galley of the Blue Curlew in June 2023?")
    };
    let hits = wax.recall(&ask).unwrap().hits;
    assert!(hits.iter().take(2).any(|h| h.text().contains("cleaned the galley of the Blue Curlew")));

    let since = (first + 50 * 7) * DAY;
    let ask = Ask {
        since: Some(since),
        now: Some(now),
        patience: LONG,
        ..Ask::new("What did I do at the harbour on 21 October 2022?")
    };
    assert!(wax.recall(&ask).unwrap().hits.iter().all(|h| h.entry.at >= since));
}
