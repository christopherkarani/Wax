//! e5-small-v2: a 12-layer BERT with 384 numbers per token, run from its 8-bit weights.

use crate::{
    file::{Array, ModelError, ModelFile},
    kernels::{self, Kernel, TR, WR},
};

pub const DIM: usize = 384;
pub const LAYERS: usize = 12;
const HEADS: usize = 12;
const HEAD: usize = DIM / HEADS;
const WIDE: usize = 1536;
/// The longest input the model accepts, markers included.
pub const MAX_LEN: usize = 512;

/// A weight matrix stored as `outputs` rows of bytes, each with its own scale.
struct Linear {
    w: Array<i8>,
    scale: Vec<f32>,
    /// `128 * sum(row)`: undoes the +128 the kernels need on their unsigned side.
    shift: Vec<i32>,
    bias: Array<f32>,
    inputs: usize,
}

struct Norm {
    w: Array<f32>,
    b: Array<f32>,
}

struct Layer {
    q: Linear,
    k: Linear,
    v: Linear,
    join: Linear,
    join_norm: Norm,
    widen: Linear,
    narrow: Linear,
    narrow_norm: Norm,
}

pub struct Encoder {
    words: Array<i8>,
    word_scale: Array<f32>,
    places: Array<i8>,
    place_scale: Array<f32>,
    kind: Array<f32>,
    norm: Norm,
    layers: Vec<Layer>,
    isa: Isa,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Isa {
    Portable,
    #[cfg(target_arch = "x86_64")]
    Avx2,
    #[cfg(target_arch = "x86_64")]
    Avx512Vnni,
    #[cfg(target_arch = "aarch64")]
    DotProd,
    #[cfg(all(target_family = "wasm", target_feature = "simd128"))]
    Simd128,
}

impl Isa {
    /// Every instruction set this CPU can run, the fastest last.
    pub fn available() -> Vec<Isa> {
        #[allow(unused_mut)]
        let mut all = vec![Isa::Portable];
        #[cfg(target_arch = "x86_64")]
        {
            if is_x86_feature_detected!("avx2") {
                all.push(Isa::Avx2);
            }
            if is_x86_feature_detected!("avx512f")
                && is_x86_feature_detected!("avx512bw")
                && is_x86_feature_detected!("avx512vl")
                && is_x86_feature_detected!("avx512vnni")
            {
                all.push(Isa::Avx512Vnni);
            }
        }
        #[cfg(target_arch = "aarch64")]
        if std::arch::is_aarch64_feature_detected!("dotprod") {
            all.push(Isa::DotProd);
        }
        #[cfg(all(target_family = "wasm", target_feature = "simd128"))]
        all.push(Isa::Simd128);
        all
    }
}

/// Reusable working memory, so encoding many texts does not allocate for each.
#[derive(Default)]
pub struct Scratch {
    bytes: Vec<u8>,
    steps: Vec<f32>,
    dots: Vec<i32>,
    q: Vec<f32>,
    k: Vec<f32>,
    v: Vec<f32>,
    kt: Vec<f32>,
    row: Vec<f32>,
    mix: Vec<f32>,
    wide: Vec<f32>,
    out: Vec<f32>,
}

impl Encoder {
    pub fn load(f: &ModelFile) -> Result<Self, ModelError> {
        let linear = |name: &str, outputs: usize, inputs: usize| -> Result<Linear, ModelError> {
            let w = f.array::<i8>(&format!("{name}.w"), outputs * inputs)?;
            let shift =
                w.chunks_exact(inputs).map(|r| 128 * r.iter().map(|&x| x as i32).sum::<i32>()).collect();
            let scale = f.array::<f32>(&format!("{name}.s"), outputs)?.to_vec();
            Ok(Linear { w, scale, shift, bias: f.array(&format!("{name}.b"), outputs)?, inputs })
        };
        let norm = |name: &str| -> Result<Norm, ModelError> {
            Ok(Norm { w: f.array(&format!("{name}.w"), DIM)?, b: f.array(&format!("{name}.b"), DIM)? })
        };
        let words = f.any::<i8>("words.w")?;
        if words.len() % DIM != 0 || words.len() / DIM <= crate::tokenizer::UNKNOWN as usize {
            return Err(ModelError::Invalid("the word table has the wrong size".into()));
        }
        Ok(Self {
            word_scale: f.array("words.s", words.len() / DIM)?,
            words,
            places: f.array("places.w", MAX_LEN * DIM)?,
            place_scale: f.array("places.s", MAX_LEN)?,
            kind: f.array("kind", DIM)?,
            norm: norm("norm")?,
            layers: (0..LAYERS)
                .map(|i| {
                    Ok(Layer {
                        q: linear(&format!("{i}.q"), DIM, DIM)?,
                        k: linear(&format!("{i}.k"), DIM, DIM)?,
                        v: linear(&format!("{i}.v"), DIM, DIM)?,
                        join: linear(&format!("{i}.join"), DIM, DIM)?,
                        join_norm: norm(&format!("{i}.join_norm"))?,
                        widen: linear(&format!("{i}.widen"), WIDE, DIM)?,
                        narrow: linear(&format!("{i}.narrow"), DIM, WIDE)?,
                        narrow_norm: norm(&format!("{i}.narrow_norm"))?,
                    })
                })
                .collect::<Result<_, ModelError>>()?,
            isa: *Isa::available().last().unwrap(),
        })
    }

