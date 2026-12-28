//! Sets of whole numbers that mostly follow one another, such as the lines of a log that are here.

use std::ops::RangeInclusive;

/// In order, with a gap between any two.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(from = "Vec<(u64, u64)>", into = "Vec<(u64, u64)>")]
pub(crate) struct Ranges(Vec<(u64, u64)>);

impl From<Vec<(u64, u64)>> for Ranges {
    fn from(all: Vec<(u64, u64)>) -> Self {
        let mut r = Self::default();
        all.into_iter().for_each(|(first, last)| r.add(first..=last));
        r
    }
}
impl From<Ranges> for Vec<(u64, u64)> {
    fn from(r: Ranges) -> Self {
        r.0
    }
}

impl Ranges {
    pub fn add(&mut self, r: RangeInclusive<u64>) {
        let (mut first, mut last) = r.into_inner();
        if first > last {
            return;
        }
        // Those that it touches become one with it.
        let from = self.0.partition_point(|x| x.1.saturating_add(1) < first);
        let to = self.0.partition_point(|x| x.0 <= last.saturating_add(1)).max(from);
        for x in &self.0[from..to] {
            (first, last) = (first.min(x.0), last.max(x.1));
        }
        self.0.splice(from..to, [(first, last)]);
    }
    pub fn add_all(&mut self, other: &Self) {
        other.iter().for_each(|r| self.add(r));
    }
    pub fn iter(&self) -> impl Iterator<Item = RangeInclusive<u64>> {
        self.0.iter().map(|&(first, last)| first..=last)
    }
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
    pub fn has(&self, n: u64) -> bool {
        self.0.get(self.0.partition_point(|x| x.1 < n)).is_some_and(|x| x.0 <= n)
    }
    /// What of these is not in the other.
    pub fn without(&self, other: &Self) -> Self {
        let mut left = Vec::new();
        'next: for &(mut first, last) in &self.0 {
            let from = other.0.partition_point(|x| x.1 < first);
            for x in other.0[from..].iter().take_while(|x| x.0 <= last) {
                if x.0 > first {
                    left.push((first, x.0 - 1));
                }
                match x.1.checked_add(1) {
                    Some(n) => first = n,
                    None => continue 'next,
                }
            }
            if first <= last {
                left.push((first, last));
            }
        }
        Self(left)
    }
}

#[cfg(test)]
mod tests {
    use super::Ranges;
    use std::collections::BTreeSet;

    #[test]
    fn agrees_with_a_set() {
        let mut seed = 1u64;
        let mut below = |n: u64| {
            seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
            (seed >> 33) % n
        };
        for _ in 0..500 {
            let mut both = [(Ranges::default(), BTreeSet::new()), (Ranges::default(), BTreeSet::new())];
            for (r, set) in &mut both {
                for _ in 0..below(8) {
                    let first = below(40);
                    let last = first + below(6);
                    r.add(first..=last);
                    set.extend(first..=last);
                }
                assert_eq!(r.iter().flatten().collect::<Vec<_>>(), set.iter().copied().collect::<Vec<_>>());
                assert!(r.0.windows(2).all(|w| w[0].1 + 1 < w[1].0), "{r:?}");
                assert!((0..50).all(|n| r.has(n) == set.contains(&n)));
            }
            let [(a, x), (b, y)] = both;
            let left: Vec<u64> = x.difference(&y).copied().collect();
            assert_eq!(a.without(&b).iter().flatten().collect::<Vec<_>>(), left);
            let mut all = a;
            all.add_all(&b);
            assert_eq!(all.iter().flatten().collect::<BTreeSet<_>>(), x.union(&y).copied().collect());
        }
    }

    #[test]
    #[allow(clippy::reversed_empty_ranges)]
    fn goes_to_the_ends() {
        let mut r = Ranges::default();
        r.add(5..=4);
        assert!(r.is_empty());
        r.add(0..=0);
        r.add(u64::MAX..=u64::MAX);
        r.add(1..=u64::MAX - 1);
        assert_eq!(r.0, [(0, u64::MAX)]);
        assert!(r.without(&r).is_empty());
    }
}
