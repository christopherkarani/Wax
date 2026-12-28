//! The two kinds of arithmetic the encoder needs.
//!
//! Integer dot products are exact, so every instruction set gives the same number. Float work is
//! written as fixed sequences of `+ - * /` and never fused, so it also rounds the same way
//! everywhere. Together they make the encoder's output identical on every platform.

/// Rows of tokens and of weights that one kernel call multiplies.
pub const TR: usize = 4;
pub const WR: usize = 4;

/// The arithmetic of one instruction set.
///
/// # Safety
/// The CPU must support the instructions of the set. Callers check once, in `Isa::available`.
pub trait Kernel {
    /// Sixteen floats.
    type F: Copy;

    /// Dot products of 4 token rows (stored as `value + 128`) with 4 weight rows of length `n`.
    ///
    /// # Safety
    /// Every pointer must be valid for `n` bytes.
    unsafe fn dot(x: [*const u8; TR], w: [*const i8; WR], n: usize) -> [[i32; WR]; TR];

    unsafe fn splat(v: f32) -> Self::F;
    unsafe fn load(v: &[f32; 16]) -> Self::F;
    unsafe fn store(v: Self::F, to: &mut [f32; 16]);
    unsafe fn add(a: Self::F, b: Self::F) -> Self::F;
    unsafe fn sub(a: Self::F, b: Self::F) -> Self::F;
    unsafe fn mul(a: Self::F, b: Self::F) -> Self::F;
    unsafe fn div(a: Self::F, b: Self::F) -> Self::F;
    unsafe fn max(a: Self::F, b: Self::F) -> Self::F;
    /// `yes` where `x` is below zero, `no` elsewhere.
    unsafe fn if_negative(x: Self::F, yes: Self::F, no: Self::F) -> Self::F;
    /// `2^n`, where `n` is a whole number to which [`ROUND`] has been added.
    unsafe fn power_of_two(n: Self::F) -> Self::F;
}

/// Adding this rounds a small float to a whole number, ties to even, and leaves that number in the
/// low bits. It is the same on every CPU, and much quicker than a cast to an integer.
pub const ROUND: f32 = 12_582_912.0;

pub struct Portable;

macro_rules! lanes {
    (|$($a:ident),+| $e:expr) => { std::array::from_fn(|i| { $(let $a = $a[i];)+ $e }) };
}

impl Kernel for Portable {
    type F = [f32; 16];

    #[inline(always)]
    unsafe fn splat(v: f32) -> Self::F {
        [v; 16]
    }
    #[inline(always)]
    unsafe fn load(v: &[f32; 16]) -> Self::F {
        *v
    }
    #[inline(always)]
    unsafe fn store(v: Self::F, to: &mut [f32; 16]) {
        *to = v;
    }
    #[inline(always)]
    unsafe fn add(a: Self::F, b: Self::F) -> Self::F {
        lanes!(|a, b| a + b)
    }
    #[inline(always)]
    unsafe fn sub(a: Self::F, b: Self::F) -> Self::F {
        lanes!(|a, b| a - b)
    }
    #[inline(always)]
    unsafe fn mul(a: Self::F, b: Self::F) -> Self::F {
        lanes!(|a, b| a * b)
    }
    #[inline(always)]
    unsafe fn div(a: Self::F, b: Self::F) -> Self::F {
        lanes!(|a, b| a / b)
    }
    #[inline(always)]
    unsafe fn max(a: Self::F, b: Self::F) -> Self::F {
        lanes!(|a, b| if a > b { a } else { b })
    }
    #[inline(always)]
    unsafe fn if_negative(x: Self::F, yes: Self::F, no: Self::F) -> Self::F {
        lanes!(|x, yes, no| if x < 0.0 { yes } else { no })
    }
    #[inline(always)]
    unsafe fn power_of_two(n: Self::F) -> Self::F {
        lanes!(|n| f32::from_bits(n.to_bits().wrapping_add(127) << 23))
    }

    #[inline(always)]
    unsafe fn dot(x: [*const u8; TR], w: [*const i8; WR], n: usize) -> [[i32; WR]; TR] {
        let mut out = [[0i32; WR]; TR];
        for (o, x) in out.iter_mut().zip(x) {
            // SAFETY: the caller promises `n` readable bytes behind every pointer.
            let x = unsafe { std::slice::from_raw_parts(x, n) };
            for (o, w) in o.iter_mut().zip(w) {
                // SAFETY: as above.
                let w = unsafe { std::slice::from_raw_parts(w, n) };
                *o = x.iter().zip(w).map(|(&a, &b)| a as i32 * b as i32).sum();
            }
        }
        out
    }
}