    pub fn isa(&self) -> Isa {
        self.isa
    }
    /// Uses `isa`, which must be one of [`Isa::available`]. For checking that they agree.
    pub fn set_isa(&mut self, isa: Isa) {
        assert!(Isa::available().contains(&isa), "this CPU cannot run {isa:?}");
        self.isa = isa;
    }

    /// The number of word pieces the model knows.
    pub fn vocabulary(&self) -> usize {
        self.word_scale.len()
    }

    /// One row of [`DIM`] numbers for every token, in `out`. Tokens past [`MAX_LEN`] are ignored.
    pub fn run(&self, ids: &[u16], s: &mut Scratch, out: &mut Vec<f32>) {
        let ids = &ids[..ids.len().min(MAX_LEN)];
        // SAFETY: `isa` was found on this CPU by `Isa::available`.
        unsafe {
            match self.isa {
                Isa::Portable => self.forward::<kernels::Portable>(ids, s, out),
                #[cfg(target_arch = "x86_64")]
                Isa::Avx2 => self.forward_avx2(ids, s, out),
                #[cfg(target_arch = "x86_64")]
                Isa::Avx512Vnni => self.forward_avx512(ids, s, out),
                #[cfg(target_arch = "aarch64")]
                Isa::DotProd => self.forward::<kernels::arm::DotProd>(ids, s, out),
                #[cfg(all(target_family = "wasm", target_feature = "simd128"))]
                Isa::Simd128 => self.forward::<kernels::wasm::Simd128>(ids, s, out),
            }
        }
    }

    #[cfg(target_arch = "x86_64")]
    #[target_feature(enable = "avx2")]
    unsafe fn forward_avx2(&self, ids: &[u16], s: &mut Scratch, out: &mut Vec<f32>) {
        // SAFETY: this function's own requirement covers the kernel's.
        unsafe { self.forward::<kernels::x86::Avx2>(ids, s, out) }
    }
    #[cfg(target_arch = "x86_64")]
    #[target_feature(enable = "avx2,avx512f,avx512bw,avx512vl,avx512vnni")]
    unsafe fn forward_avx512(&self, ids: &[u16], s: &mut Scratch, out: &mut Vec<f32>) {
        // SAFETY: this function's own requirement covers the kernel's.
        unsafe { self.forward::<kernels::x86::Avx512Vnni>(ids, s, out) }
    }

