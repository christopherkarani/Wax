//! Makes the model file from the copy of the model that Wax 1 ships.

use crate::{DIM, LAYERS, file::Builder};
use std::{collections::HashMap, error::Error, fs, path::Path};

/// `model` is the `e5-small-v2.mlmodelc` folder. The weights are copied, not rounded again.
pub fn from_core_ml(model: &Path, vocab: &[u8], lean: &[u8]) -> Result<Vec<u8>, Box<dyn Error>> {
    let src = Source::open(model)?;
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
    b.bytes("vocab", vocab);
    let lean: Vec<f32> = lean.as_chunks::<4>().0.iter().map(|c| f32::from_le_bytes(*c)).collect();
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
    Ok(b.finish())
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