/// Writes out the one-line operations of a [`Kernel`].
#[allow(unused_macros)]
macro_rules! ops {
    ($($name:ident($($a:ident: $t:ty),*) -> $r:ty = $e:expr;)+) => {$(
        #[inline(always)]
        #[allow(unused_unsafe)]
        unsafe fn $name($($a: $t),*) -> $r {
            // SAFETY: the caller has checked that the CPU has these instructions.
            unsafe { $e }
        }
    )+};
}

#[cfg(target_arch = "x86_64")]
pub mod x86 {
    use super::{Kernel, TR, WR};
    use std::arch::x86_64::*;

    pub struct Avx512Vnni;

    impl Kernel for Avx512Vnni {
        type F = __m512;

        ops! {
            splat(v: f32) -> __m512 = _mm512_set1_ps(v);
            load(v: &[f32; 16]) -> __m512 = _mm512_loadu_ps(v.as_ptr());
            store(v: __m512, to: &mut [f32; 16]) -> () = _mm512_storeu_ps(to.as_mut_ptr(), v);
            add(a: __m512, b: __m512) -> __m512 = _mm512_add_ps(a, b);
            sub(a: __m512, b: __m512) -> __m512 = _mm512_sub_ps(a, b);
            mul(a: __m512, b: __m512) -> __m512 = _mm512_mul_ps(a, b);
            div(a: __m512, b: __m512) -> __m512 = _mm512_div_ps(a, b);
            max(a: __m512, b: __m512) -> __m512 = _mm512_max_ps(a, b);
            if_negative(x: __m512, yes: __m512, no: __m512) -> __m512 =
                _mm512_mask_blend_ps(_mm512_cmp_ps_mask::<_CMP_LT_OQ>(x, _mm512_setzero_ps()), no, yes);
            power_of_two(n: __m512) -> __m512 = _mm512_castsi512_ps(_mm512_slli_epi32::<23>(
                _mm512_add_epi32(_mm512_castps_si512(n), _mm512_set1_epi32(127))));
        }

        #[inline(always)]
        unsafe fn dot(x: [*const u8; TR], w: [*const i8; WR], n: usize) -> [[i32; WR]; TR] {
            // SAFETY: the caller has checked for AVX-512 VNNI and promises `n` readable bytes.
            unsafe {
                let mut acc = [[_mm512_setzero_si512(); WR]; TR];
                let mut i = 0;
                while i + 64 <= n {
                    let ws = [
                        _mm512_loadu_si512(w[0].add(i).cast()),
                        _mm512_loadu_si512(w[1].add(i).cast()),
                        _mm512_loadu_si512(w[2].add(i).cast()),
                        _mm512_loadu_si512(w[3].add(i).cast()),
                    ];
                    for t in 0..TR {
                        let xs = _mm512_loadu_si512(x[t].add(i).cast());
                        for r in 0..WR {
                            acc[t][r] = _mm512_dpbusd_epi32(acc[t][r], xs, ws[r]);
                        }
                    }
                    i += 64;
                }
                let mut out = [[0i32; WR]; TR];
                for t in 0..TR {
                    for r in 0..WR {
                        out[t][r] = _mm512_reduce_add_epi32(acc[t][r]);
                        for j in i..n {
                            out[t][r] += *x[t].add(j) as i32 * *w[r].add(j) as i32;
                        }
                    }
                }
                out
            }
        }
    }

    pub struct Avx2;

    type Two = [__m256; 2];

    impl Kernel for Avx2 {
        type F = Two;

