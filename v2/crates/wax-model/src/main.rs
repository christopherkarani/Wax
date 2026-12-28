//! `pack-model <e5-small-v2.mlmodelc> <vocab.txt> <lean> <out.waxm>`: turns the Core ML copy of the
//! model that Wax 1 ships into the one file Wax 2 reads. The weights are copied, not rounded again.
//!
//! `pack-model lean <model.waxm> <out>` measures the lean, from texts on standard input separated by
//! NUL bytes. The model it reads may have any lean.

use std::{collections::HashMap, error::Error, fs, path::Path};
use wax_model::{DIM, LAYERS, Meaning, Model, Role, file::Builder};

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
    let src = Source::open(Path::new(model))?;
    let mut b = Builder::default();
    let matrix = |b: &mut Builder, to: &str, from: &str| -> Result<(), Box<dyn Error>> {
        let (w, s) = src.bytes_and_scales(&format!("{from}_weight_to_fp16_quantized"))?;
        b.i8s(&format!("{to}.w"), &w);
        b.f32s(&format!("{to}.s"), &s);
        Ok(())
    };
    let linear = |b: &mut Builder, to: &str, from: &str| -> Result<(), Box<dyn Error>> {
        matrix(b, to, from)?;
        b.f32s(&format!("{to}.b"), &src.floats(&format!("{from}_bias_to_fp16"))?);
        Ok(())
    };
    let norm = |b: &mut Builder, to: &str, from: &str| -> Result<(), Box<dyn Error>> {
        b.f32s(&format!("{to}.w"), &src.floats(&format!("{from}_weight_to_fp16"))?);
        b.f32s(&format!("{to}.b"), &src.floats(&format!("{from}_bias_to_fp16"))?);
        Ok(())
    };
    b.bytes("vocab", &fs::read(vocab)?);
    let lean: Vec<f32> = fs::read(lean)?.as_chunks::<4>().0.iter().map(|c| f32::from_le_bytes(*c)).collect();
    let (words, whole) =
        lean.split_at_checked(DIM).filter(|x| x.1.len() == DIM).ok_or("the lean has the wrong size")?;
    b.f32s("lean.words", words);
    b.f32s("lean.whole", whole);
    matrix(&mut b, "words", "model_embeddings_word_embeddings")?;
    matrix(&mut b, "places", "model_embeddings_position_embeddings")?;
    // Every token is of the first kind, so only that row is kept.
    b.f32s("kind", &src.floats("model_embeddings_token_type_embeddings_weight_to_fp16")?[..DIM]);
    norm(&mut b, "norm", "model_embeddings_LayerNorm")?;
    for i in 0..LAYERS {
        let from = format!("model_encoder_layer_{i}");
        linear(&mut b, &format!("{i}.q"), &format!("{from}_attention_self_query"))?;
        linear(&mut b, &format!("{i}.k"), &format!("{from}_attention_self_key"))?;
        linear(&mut b, &format!("{i}.v"), &format!("{from}_attention_self_value"))?;
        linear(&mut b, &format!("{i}.join"), &format!("{from}_attention_output_dense"))?;
        norm(&mut b, &format!("{i}.join_norm"), &format!("{from}_attention_output_LayerNorm"))?;
        linear(&mut b, &format!("{i}.widen"), &format!("{from}_intermediate_dense"))?;
        linear(&mut b, &format!("{i}.narrow"), &format!("{from}_output_dense"))?;
        norm(&mut b, &format!("{i}.narrow_norm"), &format!("{from}_output_LayerNorm"))?;
    }
    let data = b.finish();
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

/// A compiled Core ML model: a text program that names each array and where it starts in one file.
struct Source {
    blob: Vec<u8>,
    at: HashMap<String, Vec<usize>>,
}

impl Source {
    fn open(dir: &Path) -> Result<Self, Box<dyn Error>> {
        let mut at = HashMap::new();
        for line in fs::read_to_string(dir.join("model.mil"))?.lines().filter(|l| l.contains("BLOBFILE")) {
            let name = between(line, "[name = string(\"", "\")").ok_or("an array has no name")?;
            let starts = line
                .match_indices("offset = uint64(")
                .map(|(i, m)| line[i + m.len()..].split(')').next().unwrap_or("").parse())
                .collect::<Result<Vec<usize>, _>>()?;
            at.insert(name.to_owned(), starts);
        }
        Ok(Self { blob: fs::read(dir.join("weights/weight.bin"))?, at })
    }

    /// Each array has a small header: a marker, its type, its size, then where its bytes are.
    fn raw(&self, name: &str, nth: usize) -> Result<&[u8], Box<dyn Error>> {
        let missing = || format!("{name} is missing");
        let at = *self.at.get(name).and_then(|v| v.get(nth)).ok_or_else(missing)?;
        let head = self.blob.get(at..at + 24).ok_or_else(missing)?;
        if head[..4] != 0xDEAD_BEEFu32.to_le_bytes() {
            return Err(format!("{name} has no marker").into());
        }
        let size = u64::from_le_bytes(head[8..16].try_into()?) as usize;
        let start = u64::from_le_bytes(head[16..24].try_into()?) as usize;
        Ok(self.blob.get(start..start + size).ok_or_else(missing)?)
    }
    fn floats(&self, name: &str) -> Result<Vec<f32>, Box<dyn Error>> {
        Ok(halves(self.raw(name, 0)?))
    }
    fn bytes_and_scales(&self, name: &str) -> Result<(Vec<i8>, Vec<f32>), Box<dyn Error>> {
        Ok((self.raw(name, 0)?.iter().map(|&b| b as i8).collect(), halves(self.raw(name, 1)?)))
    }
}

fn between<'a>(s: &'a str, a: &str, b: &str) -> Option<&'a str> {
    let s = &s[s.find(a)? + a.len()..];
    Some(&s[..s.find(b)?])
}

/// 16-bit floats to 32-bit, exactly.
fn halves(b: &[u8]) -> Vec<f32> {
    let one = |h: u16| {
        let sign = if h & 0x8000 != 0 { -1.0 } else { 1.0 };
        let (e, m) = ((h >> 10 & 31) as i32, (h & 1023) as f32);
        sign * match e {
            0 => m * 2f32.powi(-24),
            31 => f32::INFINITY,
            _ => (1.0 + m / 1024.0) * 2f32.powi(e - 15),
        }
    };
    b.as_chunks::<2>().0.iter().map(|c| one(u16::from_le_bytes(*c))).collect()
}
