//! How quick a large store is: `scale <new folder> <memories>`.
//!
//! The model reads the first 4,000 made-up memories. All others have the codes of one of these with
//! a few bits changed, because reading a million would take most of an hour. Everything else is what
//! an app does.

use std::time::{Duration, Instant};
use wax::{Ask, New, Reader, Wax};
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

fn main() -> wax::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    let (folder, count): (_, usize) = (args[1].as_ref(), args[2].parse().expect("a number"));
    let reader = Reader::bundled();
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
    let store = Store::open(folder, reader.codes())?;
    let mut r = Rng(1);
    let first: Vec<String> = (0..READ).map(|i| text(&mut r, i)).collect();
    let texts: Vec<Todo> = first.iter().map(|t| Todo { seq: 0, text: t.clone(), from: 0 }).collect();
    let ready: Vec<Vec<Ready>> =
        reader.read(&texts, threads, || false).into_iter().map(|r| r.read.passages).collect();

    let mut next = 0;
    for step in [count / 100, count / 10, count] {
        let start = Instant::now();
        while next < step {
            let n = 2000.min(step - next);
            let which: Vec<usize> = (0..n).map(|_| r.below(READ)).collect();
            let new = |(i, &w): (usize, &usize)| New {
                text: format!("{} ({})", first[w], next + i),
                space: format!("project {}", r.below(50)),
                thread: format!("{}", (next + i) / 40),
                ..New::default()
            };
            store.save(&which.iter().enumerate().map(new).collect::<Vec<_>>())?;
            let todo = store.todo(0..=u64::MAX, usize::MAX, false, |_, _| true)?;
            let changed = |w: usize| -> Vec<Ready> {
                let mut passages = ready[w].clone();
                for p in &mut passages {
                    for code in p.codes.iter_mut().chain([&mut p.vector]) {
                        (0..12).for_each(|_| code[r.below(6)] ^= 1 << r.below(64));
                    }
                }
                passages
            };
            let codes = which.iter().copied().map(changed);
            let read = |(t, passages): (&Todo, Vec<Ready>)| Read {
                seq: t.seq,
                to: passages.len(),
                passages,
                ..Read::default()
            };
            store.done(&todo.iter().zip(codes).map(read).collect::<Vec<_>>(), None)?;
            while store.tidy()? {}
            next += n;
        }
        let saving = start.elapsed();
        let wax = Wax::open(folder, reader.clone())?;
        wax.settle(Duration::from_secs(600))?;
        let opening = Instant::now();
        let wax2 = Wax::open(folder, reader.clone())?;
        wax2.recall(&Ask::new("first"))?;
        let opening = opening.elapsed();
        let (mut all, mut search) = (Vec::new(), Vec::new());
        for i in 0..200 {
            let q = text(&mut r, i).replace("number", "what about");
            let start = Instant::now();
            search.push(wax.recall(&Ask::new(q))?.took.searching);
            all.push(start.elapsed());
        }
        all.sort();
        search.sort();
        let mut saves: Vec<_> = (0..50)
            .map(|i| {
                let start = Instant::now();
                wax.remember(New { text: format!("One more, {i}."), ..New::default() })
                    .map(|_| start.elapsed())
            })
            .collect::<wax::Result<_>>()?;
        saves.sort();
        let s = wax.stats()?;
        println!(
            "{:>9} memories in {} files: question {:.1?} (95% {:.1?}), of which search {:.1?} (95% {:.1?}); \
             save {:.1?}; open and first question {:.0?}; {:.2} kB each; made in {:.0?}",
            s.current,
            s.segments,
            all[100],
            all[190],
            search[100],
            search[190],
            saves[25],
            opening,
            (s.log_bytes + s.index_bytes) as f64 / s.current as f64 / 1000.0,
            saving,
        );
    }
    Ok(())
}
