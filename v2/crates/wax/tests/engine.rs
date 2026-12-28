//! The whole of Wax with the real model.

use std::{
    path::Path,
    sync::{Arc, OnceLock},
    time::{Duration, Instant},
};
use wax::*;

/// The model, made from the files of Wax 1.
fn reader() -> Arc<Reader> {
    static READER: OnceLock<Arc<Reader>> = OnceLock::new();
    READER
        .get_or_init(|| {
            let here = Path::new(env!("CARGO_MANIFEST_DIR"));
            let sources = here.join("../../../Sources");
            let read = |p| std::fs::read(p).unwrap();
            let data = wax_model::pack::from_core_ml(
                &sources.join("WaxVectorSearchE5/Resources/e5-small-v2.mlmodelc"),
                &read(sources.join("WaxBertTokenizer/Resources/bert_tokenizer_vocab.txt")),
                &read(here.join("../wax-model/data/e5-small-v2.lean")),
            );
            let dir = tempfile::tempdir().unwrap();
            let file = dir.path().join("model.waxm");
            std::fs::write(&file, data.unwrap()).unwrap();
            // The file is mapped, so it stays readable once its name is gone.
            Reader::open(&file).unwrap()
        })
        .clone()
}
fn said(text: &str) -> New {
    New { text: text.into(), ..New::default() }
}
fn texts(a: &Answer) -> Vec<&str> {
    a.hits.iter().map(|h| h.entry.text.as_deref().unwrap()).collect()
}
const LONG: Duration = Duration::from_secs(120);

#[test]
fn finds_what_was_said_by_meaning_and_right_away() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(&dir.path().join("a.wax"), reader()).unwrap();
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

    let new = wax.correct(ids[3], "The quarterly review is now on Friday at noon.", Who::User).unwrap();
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
fn looks_only_where_it_is_told_to() {
    let dir = tempfile::tempdir().unwrap();
    let wax = Wax::open(dir.path(), reader()).unwrap();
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
    let wax = Wax::open(dir.path(), reader()).unwrap();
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
    Wax::open(dir.path(), reader()).unwrap().remember_all(&all).unwrap();
    let closing = begun.elapsed();
    let wax = Wax::open(dir.path(), reader()).unwrap();
    assert!(wax.settle(LONG).unwrap());
    let stats = wax.stats().unwrap();
    assert_eq!((stats.current, stats.unread, wax.check().unwrap()), (300, 0, 0));
    assert_eq!(wax.recall(&Ask { limit: 300, ..Ask::new("login ticket") }).unwrap().hits.len(), 300);
    assert!(closing < Duration::from_secs(30), "{closing:?}");
}

#[test]
fn two_programs_see_each_others_memories() {
    let dir = tempfile::tempdir().unwrap();
    let open = || Wax::open(dir.path(), reader()).unwrap();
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
