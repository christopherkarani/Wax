//! Word codes: a word's 384 numbers kept as 384 signs, 48 bytes in all.
//!
//! A question keeps 4 bits for each number instead of 1, because it is read once and never stored.
//! Comparing the two is counting bits, so the result is a whole number and the same everywhere.

pub const BITS: usize = 384;
const WORDS: usize = BITS / 64;
const PLANES: usize = 4;
/// The distance between a question's word and its exact opposite.
const FAR: u32 = 15 * BITS as u32;

/// The code of one saved word, or of one whole passage.
pub type Code = [u64; WORDS];

/// Keeps the sign of each number.
pub fn signs(v: &[f32]) -> Code {
    debug_assert_eq!(v.len(), BITS);
    let mut c = [0u64; WORDS];
    for (i, x) in v.iter().enumerate() {
        c[i / 64] |= ((*x > 0.0) as u64) << (i % 64);
    }
    c
}

/// One word of a question, or the whole question, in 4 bits per number.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Probe {
    planes: [Code; PLANES],
    /// What one step of distance is worth, so that similarities of different words can be added.
    step: f32,
}

impl Probe {
    /// `v` holds [`BITS`] numbers and has length 1.
    pub fn new(v: &[f32]) -> Self {
        debug_assert_eq!(v.len(), BITS);
        let max = v.iter().fold(0f32, |a, b| a.max(b.abs()));
        // Without a direction it is not similar to anything.
        let step = if max > 0.0 && max.is_finite() { max / 7.5 } else { 0.0 };
        let mut planes = [[0u64; WORDS]; PLANES];
        for (i, x) in v.iter().enumerate() {
            // The sixteen levels sit at -7.5, -6.5 ... 7.5 steps.
            let level = ((x / step + 8.0) as u32).min(15) as u64;
            for (b, p) in planes.iter_mut().enumerate() {
                p[i / 64] |= (level >> b & 1) << (i % 64);
            }
        }
        // sqrt(384), written out so that it cannot vary.
        Self { planes, step: step / 19.595_917 }
    }

    /// About the cosine between the two, given their [distance](Self::distance).
    pub fn similarity(&self, distance: u32) -> f32 {
        self.step * (FAR as f32 / 2.0 - distance as f32)
    }

    pub fn distance(&self, c: &Code) -> u32 {
        // Reading each level as a sum of plus or minus 4, 2, 1 and a half makes its product with a
        // sign a count of the bits that differ.
        let mut d = 0;
        for (b, p) in self.planes.iter().enumerate() {
            let differ: u32 = p.iter().zip(c).map(|(p, c)| (p ^ c).count_ones()).sum();
            d += differ << b;
        }
        d
    }
}

/// Two codes with fewer different signs than this say almost the same.
const ALIKE: u32 = 70;

/// In a text of so few pieces, such as a single fact, every one of them can decide what comes first, and
/// leaving some out saves little.
const FEW: usize = 32;

/// Which codes are enough to find a passage by: those that say something else than all before them,
/// of the ones that `matters` says yes to. If it never does, any of them.
///
/// A question is only compared with the nearest code, so others that are close to that one hardly
/// change anything. On the benchmarks this finds as much with half of the codes or less. Of a
/// short text, all that matter are kept.
pub fn enough(codes: &[Code], matters: impl Fn(usize) -> bool) -> Vec<usize> {
    let any = (0..codes.len()).any(&matters);
    let mut enough: Vec<usize> = Vec::new();
    for (i, code) in codes.iter().enumerate() {
        let differ = |&k: &usize| codes[k].iter().zip(code).map(|(a, b)| (a ^ b).count_ones()).sum::<u32>();
        if (!any || matters(i)) && (codes.len() <= FEW || enough.iter().all(|k| differ(k) >= ALIKE)) {
            enough.push(i);
        }
    }
    enough
}

/// Runs a function built for the bit-counting instructions this CPU has.
macro_rules! fast {
    ($body:ident($($a:ident),+)) => {{
        #[cfg(target_arch = "x86_64")]
        {
            use x86::*;
            if is_x86_feature_detected!("avx512vpopcntdq") && is_x86_feature_detected!("avx512vl") {
                // SAFETY: just checked.
                return unsafe { avx512::$body($($a),+) };
            }
            if is_x86_feature_detected!("popcnt") {
                // SAFETY: just checked.
                return unsafe { popcnt::$body($($a),+) };
            }
        }
        $body::<Plain>($($a),+)
    }};
}
/// For each probe, the smallest distance to any of `codes`.
pub(crate) fn nearest(probes: &[Probe], codes: &[Code], out: &mut [u16]) {
    assert_eq!(probes.len(), out.len());
    fast!(nearest_body(probes, codes, out));
}

