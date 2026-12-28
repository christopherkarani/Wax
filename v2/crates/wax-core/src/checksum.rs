//! A quick checksum for catching damage, not tampering.

/// Reads 32 bytes a step.
pub fn checksum(b: &[u8]) -> u64 {
    const M: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut lanes = [1u64, 2, 3, 4].map(|i| M.wrapping_mul(i) ^ b.len() as u64);
    let mix = |h: u64, w: u64| (h ^ w).wrapping_mul(M).rotate_left(29);
    let (chunks, rest) = b.as_chunks::<32>();
    for c in chunks {
        for (l, w) in lanes.iter_mut().zip(c.as_chunks::<8>().0) {
            *l = mix(*l, u64::from_le_bytes(*w));
        }
    }
    let mut h = lanes.into_iter().fold(M, mix);
    for &b in rest {
        h = mix(h, b as u64 + 1);
    }
    h ^ h >> 32
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::Rng;

    #[test]
    fn notices_any_changed_bit_and_any_cut() {
        let mut r = Rng::new(8);
        let data: Vec<u8> = (0..200).map(|_| r.next() as u8).collect();
        for n in 0..data.len() {
            let want = checksum(&data[..n]);
            assert_ne!(want, checksum(&data[..n + 1]));
            for bit in 0..8 * n {
                let mut bad = data[..n].to_vec();
                bad[bit / 8] ^= 1 << (bit % 8);
                assert_ne!(want, checksum(&bad), "{n} {bit}");
            }
        }
    }
}
