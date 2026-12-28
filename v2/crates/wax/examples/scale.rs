//! How quick a large store is: `scale <folder> <memories> [<store> <questions>]`.
//!
//! The model reads the first 4,000 made-up memories. All others have the codes of one of these with
//! a few bits changed, because reading a million would take hours. Everything else is what an app
//! does.
//!
//! With another store, such as the one that `bench/run.py` makes of LongMemEval, the memories are
//! those in it, over and over: the first time as they are, and then with a few words and bits changed. The
//! questions are lines of a file, each with a space and a tab before it. Once the folder has as many
//! memories as asked for, it is only measured.

use std::time::{Duration, Instant};
use wax::{Ask, New, Page, Reader, Room, Shelves, Wax};
use wax_store::{Read, Ready, Store, Todo};

const READ: usize = 4000;

/// The same made-up memories every time.
struct Rng(u64);
impl Rng {
    fn below(&mut self, n: usize) -> usize {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        (self.0 >> 33) as usize % n
    }
}

fn text(r: &mut Rng, i: usize) -> String {
    const WHO: [&str; 12] = [
        "Priya", "Tomás", "Mina", "Leo", "Farah", "Ravi", "Sofia", "Jonas", "Aiko", "Omar", "Ingrid", "Kwame",
    ];
    const DID: [&str; 10] = [
        "moved",
        "fixed",
        "ordered",
        "lost",
        "found",
        "painted",
        "sold",
        "borrowed",
        "cancelled",
        "reviewed",
    ];
    const WHAT: [&str; 16] = [
        "bicycle",
        "invoice",
        "database",
        "kitchen table",
        "contract",
        "printer",
        "garden gate",
        "login page",
        "train ticket",
        "guitar",
        "backup drive",
        "recipe",
        "microphone",
        "test suite",
        "lamp",
        "passport",
    ];
    const WHERE: [&str; 8] =
        ["Lisbon", "the office", "the cabin", "Hamburg", "the cellar", "Nairobi", "the library", "Oslo"];
    const WHY: [&str; 6] = [
        "because the old one stopped working",
        "before the visit of the auditors",
        "after a long discussion",
        "and wants to talk about the costs",
        "but nobody has checked it yet",
        "so the plan for spring changes",
    ];
    let mut pick = |from: &[&'static str]| from[r.below(from.len())];
    let (who, did, what, place, why) = (pick(&WHO), pick(&DID), pick(&WHAT), pick(&WHERE), pick(&WHY));
    format!("{who} {did} the {what} in {place} {why}, number {i}.")
}

/// Memories that the model has read already.
enum Source {
    MadeUp(Vec<(String, Vec<Ready>)>),
    Real { store: Box<Store>, last: u64 },
}

impl Source {
    fn made_up(reader: &Reader, threads: usize, r: &mut Rng) -> Self {
        let first: Vec<String> = (0..READ).map(|i| text(r, i)).collect();
        let texts: Vec<Todo> = first.iter().map(|t| Todo { seq: 0, text: t.clone(), from: 0 }).collect();
        let read = reader.read(&texts, threads, || false).into_iter().map(|r| r.read.passages);
        Self::MadeUp(first.into_iter().zip(read).collect())
    }

    /// The next `n`, of which the first is number `next`.
    fn take(&self, next: usize, n: usize, r: &mut Rng) -> wax::Result<Vec<(New, Vec<Ready>)>> {
        match self {
            Self::MadeUp(all) => {
                let one = |i| {
                    let (text, passages) = &all[r.below(READ)];
                    let new = New {
                        text: format!("{text} ({i})"),
                        space: format!("project {}", r.below(50)),
                        thread: format!("{}", i / 40),
                        ..New::default()
                    };
                    (new, changed(passages, r))
                };
                Ok((next..next + n).map(one).collect())
            }
            Self::Real { store, last } => {
                let (round, from) = (next as u64 / last, next as u64 % last);
                let seqs: Vec<u64> = (from + 1..=(from + n as u64).min(*last)).collect();
                let view = store.view()?;
                let parts = view.parts();
                let mut all = Vec::new();
                for e in store.entries(&seqs)?.into_iter().filter(|e| e.current) {
                    let segment = parts.iter().map(|p| p.segment).find(|s| !s.find(e.seq).is_empty());
                    let passages: Vec<Ready> = segment.map_or(Vec::new(), |s| {
                        s.find(e.seq)
                            .map(|i| s.passage(i))
                            .map(|p| Ready {
                                start: p.start,
                                end: p.end,
                                vector: p.vector,
                                pieces: p.pieces.to_vec(),
                                coded: p.coded.to_vec(),
                                codes: p.codes.to_vec(),
                            })
                            .collect()
                    });
                    let again = |name: String| if round == 0 { name } else { format!("{name}/{round}") };
                    let new = New {
                        text: e.text.unwrap_or_default(),
                        space: again(e.space),
                        thread: again(e.thread),
                        who: e.who,
                        at: Some(e.at),
                        ..New::default()
                    };
                    all.push((new, if round == 0 { passages } else { changed(&passages, r) }));
                }
                Ok(all)
            }
        }
    }
}

/// The same passages with other codes, as if about something similar.
fn changed(passages: &[Ready], r: &mut Rng) -> Vec<Ready> {
    let mut passages = passages.to_vec();
    for p in &mut passages {
        for code in p.codes.iter_mut().chain([&mut p.vector]) {
            (0..12).for_each(|_| code[r.below(6)] ^= 1 << r.below(64));
        }
        // One in ten of its words, too, or a brief would take it for a copy.
        let n = p.pieces.len();
        (0..n.div_ceil(10)).for_each(|_| p.pieces[r.below(n)] = p.pieces[r.below(n)]);
    }
    passages
}

/// Half of them are quicker than the first, and 95% than the second.
fn typical(mut all: Vec<Duration>) -> String {
    all.sort();
    format!("{:.1?} (95% {:.1?})", all[all.len() / 2], all[all.len() * 95 / 100])
}

fn main() -> wax::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    let (folder, count): (_, usize) = (args[1].as_ref(), args[2].parse().expect("a number"));
    let reader = Reader::bundled();
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
    let store = Store::open(folder, reader.codes())?;
    let mut r = Rng(1);
    let (source, questions) = if let [_, _, _, from, questions] = &args[..] {
        let store = Store::open(from.as_ref(), reader.codes())?;
        let last = store.last()?;
        let line = |l: &str| l.split_once('\t').map(|(space, q)| (space.to_owned(), q.to_owned()));
        let lines = std::fs::read_to_string(questions)?;
        (Source::Real { store: Box::new(store), last }, lines.lines().filter_map(line).collect())
    } else {
        let source = Source::made_up(&reader, threads, &mut r);
        let ask = |i| (format!("project {}", i % 50), text(&mut r, i).replace("number", "what about"));
        (source, (0..200).map(ask).collect::<Vec<_>>())
    };

    let mut next = store.last()? as usize;
    for step in [count / 100, count / 10, count] {
        if step < next && step < count {
            continue;
        }
        let start = Instant::now();
        while next < step {
            let (new, codes): (Vec<_>, Vec<_>) =
                source.take(next, 2000.min(step - next), &mut r)?.into_iter().unzip();
            store.save(&new)?;
            let todo = store.todo(0..=u64::MAX, usize::MAX, false, |_, _| true)?;
            let read = |(t, passages): (&Todo, Vec<Ready>)| Read {
                seq: t.seq,
                to: passages.len(),
                passages,
                ..Read::default()
            };
            store.done(&todo.iter().zip(codes).map(read).collect::<Vec<_>>(), None)?;
            while store.tidy()? {}
            next += new.len();
        }
        let made = start.elapsed();
        measure(folder, &reader, &questions, made)?;
    }
    Ok(())
}