/// The distance from `probe` to every one of `codes`.
pub(crate) fn distances(probe: &Probe, codes: &[Code], out: &mut [u16]) {
    assert_eq!(codes.len(), out.len());
    fast!(distances_body(probe, codes, out));
}

trait Counter {
    /// # Safety
    /// The CPU must support the counter's instructions.
    unsafe fn distance(p: &Probe, c: &Code) -> u32;
}

struct Plain;
impl Counter for Plain {
    #[inline(always)]
    unsafe fn distance(p: &Probe, c: &Code) -> u32 {
        #[cfg(target_arch = "aarch64")]
        // SAFETY: every aarch64 CPU has these instructions, and both sides are 48 bytes.
        unsafe {
            use std::arch::aarch64::*;
            let c: *const u8 = c.as_ptr().cast();
            let mut total = 0;
            for i in [0usize, 16, 32] {
                let word = vld1q_u8(c.add(i));
                // A byte holds at most 8 * 15 = 120, so the sum cannot overflow.
                let mut sum = vdupq_n_u8(0);
                for plane in p.planes.iter().rev() {
                    let differ = vcntq_u8(veorq_u8(vld1q_u8(plane.as_ptr().cast::<u8>().add(i)), word));
                    sum = vaddq_u8(vaddq_u8(sum, sum), differ);
                }
                total += vaddlvq_u8(sum) as u32;
            }
            total
        }
        #[cfg(all(target_family = "wasm", target_feature = "simd128"))]
        // SAFETY: the program is made for these instructions, and both sides are 48 bytes.
        unsafe {
            use std::arch::wasm32::*;
            let c: *const v128 = c.as_ptr().cast();
            let mut total = u32x4_splat(0);
            for i in 0..3 {
                let word = v128_load(c.add(i));
                // As above.
                let mut sum = u8x16_splat(0);
                for plane in p.planes.iter().rev() {
                    let differ =
                        u8x16_popcnt(v128_xor(v128_load(plane.as_ptr().cast::<v128>().add(i)), word));
                    sum = u8x16_add(u8x16_add(sum, sum), differ);
                }
                total = u32x4_add(total, u32x4_extadd_pairwise_u16x8(u16x8_extadd_pairwise_u8x16(sum)));
            }
            let two = u64x2_add(u64x2_extend_low_u32x4(total), u64x2_extend_high_u32x4(total));
            (u64x2_extract_lane::<0>(two) + u64x2_extract_lane::<1>(two)) as u32
        }
        #[cfg(not(any(target_arch = "aarch64", all(target_family = "wasm", target_feature = "simd128"))))]
        p.distance(c)
    }
}

#[inline(always)]
fn nearest_body<C: Counter>(probes: &[Probe], codes: &[Code], out: &mut [u16]) {
    for (p, o) in probes.iter().zip(out) {
        let mut best = FAR;
        for c in codes {
            // SAFETY: `fast!` picks a counter this CPU supports.
            best = best.min(unsafe { C::distance(p, c) });
        }
        *o = best as u16;
    }
}
#[inline(always)]
fn distances_body<C: Counter>(probe: &Probe, codes: &[Code], out: &mut [u16]) {
    for (c, o) in codes.iter().zip(out) {
        // SAFETY: as above.
        *o = unsafe { C::distance(probe, c) } as u16;
    }
}

#[cfg(target_arch = "x86_64")]
mod x86 {
    use super::*;
    use std::arch::x86_64::*;

    struct Popcnt;
    impl Counter for Popcnt {
        #[inline(always)]
        unsafe fn distance(p: &Probe, c: &Code) -> u32 {
            let mut d = 0;
            for b in 0..PLANES {
                let mut differ = 0;
                for i in 0..WORDS {
                    differ += (p.planes[b][i] ^ c[i]).count_ones();
                }
                d += differ << b;
            }
            d
        }
    }

    struct Avx512;
    impl Counter for Avx512 {
        #[inline(always)]
        unsafe fn distance(p: &Probe, c: &Code) -> u32 {
            // SAFETY: the caller checked for the instructions, and the mask limits reads to 48 bytes.
            unsafe {
                const SIX: __mmask8 = 0b11_1111;
                let c = _mm512_maskz_loadu_epi64(SIX, c.as_ptr().cast());
                let mut sum = _mm512_setzero_si512();
                for b in (0..PLANES).rev() {
                    let p = _mm512_maskz_loadu_epi64(SIX, p.planes[b].as_ptr().cast());
                    sum = _mm512_add_epi64(
                        _mm512_add_epi64(sum, sum),
                        _mm512_popcnt_epi64(_mm512_xor_si512(p, c)),
                    );
                }
                _mm512_reduce_add_epi64(sum) as u32
            }
        }
    }