        ops! {
            splat(v: f32) -> Two = [_mm256_set1_ps(v); 2];
            load(v: &[f32; 16]) -> Two = [_mm256_loadu_ps(v.as_ptr()), _mm256_loadu_ps(v.as_ptr().add(8))];
            store(v: Two, to: &mut [f32; 16]) -> () = {
                _mm256_storeu_ps(to.as_mut_ptr(), v[0]);
                _mm256_storeu_ps(to.as_mut_ptr().add(8), v[1])
            };
            add(a: Two, b: Two) -> Two = [_mm256_add_ps(a[0], b[0]), _mm256_add_ps(a[1], b[1])];
            sub(a: Two, b: Two) -> Two = [_mm256_sub_ps(a[0], b[0]), _mm256_sub_ps(a[1], b[1])];
            mul(a: Two, b: Two) -> Two = [_mm256_mul_ps(a[0], b[0]), _mm256_mul_ps(a[1], b[1])];
            div(a: Two, b: Two) -> Two = [_mm256_div_ps(a[0], b[0]), _mm256_div_ps(a[1], b[1])];
            max(a: Two, b: Two) -> Two = [_mm256_max_ps(a[0], b[0]), _mm256_max_ps(a[1], b[1])];
            if_negative(x: Two, yes: Two, no: Two) -> Two = {
                let zero = _mm256_setzero_ps();
                let (a, b) = (_mm256_cmp_ps::<_CMP_LT_OQ>(x[0], zero), _mm256_cmp_ps::<_CMP_LT_OQ>(x[1], zero));
                [_mm256_blendv_ps(no[0], yes[0], a), _mm256_blendv_ps(no[1], yes[1], b)]
            };
            power_of_two(n: Two) -> Two = {
                let (a, b) = (_mm256_castps_si256(n[0]), _mm256_castps_si256(n[1]));
                let bias = _mm256_set1_epi32(127);
                [
                    _mm256_castsi256_ps(_mm256_slli_epi32::<23>(_mm256_add_epi32(a, bias))),
                    _mm256_castsi256_ps(_mm256_slli_epi32::<23>(_mm256_add_epi32(b, bias))),
                ]
            };
        }

        #[inline(always)]
        unsafe fn dot(x: [*const u8; TR], w: [*const i8; WR], n: usize) -> [[i32; WR]; TR] {
            // SAFETY: the caller has checked for AVX2 and promises `n` readable bytes.
            unsafe {
                let mut out = [[0i32; WR]; TR];
                for t in 0..TR {
                    let mut acc = [_mm256_setzero_si256(); WR];
                    let mut i = 0;
                    while i + 16 <= n {
                        // Widened to 16 bits first: the shorter `maddubs` route can overflow.
                        let xs = _mm256_cvtepu8_epi16(_mm_loadu_si128(x[t].add(i).cast()));
                        for r in 0..WR {
                            let ws = _mm256_cvtepi8_epi16(_mm_loadu_si128(w[r].add(i).cast()));
                            acc[r] = _mm256_add_epi32(acc[r], _mm256_madd_epi16(xs, ws));
                        }
                        i += 16;
                    }
                    for r in 0..WR {
                        let mut lanes = [0i32; 8];
                        _mm256_storeu_si256(lanes.as_mut_ptr().cast(), acc[r]);
                        out[t][r] = lanes.iter().sum();
                        for j in i..n {
                            out[t][r] += *x[t].add(j) as i32 * *w[r].add(j) as i32;
                        }
                    }
                }
                out
            }
        }
    }
}

#[cfg(target_arch = "aarch64")]
pub mod arm {
    use super::{Kernel, TR, WR};
    use std::arch::aarch64::*;

    pub struct DotProd;

    type Four = [float32x4_t; 4];

    macro_rules! each {
        ($f:ident, $($a:ident),+) => { [$f($($a[0]),+), $f($($a[1]),+), $f($($a[2]),+), $f($($a[3]),+)] };
    }

    impl Kernel for DotProd {
        type F = Four;

        ops! {
            splat(v: f32) -> Four = [vdupq_n_f32(v); 4];
            load(v: &[f32; 16]) -> Four = {
                let p = v.as_ptr();
                [vld1q_f32(p), vld1q_f32(p.add(4)), vld1q_f32(p.add(8)), vld1q_f32(p.add(12))]
            };
            store(v: Four, to: &mut [f32; 16]) -> () = for i in 0..4 {
                vst1q_f32(to.as_mut_ptr().add(4 * i), v[i]);
            };
            add(a: Four, b: Four) -> Four = each!(vaddq_f32, a, b);
            sub(a: Four, b: Four) -> Four = each!(vsubq_f32, a, b);
            mul(a: Four, b: Four) -> Four = each!(vmulq_f32, a, b);
            div(a: Four, b: Four) -> Four = each!(vdivq_f32, a, b);
            max(a: Four, b: Four) -> Four = each!(vmaxq_f32, a, b);
            if_negative(x: Four, yes: Four, no: Four) -> Four = {
                let mask = each!(vcltzq_f32, x);
                each!(vbslq_f32, mask, yes, no)
            };
            power_of_two(n: Four) -> Four = {
                let one = |n| vreinterpretq_f32_u32(vshlq_n_u32::<23>(
                    vaddq_u32(vreinterpretq_u32_f32(n), vdupq_n_u32(127))));
                [one(n[0]), one(n[1]), one(n[2]), one(n[3])]
            };
        }