fn measure(
    folder: &std::path::Path,
    reader: &std::sync::Arc<Reader>,
    questions: &[(String, String)],
    made: Duration,
) -> wax::Result<()> {
    let opening = Instant::now();
    let wax = Wax::open(folder, reader.clone())?;
    wax.recall(&Ask::new("first"))?;
    let opening = opening.elapsed();
    wax.settle(Duration::from_secs(600))?;
    let s = wax.stats()?;
    println!(
        "{} memories in {} files: open and first question {opening:.0?}; {:.2} kB each; made in {made:.0?}",
        s.current,
        s.segments,
        (s.log_bytes + s.index_bytes) as f64 / s.current as f64 / 1000.0,
    );
    for everywhere in [true, false] {
        let (mut all, mut read, mut search, mut fetch) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
        for (space, q) in questions {
            let spaces = if everywhere { Vec::new() } else { vec![space.clone()] };
            let ask = Ask { shelves: Shelves { spaces, ..Shelves::default() }, ..Ask::new(q) };
            let start = Instant::now();
            let took = wax.recall(&ask)?.took;
            all.push(start.elapsed());
            read.push(took.reading);
            search.push(took.searching);
            fetch.push(took.fetching);
        }
        println!(
            "  question {}: {}; reading it {}, search {}, texts {}",
            if everywhere { "everywhere" } else { "in one space" },
            typical(all),
            typical(read),
            typical(search),
            typical(fetch),
        );
    }
    for everywhere in [true, false] {
        let (mut all, mut search, mut choose) = (Vec::new(), Vec::new(), Vec::new());
        for (space, q) in questions {
            let spaces = if everywhere { Vec::new() } else { vec![space.clone()] };
            let ask = Ask { shelves: Shelves { spaces, ..Shelves::default() }, ..Ask::new(q) };
            let start = Instant::now();
            let took = wax.brief(&ask, Room { tokens: 4000, ..Room::default() })?.took;
            all.push(start.elapsed());
            search.push(took.searching);
            choose.push(took.fetching);
        }
        println!(
            "  brief {}: {}; search {}, choosing {}",
            if everywhere { "everywhere" } else { "in one space" },
            typical(all),
            typical(search),
            typical(choose),
        );
    }
    let save = |i| {
        let start = Instant::now();
        wax.remember(New { text: format!("One more, {i}."), ..New::default() }).map(|_| start.elapsed())
    };
    println!("  save: {}", typical((0..50).map(save).collect::<wax::Result<_>>()?));
    let (space, from) = (&questions[0].0, s.current / 2);
    let once = |name: &str, f: &dyn Fn() -> wax::Result<usize>| -> wax::Result<()> {
        let start = Instant::now();
        let n = f()?;
        println!("  {name}: {:.1?} ({n})", start.elapsed());
        Ok(())
    };
    let latest = |spaces: Vec<String>| {
        let ask = Ask { shelves: Shelves { spaces, ..Shelves::default() }, ..Ask::new("") };
        Ok(wax.brief(&ask, Room { tokens: 2000, ..Room::default() })?.sources.len())
    };
    once("the latest in one space", &|| latest(vec![space.clone()]))?;
    once("the latest everywhere", &|| latest(Vec::new()))?;
    once("a page of the list", &|| Ok(wax.list(Page { most: 100, ..Page::default() })?.len()))?;
    once("all spaces", &|| Ok(wax.spaces()?.len()))?;
    once("statistics", &|| Ok(wax.stats()?.current as usize))?;
    let old = wax.list(Page { most: 1, before: Some(from), ..Page::default() })?;
    let old: Vec<_> = old.iter().map(|e| e.id).collect();
    once("forgetting one from the middle", &|| Ok(wax.forget(&old)?.complete as usize))?;
    // Otherwise the next step would take these for its own.
    wax.settle(Duration::from_secs(600))?;
    Ok(())
}
