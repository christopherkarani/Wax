//! `pack-model <e5-small-v2.mlmodelc> <vocab.txt> <lean> <out.waxm>`: turns the Core ML copy of the
//! model that Wax 1 ships into the one file Wax 2 reads. The weights are copied, not rounded again.
//!
//! `pack-model lean <model.waxm> <out>` measures the lean, from texts on standard input separated by
//! NUL bytes. The model it reads may have any lean.

use std::{error::Error, fs, path::Path};
use wax_model::{DIM, Meaning, Model, Role};

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = std::env::args().collect();
    let [_, model, vocab, lean, out] = &args[..] else {
        if let [_, command, model, out] = &args[..]
            && command == "lean"
        {
            return measure_lean(model, out);
        }
        return Err("usage: pack-model <e5-small-v2.mlmodelc> <vocab.txt> <lean> <out.waxm>".into());
    };
    let read = |p: &str| fs::read(p).map_err(|e| format!("{p}: {e}"));
    let data = wax_model::pack::from_core_ml(Path::new(model), &read(vocab)?, &read(lean)?)?;
    // In one step, because a program may have the old file open and mapped.
    let part = format!("{out}.part");
    fs::write(&part, &data)?;
    fs::rename(&part, out)?;
    println!("{out}: {:.1} MB", data.len() as f64 / 1e6);
    Ok(())
}

/// Averages the model's numbers over many texts, on every core.
fn measure_lean(model: &str, out: &str) -> Result<(), Box<dyn Error>> {
    let model = Model::open(Path::new(model))?;
    let texts = std::io::read_to_string(std::io::stdin())?;
    let texts: Vec<&str> = texts.split('\0').collect();
    let cores = std::thread::available_parallelism()?.get();
    let sums: Vec<([f64; 2 * DIM], usize)> = std::thread::scope(|s| {
        let work = |first: usize| {
            let (mut sum, mut pieces, mut m) = ([0f64; 2 * DIM], 0, Meaning::default());
            for t in texts.iter().skip(first).step_by(cores) {
                model.read_plain(Role::Passage, &model.tokenizer.pieces(t), &mut m);
                let rows = m.words.chunks_exact(DIM);
                pieces += rows.len();
                rows.for_each(|r| sum[..DIM].iter_mut().zip(r).for_each(|(s, x)| *s += *x as f64));
                sum[DIM..].iter_mut().zip(&m.whole).for_each(|(s, x)| *s += *x as f64);
            }
            (sum, pieces)
        };
        let all: Vec<_> = (0..cores).map(|i| s.spawn(move || work(i))).collect();
        all.into_iter().map(|t| t.join().expect("reading does not panic")).collect()
    });
    let pieces: usize = sums.iter().map(|s| s.1).sum();
    let mean = |i: usize| {
        let n = if i < DIM { pieces } else { texts.len() };
        (sums.iter().map(|s| s.0[i]).sum::<f64>() / n as f64) as f32
    };
    fs::write(out, (0..2 * DIM).flat_map(|i| mean(i).to_le_bytes()).collect::<Vec<u8>>())?;
    println!("{out}: from {} texts, {pieces} word pieces", texts.len());
    Ok(())
}