        #[inline(always)]
        unsafe fn dot(x: [*const u8; TR], w: [*const i8; WR], n: usize) -> [[i32; WR]; TR] {
            // SAFETY: the caller has checked for `dotprod` and promises `n` readable bytes.
            unsafe {
                let mut acc = [[vdupq_n_s32(0); WR]; TR];
                // The rows arrive as value + 128. This instruction wants signed bytes, so flip the
                // top bit back and add 128 * sum(w) again below, to agree with the other kernels.
                let flip = vdupq_n_u8(0x80);
                let mut sums = [vdupq_n_s32(0); WR];
                let mut i = 0;
                while i + 16 <= n {
                    let mut ws = [vdupq_n_s8(0); WR];
                    for r in 0..WR {
                        ws[r] = vld1q_s8(w[r].add(i));
                        sums[r] = vpadalq_s16(sums[r], vpaddlq_s8(ws[r]));
                    }
                    for t in 0..TR {
                        let xs = vreinterpretq_s8_u8(veorq_u8(vld1q_u8(x[t].add(i)), flip));
                        for r in 0..WR {
                            acc[t][r] = sdot(acc[t][r], xs, ws[r]);
                        }
                    }
                    i += 16;
                }
                let mut out = [[0i32; WR]; TR];
                for t in 0..TR {
                    for r in 0..WR {
                        out[t][r] = vaddvq_s32(acc[t][r]) + 128 * vaddvq_s32(sums[r]);
                        for j in i..n {
                            out[t][r] += *x[t].add(j) as i32 * *w[r].add(j) as i32;
                        }
                    }
                }
                out
            }
        }
    }

    /// `vdotq_s32`, spelled out because the intrinsic is not stable in the oldest Rust we support.
    #[inline(always)]
    unsafe fn sdot(acc: int32x4_t, a: int8x16_t, b: int8x16_t) -> int32x4_t {
        let mut acc = acc;
        // SAFETY: only reached after `dotprod` was detected.
        unsafe {
            std::arch::asm!(
                ".arch_extension dotprod",
                "sdot {acc:v}.4s, {a:v}.16b, {b:v}.16b",
                acc = inout(vreg) acc, a = in(vreg) a, b = in(vreg) b,
                options(pure, nomem, nostack, preserves_flags)
            );
        }
        acc
    }
}

/// Which instructions there are is settled when a program for a browser is made, not when it runs.
#[cfg(all(target_family = "wasm", target_feature = "simd128"))]
pub mod wasm {
    use super::{Kernel, TR, WR};
    use std::arch::wasm32::*;

    pub struct Simd128;

    type Four = [v128; 4];

    macro_rules! each {
        ($f:ident, $($a:ident),+) => { [$f($($a[0]),+), $f($($a[1]),+), $f($($a[2]),+), $f($($a[3]),+)] };
    }

    #[inline(always)]
    fn total(a: v128) -> i32 {
        let two = i32x4_add(a, i32x4_shuffle::<2, 3, 0, 1>(a, a));
        i32x4_extract_lane::<0>(two) + i32x4_extract_lane::<1>(two)
    }

    impl Kernel for Simd128 {
        type F = Four;

        ops! {
            splat(v: f32) -> Four = [f32x4_splat(v); 4];
            load(v: &[f32; 16]) -> Four = {
                let p: *const v128 = v.as_ptr().cast();
                [v128_load(p), v128_load(p.add(1)), v128_load(p.add(2)), v128_load(p.add(3))]
            };
            store(v: Four, to: &mut [f32; 16]) -> () = for i in 0..4 {
                v128_store(to.as_mut_ptr().cast::<v128>().add(i), v[i]);
            };
            add(a: Four, b: Four) -> Four = each!(f32x4_add, a, b);
            sub(a: Four, b: Four) -> Four = each!(f32x4_sub, a, b);
            mul(a: Four, b: Four) -> Four = each!(f32x4_mul, a, b);
            div(a: Four, b: Four) -> Four = each!(f32x4_div, a, b);
            // `pmax(b, a)` is `if b < a { a } else { b }`.
            max(a: Four, b: Four) -> Four = each!(f32x4_pmax, b, a);
            if_negative(x: Four, yes: Four, no: Four) -> Four = {
                let zero = f32x4_splat(0.0);
                let one = |x, yes, no| v128_bitselect(yes, no, f32x4_lt(x, zero));
                each!(one, x, yes, no)
            };
            power_of_two(n: Four) -> Four = {
                let one = |n| i32x4_shl(i32x4_add(n, i32x4_splat(127)), 23);
                each!(one, n)
            };
        }