    macro_rules! build {
        ($name:ident, $counter:ident, $features:literal) => {
            pub mod $name {
                use super::super::*;
                #[target_feature(enable = $features)]
                pub fn nearest_body(probes: &[Probe], codes: &[Code], out: &mut [u16]) {
                    super::super::nearest_body::<super::$counter>(probes, codes, out)
                }
                #[target_feature(enable = $features)]
                pub fn distances_body(probe: &Probe, codes: &[Code], out: &mut [u16]) {
                    super::super::distances_body::<super::$counter>(probe, codes, out)
                }
            }
        };
    }
    build!(popcnt, Popcnt, "popcnt");
    build!(avx512, Avx512, "popcnt,avx512f,avx512vl,avx512vpopcntdq");
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::Rng;

    fn unit(r: &mut Rng) -> Vec<f32> {
        let v: Vec<f32> = (0..BITS).map(|_| r.unit() + r.unit() + r.unit() - 1.5).collect();
        let n = v.iter().map(|x| x * x).sum::<f32>().sqrt();
        v.iter().map(|x| x / n).collect()
    }

    #[test]
    fn similarity_follows_the_product_with_the_signs() {
        let mut r = Rng::new(1);
        for _ in 0..200 {
            let (q, d) = (unit(&mut r), unit(&mut r));
            let want: f32 = q.iter().zip(&d).map(|(q, d)| q * d.signum()).sum::<f32>() / (BITS as f32).sqrt();
            let p = Probe::new(&q);
            let got = p.similarity(p.distance(&signs(&d)));
            assert!((got - want).abs() < 0.03, "{got} {want}");
        }
        let q = unit(&mut r);
        let p = Probe::new(&q);
        assert!(p.similarity(p.distance(&signs(&q))) > 0.7);
        for odd in [0.0, f32::NAN, f32::INFINITY] {
            let p = Probe::new(&[odd; BITS]);
            assert_eq!(p.similarity(p.distance(&signs(&q))), 0.0);
        }
    }

    #[test]
    fn codes_that_say_the_same_are_left_out() {
        let mut r = Rng::new(3);
        let mut one = || signs(&unit(&mut r));
        let (a, b) = (one(), one());
        let near = |mut c: Code, n: usize| {
            (0..n).for_each(|i| c[i % 6] ^= 1 << (i / 6));
            c
        };
        let few = [a, near(a, 69), b, near(a, 70), near(b, 3), a];
        let many = [&few[..], &[a; FEW]].concat();
        assert_eq!(enough(&many, |_| true), [0, 2, 3]);
        assert_eq!(enough(&many, |i| i > 0), [1, 2]);
        assert_eq!(enough(&many, |_| false), [0, 2, 3]);
        assert_eq!(enough(&few, |_| true), [0, 1, 2, 3, 4, 5]);
        assert_eq!(enough(&few, |i| i != 2), [0, 1, 3, 4, 5]);
        assert_eq!(enough(&[], |_| true), [0; 0]);
    }

    #[test]
    fn every_counter_gives_the_same_whole_number() {
        let mut r = Rng::new(2);
        let probes: Vec<Probe> = (0..5).map(|_| Probe::new(&unit(&mut r))).collect();
        let codes: Vec<Code> = (0..37).map(|_| signs(&unit(&mut r))).collect();
        let want: Vec<Vec<u16>> =
            probes.iter().map(|p| codes.iter().map(|c| p.distance(c) as u16).collect()).collect();
        for (p, want) in probes.iter().zip(&want) {
            let mut got = vec![0; codes.len()];
            distances(p, &codes, &mut got);
            assert_eq!(&got, want);
            distances_body::<Plain>(p, &codes, &mut got);
            assert_eq!(&got, want);
        }
        let mut got = vec![0; probes.len()];
        nearest(&probes, &codes, &mut got);
        assert_eq!(got, want.iter().map(|w| *w.iter().min().unwrap()).collect::<Vec<_>>());
        nearest(&probes, &[], &mut got);
        assert!(got.iter().all(|&d| d as u32 == FAR), "a word with nothing to match is as far as can be");
    }
}