    /// # Safety
    /// The CPU must support `K`.
    #[inline(always)]
    unsafe fn forward<K: Kernel>(&self, ids: &[u16], s: &mut Scratch, x: &mut Vec<f32>) {
        let known = self.word_scale.len();
        x.clear();
        for (at, &id) in ids.iter().enumerate() {
            let id = if (id as usize) < known { id as usize } else { crate::tokenizer::UNKNOWN as usize };
            let (w, p) = (&self.words[id * DIM..][..DIM], &self.places[at * DIM..][..DIM]);
            let (ws, ps) = (self.word_scale[id], self.place_scale[at]);
            x.extend((0..DIM).map(|i| w[i] as f32 * ws + p[i] as f32 * ps + self.kind[i]));
        }
        // SAFETY: the caller promises support for `K`; the same goes for every call below.
        unsafe { normalise::<K>(x, &self.norm) };
        for layer in &self.layers {
            quantise(x, DIM, &mut s.bytes, &mut s.steps);
            // SAFETY: as above.
            unsafe {
                layer.q.apply::<K>(&s.bytes, &s.steps, &mut s.dots, &mut s.q);
                layer.k.apply::<K>(&s.bytes, &s.steps, &mut s.dots, &mut s.k);
                layer.v.apply::<K>(&s.bytes, &s.steps, &mut s.dots, &mut s.v);
            }
            // SAFETY: as above.
            unsafe { attend::<K>(ids.len(), s) };
            quantise(&s.mix, DIM, &mut s.bytes, &mut s.steps);
            // SAFETY: as above.
            unsafe { layer.join.apply::<K>(&s.bytes, &s.steps, &mut s.dots, &mut s.out) };
            add(x, &s.out);
            // SAFETY: as above.
            unsafe { normalise::<K>(x, &layer.join_norm) };

            quantise(x, DIM, &mut s.bytes, &mut s.steps);
            // SAFETY: as above.
            unsafe { layer.widen.apply::<K>(&s.bytes, &s.steps, &mut s.dots, &mut s.wide) };
            // SAFETY: as above.
            unsafe { kernels::map!(K, &mut s.wide, |v| kernels::gelu::<K>(v)) };
            quantise(&s.wide, WIDE, &mut s.bytes, &mut s.steps);
            // SAFETY: as above.
            unsafe { layer.narrow.apply::<K>(&s.bytes, &s.steps, &mut s.dots, &mut s.out) };
            add(x, &s.out);
            // SAFETY: as above.
            unsafe { normalise::<K>(x, &layer.narrow_norm) };
        }
    }
}

impl Linear {
    /// # Safety
    /// The CPU must support `K`.
    #[inline(always)]
    unsafe fn apply<K: Kernel>(&self, bytes: &[u8], steps: &[f32], dots: &mut Vec<i32>, out: &mut Vec<f32>) {
        let (n, m, rows) = (self.inputs, self.scale.len(), steps.len());
        assert!(m % WR == 0 && bytes.len() == rows * n && self.w.len() == m * n);
        dots.resize(rows * m, 0);
        let w = &*self.w;
        for t in (0..rows).step_by(TR) {
            // The last block may have fewer than four tokens left. It repeats its first one.
            let real = TR.min(rows - t);
            let row = |i: usize| if i < real { t + i } else { t };
            let x: [*const u8; TR] = std::array::from_fn(|i| bytes[row(i) * n..][..n].as_ptr());
            for r in (0..m).step_by(WR) {
                let wp: [*const i8; WR] = std::array::from_fn(|i| w[(r + i) * n..][..n].as_ptr());
                // SAFETY: each pointer comes from a slice of `n` bytes; the caller vouches for `K`.
                let d = unsafe { K::dot(x, wp, n) };
                for i in 0..real {
                    dots[(t + i) * m + r..][..WR].copy_from_slice(&d[i]);
                }
            }
        }
        out.resize(rows * m, 0.0);
        let (scale, shift, bias) = (&self.scale[..m], &self.shift[..m], &self.bias[..m]);
        for ((o, d), step) in out.chunks_exact_mut(m).zip(dots.chunks_exact(m)).zip(steps) {
            for i in 0..m {
                o[i] = (d[i] - shift[i]) as f32 * (step * scale[i]) + bias[i];
            }
        }
    }
}

/// Rounds each row to bytes with a step size of its own, stored as `value + 128`.
#[inline(always)]
fn quantise(x: &[f32], n: usize, bytes: &mut Vec<u8>, steps: &mut Vec<f32>) {
    bytes.resize(x.len(), 0);
    steps.clear();
    for (row, out) in x.chunks_exact(n).zip(bytes.chunks_exact_mut(n)) {
        let mut top = [0f32; 16];
        for c in row.as_chunks::<16>().0 {
            for (t, v) in top.iter_mut().zip(c) {
                let v = if *v < 0.0 { -*v } else { *v };
                *t = if v > *t { v } else { *t };
            }
        }
        let max = top.into_iter().fold(0f32, |a, b| if b > a { b } else { a });
        let step = if max > 0.0 { max / 127.0 } else { 1.0 };
        let per = 1.0 / step;
        for (o, v) in out.iter_mut().zip(row) {
            *o = ((v * per + (kernels::ROUND + 128.0)).to_bits() & 0xFF) as u8;
        }
        steps.push(step);
    }
}

#[inline(always)]
fn add(x: &mut [f32], y: &[f32]) {
    for (x, y) in x.iter_mut().zip(y) {
        *x += y;
    }
}

/// Scales every row to an average of 0 and a spread of 1, then applies the learned scale and offset.
///
/// # Safety
/// The CPU must support `K`.
#[inline(always)]
unsafe fn normalise<K: Kernel>(x: &mut [f32], norm: &Norm) {
    let (w, b) = (&norm.w[..DIM], &norm.b[..DIM]);
    for row in x.chunks_exact_mut(DIM) {
        // SAFETY: as documented, here and below.
        let mean = unsafe { kernels::sum::<K>(row) } / DIM as f32;
        for v in row.iter_mut() {
            *v -= mean;
        }
        // SAFETY: as above.
        let per = 1.0 / (unsafe { kernels::dot::<K>(row, row) } / DIM as f32 + 1e-12).sqrt();
        for i in 0..DIM {
            row[i] = row[i] * per * w[i] + b[i];
        }
    }
}

/// Scores are worked out for this many asking tokens at a time.
const ASK: usize = 4;

/// Self-attention over `n` tokens: reads `s.q`, `s.k` and `s.v`, writes `s.mix`.
///
/// # Safety
/// The CPU must support `K`.
#[inline(always)]
unsafe fn attend<K: Kernel>(n: usize, s: &mut Scratch) {
    let root = 1.0 / (HEAD as f32).sqrt();
    let panels = n.div_ceil(16);
    s.mix.resize(n * DIM, 0.0);
    // The keys of one head, turned so that sixteen tokens can be scored together.
    s.kt.clear();
    s.kt.resize(panels * 16 * HEAD, 0.0);
    s.row.resize(ASK * panels * 16, 0.0);
    for h in 0..HEADS {
        for t in 0..n {
            let panel = &mut s.kt[t / 16 * 16 * HEAD..][..16 * HEAD];
            for d in 0..HEAD {
                panel[d * 16 + t % 16] = s.k[t * DIM + h * HEAD + d];
            }
        }
        for from in (0..n).step_by(ASK) {
            let real = ASK.min(n - from);
            let q: [&[f32; HEAD]; ASK] = std::array::from_fn(|i| {
                let t = if i < real { from + i } else { from };
                s.q[t * DIM + h * HEAD..][..HEAD].try_into().unwrap()
            });
            // SAFETY: as documented, for the whole block.
            unsafe {
                for (p, panel) in s.kt.chunks_exact(16 * HEAD).enumerate() {
                    let mut acc = [K::splat(0.0); ASK];
                    for (d, k) in panel.as_chunks::<16>().0.iter().enumerate() {
                        let k = K::load(k);
                        for i in 0..ASK {
                            acc[i] = K::add(acc[i], K::mul(K::splat(q[i][d]), k));
                        }
                    }
                    for i in 0..ASK {
                        let to = &mut s.row[(i * panels + p) * 16..][..16];
                        K::store(K::mul(acc[i], K::splat(root)), to.try_into().unwrap());
                    }
                }
                let mut per = [0f32; ASK];
                for i in 0..ASK {
                    let row = &mut s.row[i * panels * 16..][..n];
                    let max = row.iter().fold(f32::MIN, |a, &b| if b > a { b } else { a });
                    let max = K::splat(max);
                    kernels::map!(K, row, |v| kernels::exp_neg::<K>(K::sub(v, max)));
                    per[i] = 1.0 / kernels::sum::<K>(row);
                }
                let mut acc = [[K::splat(0.0); HEAD / 16]; ASK];
                for t in 0..n {
                    let v = s.v[t * DIM + h * HEAD..][..HEAD].as_chunks::<16>().0;
                    let v = [K::load(&v[0]), K::load(&v[1])];
                    for i in 0..ASK {
                        let a = K::splat(s.row[i * panels * 16 + t]);
                        for d in 0..HEAD / 16 {
                            acc[i][d] = K::add(acc[i][d], K::mul(a, v[d]));
                        }
                    }
                }
                for i in 0..real {
                    let out = s.mix[(from + i) * DIM + h * HEAD..][..HEAD].as_chunks_mut::<16>().0;
                    for d in 0..HEAD / 16 {
                        K::store(K::mul(acc[i][d], K::splat(per[i])), &mut out[d]);
                    }
                }
            }
        }
    }
}