        #[cfg(target_feature = "relaxed-simd")]
        #[inline(always)]
        unsafe fn dot(x: [*const u8; TR], w: [*const i8; WR], n: usize) -> [[i32; WR]; TR] {
            // SAFETY: the caller promises `n` readable bytes.
            unsafe {
                let whole = n & !15;
                let mut out = [[0i32; WR]; TR];
                for (x, out) in x.into_iter().zip(&mut out) {
                    // The instruction gives the same everywhere only if one side is below 128. So the last
                    // bit of each byte is counted by itself, and the others twice.
                    let (mut high, mut low) = ([i32x4_splat(0); WR], [i32x4_splat(0); WR]);
                    let mut i = 0;
                    while i < whole {
                        let x = v128_load(x.add(i).cast());
                        let (h, l) = (u8x16_shr(x, 1), v128_and(x, u8x16_splat(1)));
                        for r in 0..WR {
                            let w = v128_load(w[r].add(i).cast());
                            high[r] = i32x4_relaxed_dot_i8x16_i7x16_add(w, h, high[r]);
                            low[r] = i32x4_relaxed_dot_i8x16_i7x16_add(w, l, low[r]);
                        }
                        i += 16;
                    }
                    for r in 0..WR {
                        out[r] = total(i32x4_add(i32x4_add(high[r], high[r]), low[r]));
                        for j in whole..n {
                            out[r] += *x.add(j) as i32 * *w[r].add(j) as i32;
                        }
                    }
                }
                out
            }
        }

        #[cfg(not(target_feature = "relaxed-simd"))]
        #[inline(always)]
        unsafe fn dot(x: [*const u8; TR], w: [*const i8; WR], n: usize) -> [[i32; WR]; TR] {
            // SAFETY: the caller promises `n` readable bytes.
            unsafe {
                let mut acc = [[i32x4_splat(0); WR]; TR];
                let whole = n & !7;
                // Two rows of tokens at a time, because a processor may have only 16 places for this.
                for (x, acc) in x.as_chunks::<2>().0.iter().zip(acc.as_chunks_mut::<2>().0) {
                    let mut sums = *acc;
                    let mut i = 0;
                    while i < whole {
                        let xs = x.map(|x| i16x8_load_extend_u8x8(x.add(i)));
                        for r in 0..WR {
                            let w = i16x8_load_extend_i8x8(w[r].add(i));
                            sums[0][r] = i32x4_add(sums[0][r], i32x4_dot_i16x8(xs[0], w));
                            sums[1][r] = i32x4_add(sums[1][r], i32x4_dot_i16x8(xs[1], w));
                        }
                        i += 8;
                    }
                    *acc = sums;
                }
                let mut out = [[0i32; WR]; TR];
                for t in 0..TR {
                    for r in 0..WR {
                        out[t][r] = total(acc[t][r]);
                        for j in whole..n {
                            out[t][r] += *x[t].add(j) as i32 * *w[r].add(j) as i32;
                        }
                    }
                }
                out
            }
        }
    }
}

/// `c[0] + c[1] x + c[2] x^2 ...`
#[inline(always)]
unsafe fn polynomial<K: Kernel, const N: usize>(x: K::F, c: [f32; N]) -> K::F {
    // SAFETY: the caller vouches for `K`.
    unsafe {
        let mut p = K::splat(c[N - 1]);
        let mut i = N - 1;
        while i > 0 {
            i -= 1;
            p = K::add(K::mul(p, x), K::splat(c[i]));
        }
        p
    }
}

