//! Encodes texts from standard input, separated by NUL bytes, and writes raw results for checks:
//! `encode <model.waxm> <ids out> <hidden out> [isa index]`. Prints the speed.
use std::{io::Read, path::Path, time::Instant};
use wax_model::*;

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let f = ModelFile::open(Path::new(&a[1])).unwrap();
    let vocab = f.any::<u8>("vocab").unwrap();
    let tok = Tokenizer::new(std::str::from_utf8(&vocab).unwrap());
    let mut enc = Encoder::load(&f).unwrap();
    if let Some(i) = a.get(4) {
        enc.set_isa(Isa::available()[i.parse::<usize>().unwrap()]);
    }
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text).unwrap();
    let (mut ids_out, mut hid_out) = (Vec::new(), Vec::new());
    let (mut s, mut x, mut tokens, mut spent) = (Scratch::default(), Vec::new(), 0, 0.0);
    let t0 = Instant::now();
    let all: Vec<Vec<u16>> = text
        .split('\0')
        .map(|t| {
            let mut ids = vec![tokenizer::START];
            ids.extend(tok.pieces(t).iter().map(|p| p.id));
            ids.truncate(MAX_LEN - 1);
            ids.push(tokenizer::END);
            ids
        })
        .collect();
    let split = t0.elapsed().as_secs_f64();
    for ids in &all {
        let t = Instant::now();
        enc.run(ids, &mut s, &mut x);
        spent += t.elapsed().as_secs_f64();
        tokens += ids.len();
        ids_out.extend((ids.len() as u32).to_le_bytes());
        ids_out.extend(ids.iter().flat_map(|i| i.to_le_bytes()));
        if a[3] != "-" {
            hid_out.extend(x.iter().flat_map(|v| v.to_le_bytes()));
        }
    }
    std::fs::write(&a[2], ids_out).unwrap();
    if a[3] != "-" {
        std::fs::write(&a[3], hid_out).unwrap();
    }
    println!(
        "{:?}: {} texts, {tokens} tokens, split {:.0} ms, {:.0} tokens/s, {:.2} ms a text",
        enc.isa(),
        all.len(),
        split * 1e3,
        tokens as f64 / spent,
        spent * 1e3 / all.len() as f64
    );
}
