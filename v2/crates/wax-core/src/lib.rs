//! The logic of Wax, with no clock, files, network or model inside.
//!
//! Everything here takes values and returns values, so any step can be replayed from its inputs.
//! Results are the same on every platform: comparisons count bits, and the little float arithmetic
//! there is avoids library functions whose last digit differs between systems.

#[cfg(target_endian = "big")]
compile_error!("Wax stores numbers low byte first and does not support big-endian processors");

pub mod brief;
mod checksum;
pub mod code;
mod company;
pub mod index;
pub mod passage;
pub mod rules;
pub mod segment;

pub use checksum::checksum;

#[cfg(test)]
pub(crate) mod testing {
    /// A small repeatable source of numbers for tests.
    pub struct Rng(u64);
    impl Rng {
        pub fn new(seed: u64) -> Self {
            Self(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1)
        }
        pub fn next(&mut self) -> u64 {
            let mut x = self.0;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            self.0 = x;
            x.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }
        pub fn below(&mut self, n: u64) -> u64 {
            self.next() % n
        }
        pub fn unit(&mut self) -> f32 {
            (self.next() >> 40) as f32 / (1u64 << 24) as f32
        }
    }
}