/// `e^x` for `x <= 0`, good to about 1e-7 relative.
///
/// # Safety
/// The CPU must support `K`.
#[inline(always)]
pub unsafe fn exp_neg<K: Kernel>(x: K::F) -> K::F {
    // SAFETY: as documented.
    unsafe {
        // Split x into n * ln 2 + r, with r small enough for a short polynomial.
        let x = K::max(x, K::splat(-87.0));
        let n = K::add(K::mul(x, K::splat(std::f32::consts::LOG2_E)), K::splat(ROUND));
        let f = K::sub(n, K::splat(ROUND));
        let r = K::sub(x, K::mul(f, K::splat(0.693_359_4)));
        let r = K::add(r, K::mul(f, K::splat(2.121_944_4e-4)));
        let c = [1.0, 1.0, 0.5, 1.0 / 6.0, 1.0 / 24.0, 1.0 / 120.0, 1.0 / 720.0, 1.0 / 5040.0];
        K::mul(polynomial::<K, 8>(r, c), K::power_of_two(n))
    }
}

/// GELU with the exact error function rather than the tanh shortcut, as the model was trained.
///
/// # Safety
/// The CPU must support `K`.
#[inline(always)]
pub unsafe fn gelu<K: Kernel>(x: K::F) -> K::F {
    // SAFETY: as documented.
    unsafe {
        // Abramowitz and Stegun 7.1.26: erf to 1.5e-7.
        let (zero, one) = (K::splat(0.0), K::splat(1.0));
        let z = K::mul(x, K::splat(std::f32::consts::FRAC_1_SQRT_2));
        let a = K::if_negative(z, K::sub(zero, z), z);
        let t = K::div(one, K::add(one, K::mul(a, K::splat(0.327_591_1))));
        let p =
            polynomial::<K, 6>(t, [0.0, 0.254_829_6, -0.284_496_72, 1.421_413_8, -1.453_152_1, 1.061_405_4]);
        let tail = K::mul(K::mul(K::splat(0.5), p), exp_neg::<K>(K::sub(zero, K::mul(a, a))));
        K::mul(x, K::if_negative(z, tail, K::sub(one, tail)))
    }
}

/// Applies a function to every number in a list, sixteen at a time.
///
/// A macro and not a function that takes a closure: the compiler would build the closure without
/// the instruction set's features, and every operation in it would become a call.
macro_rules! map {
    ($K:ident, $xs:expr, |$v:ident| $e:expr) => {{
        let (chunks, rest) = ($xs).as_chunks_mut::<16>();
        for c in chunks {
            let $v = $K::load(c);
            $K::store($e, c);
        }
        if !rest.is_empty() {
            let mut c = [0f32; 16];
            c[..rest.len()].copy_from_slice(rest);
            let $v = $K::load(&c);
            $K::store($e, &mut c);
            rest.copy_from_slice(&c[..rest.len()]);
        }
    }};
}
pub(crate) use map;

/// Dot product in 16 lanes folded in a fixed order, so vector width cannot change the rounding. A
/// tail shorter than 16 is padded with zeros. Both lists have the same length.
///
/// # Safety
/// The CPU must support `K`.
#[inline(always)]
pub unsafe fn dot<K: Kernel>(a: &[f32], b: &[f32]) -> f32 {
    let ((ac, ar), (bc, br)) = (a.as_chunks::<16>(), b.as_chunks::<16>());
    let mut l = [0f32; 16];
    // SAFETY: as documented.
    unsafe {
        let mut sum = K::splat(0.0);
        for (a, b) in ac.iter().zip(bc) {
            sum = K::add(sum, K::mul(K::load(a), K::load(b)));
        }
        if !ar.is_empty() {
            let (mut a, mut b) = ([0f32; 16], [0f32; 16]);
            a[..ar.len()].copy_from_slice(ar);
            b[..br.len()].copy_from_slice(br);
            sum = K::add(sum, K::mul(K::load(&a), K::load(&b)));
        }
        K::store(sum, &mut l);
    }
    fold(l)
}

/// Sum, in the same lanes as [`dot`].
///
/// # Safety
/// The CPU must support `K`.
#[inline(always)]
pub unsafe fn sum<K: Kernel>(xs: &[f32]) -> f32 {
    let (chunks, rest) = xs.as_chunks::<16>();
    let mut l = [0f32; 16];
    // SAFETY: as documented.
    unsafe {
        let mut sum = K::splat(0.0);
        for c in chunks {
            sum = K::add(sum, K::load(c));
        }
        K::store(sum, &mut l);
    }
    for (l, x) in l.iter_mut().zip(rest) {
        *l += x;
    }
    fold(l)
}

