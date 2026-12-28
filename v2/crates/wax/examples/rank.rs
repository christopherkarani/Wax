//! Ranks saved texts for benchmark questions, to be scored by `Benchmarks/`.
//!
//! `rank <model.waxm> <jobs.jsonl> <out.jsonl> [most pieces in a passage] [pieces shared]`
//!
//! Each line of the jobs is `{"docs": [{"id", "text"}], "queries": [{"qid", "query"}]}`, or has its
//! one `qid` and `query` beside `docs`. Each line written is `{"qid", "ranked": [ids]}`.
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::Write,
    path::Path,
    sync::{Arc, atomic::*},
    time::Instant,
};
use wax::{
    core::{
        index::{Asked, Filter, Limits, Part, search},
        passage::Cut,
        segment::{Aligned, Passage, Segment},
    },
    model::{Meaning, Model},
    reader::{Reader, Ready},
};

fn each<T: Send + Default + Clone>(n: usize, f: impl Fn(usize, &mut Meaning) -> T + Sync) -> Vec<T> {
    let next = AtomicUsize::new(0);
    let cores = std::thread::available_parallelism().unwrap().get();
    let mut out = vec![T::default(); n];
    let parts: Vec<Vec<(usize, T)>> = std::thread::scope(|s| {
        let work = || {
            let (mut m, mut got) = (Meaning::default(), Vec::new());
            loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                if i >= n {
                    return got;
                }
                got.push((i, f(i, &mut m)));
            }
        };
        let all: Vec<_> = (0..cores).map(|_| s.spawn(work)).collect();
        all.into_iter().map(|t| t.join().unwrap()).collect()
    });
    parts.into_iter().flatten().for_each(|(i, x)| out[i] = x);
    out
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let number = |i: usize, or: usize| a.get(i).map_or(or, |x| x.parse().unwrap());
    let cut = Cut { most: number(4, Cut::default().most), shared: number(5, Cut::default().shared) };
    let reader = Reader::new(Model::open(Path::new(&a[1])).unwrap(), cut);
    let jobs: Vec<Value> =
        std::fs::read_to_string(&a[2]).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect();

    // The same text often appears in many jobs, so each is read once.
    let mut texts: Vec<&str> = Vec::new();
    let mut known: HashMap<&str, usize> = HashMap::new();
    for d in jobs.iter().flat_map(|j| j["docs"].as_array().unwrap()) {
        let t = d["text"].as_str().unwrap();
        known.entry(t).or_insert_with(|| {
            texts.push(t);
            texts.len() - 1
        });
    }
    let t0 = Instant::now();
    let ready: Vec<Vec<Ready>> =
        each(texts.len(), |i, m| reader.passages(texts[i]).iter().map(|p| reader.passage(p, m)).collect());
    let pieces: usize = ready.iter().flatten().map(|r| r.pieces.len()).sum();
    let spent = t0.elapsed().as_secs_f64();
    eprintln!("{} texts, {pieces} word pieces, {:.0} a second", texts.len(), pieces as f64 / spent);

    let lines = each(jobs.len(), |i, m| {
        let docs = jobs[i]["docs"].as_array().unwrap();
        let passages: Vec<Passage> = docs
            .iter()
            .enumerate()
            .flat_map(|(entry, d)| ready[known[d["text"].as_str().unwrap()]].iter().map(move |r| (entry, r)))
            .map(|(entry, r)| Passage {
                entry: entry as u64,
                start: r.span.start,
                end: r.span.end,
                shelf: 0,
                at: 0,
                vector: r.vector,
                pieces: &r.pieces,
                codes: &r.codes,
            })
            .collect();
        let data = Segment::build(&passages, reader.model().tokenizer.len(), reader.model().id());
        let segment = Segment::open(Arc::new(Aligned::new(&data))).unwrap();
        let parts = [Part { segment: &segment, gone: &[] }];
        let one = [json!({"qid": jobs[i]["qid"], "query": jobs[i]["query"]})];
        let questions = jobs[i]["queries"].as_array().map_or(&one[..], |q| q);
        let mut out = String::new();
        for q in questions {
            let asked = reader.question(q["query"].as_str().unwrap(), m);
            let asked = Asked::new(&parts, &asked).expect("a question has words in it");
            let found = search(&parts, &asked, &Filter::default(), Limits::default());
            let ranked: Vec<&Value> = found.iter().map(|f| &docs[f.entry as usize]["id"]).collect();
            out += &format!("{}\n", json!({"qid": q["qid"], "ranked": ranked}));
        }
        out
    });
    std::fs::File::create(&a[3]).unwrap().write_all(lines.concat().as_bytes()).unwrap();
}