#[inline(always)]
fn fold(l: [f32; 16]) -> f32 {
    let mut q = [0f32; 4];
    for i in 0..4 {
        q[i] = (l[i] + l[i + 4]) + (l[i + 8] + l[i + 12]);
    }
    (q[0] + q[1]) + (q[2] + q[3])
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Runs `check` once for every instruction set this CPU has.
    macro_rules! on_each {
        ($check:ident) => {
            // SAFETY: each kernel runs only where it was detected.
            unsafe {
                $check::<Portable>();
                #[cfg(target_arch = "x86_64")]
                {
                    if is_x86_feature_detected!("avx512vnni") {
                        $check::<x86::Avx512Vnni>();
                    }
                    if is_x86_feature_detected!("avx2") {
                        $check::<x86::Avx2>();
                    }
                }
                #[cfg(target_arch = "aarch64")]
                if std::arch::is_aarch64_feature_detected!("dotprod") {
                    $check::<arm::DotProd>();
                }
                #[cfg(all(target_family = "wasm", target_feature = "simd128"))]
                $check::<wasm::Simd128>();
            }
        };
    }

    #[test]
    fn exp_and_gelu_match_double_precision() {
        unsafe fn check<K: Kernel>() {
            // SAFETY: called through `on_each`.
            unsafe {
                let mut x: Vec<f32> = (0..20_003).map(|i| -(i as f32) * 0.004).collect();
                let want: Vec<f64> = x.iter().map(|&x| (x as f64).exp()).collect();
                map!(K, &mut x, |v| exp_neg::<K>(v));
                for (got, want) in x.iter().zip(want) {
                    assert!((*got as f64 - want).abs() <= want * 3e-7 + 1e-37, "{got} {want}");
                }
                // GELU(1) and GELU(-1), from the standard normal distribution function.
                let mut x = [1.0, -1.0, 0.0, 30.0, -30.0];
                map!(K, &mut x, |v| gelu::<K>(v));
                assert!((x[0] - 0.841_344_7).abs() < 5e-7 && (x[1] + 0.158_655_3).abs() < 5e-7);
                assert_eq!((x[2], x[3]), (0.0, 30.0));
                assert!(x[4].abs() < 1e-20);
            }
        }
        on_each!(check);
    }

    #[test]
    fn every_kernel_rounds_like_the_portable_one() {
        unsafe fn check<K: Kernel>() {
            for n in [1, 15, 16, 17, 384, 389] {
                let a: Vec<f32> = (0..n).map(|i| ((i * 7919 % 1000) as f32 - 500.0) * 0.0137).collect();
                let b: Vec<f32> = a.iter().rev().map(|v| v * 1.7 + 0.3).collect();
                // SAFETY: called through `on_each`.
                unsafe {
                    assert_eq!(dot::<K>(&a, &b).to_bits(), dot::<Portable>(&a, &b).to_bits());
                    assert_eq!(sum::<K>(&a).to_bits(), sum::<Portable>(&a).to_bits());
                    let (mut x, mut y) = (a.clone(), a);
                    map!(K, &mut x, |v| gelu::<K>(v));
                    map!(Portable, &mut y, |v| gelu::<Portable>(v));
                    assert!(x.iter().zip(&y).all(|(x, y)| x.to_bits() == y.to_bits()));
                }
            }
        }
        on_each!(check);
    }

    #[test]
    fn every_kernel_agrees_with_plain_arithmetic() {
        unsafe fn check<K: Kernel>() {
            for n in [1usize, 15, 16, 63, 64, 65, 384, 1536] {
                let x: [Vec<u8>; TR] =
                    std::array::from_fn(|t| (0..n).map(|i| (i * 97 + t * 31) as u8).collect());
                let w: [Vec<i8>; WR] =
                    std::array::from_fn(|r| (0..n).map(|i| (i * 53 + r * 7) as u8 as i8).collect());
                // SAFETY: every row is `n` long, and this is called through `on_each`.
                let got =
                    unsafe { K::dot(x.each_ref().map(|r| r.as_ptr()), w.each_ref().map(|r| r.as_ptr()), n) };
                for t in 0..TR {
                    for r in 0..WR {
                        assert_eq!(
                            got[t][r],
                            x[t].iter().zip(&w[r]).map(|(&a, &b)| a as i32 * b as i32).sum::<i32>()
                        );
                    }
                }
            }
        }
        on_each!(check);
    }
}
