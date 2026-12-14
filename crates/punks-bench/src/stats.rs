//! Uncertainty for a corpus whose samples come in packs.
//!
//! Sounds from one pack share a maker, a processing chain and often a source
//! recording, and every degraded copy of a sound shares that sound. Treating any
//! of them as independent makes intervals too narrow, so packs are resampled
//! whole.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::dsp::Rng;

const REPLICATES: usize = 2000;

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Estimate {
    pub mean: f32,
    /// 95% percentile interval.
    pub lo: f32,
    pub hi: f32,
    pub clusters: usize,
    pub n: usize,
}

/// Mean of `(cluster, value)` pairs with a cluster-bootstrap interval.
pub fn estimate<K: Ord>(values: impl IntoIterator<Item = (K, f32)>) -> Option<Estimate> {
    let mut clusters: BTreeMap<K, (f64, usize)> = BTreeMap::new();
    for (k, v) in values {
        let c = clusters.entry(k).or_default();
        c.0 += v as f64;
        c.1 += 1;
    }
    let clusters: Vec<(f64, usize)> = clusters.into_values().collect();
    let ratio = |picked: &mut dyn Iterator<Item = (f64, usize)>| {
        let (sum, n) = picked.fold((0.0, 0), |(s, n), (cs, cn)| (s + cs, n + cn));
        (sum / n as f64) as f32
    };
    if clusters.is_empty() {
        return None;
    }
    let mut rng = Rng::new(11);
    let mut boot: Vec<f32> = (0..REPLICATES)
        .map(|_| ratio(&mut (0..clusters.len()).map(|_| clusters[rng.below(clusters.len())])))
        .collect();
    boot.sort_by(f32::total_cmp);
    Some(Estimate {
        mean: ratio(&mut clusters.iter().copied()),
        lo: boot[REPLICATES / 40],
        hi: boot[REPLICATES - 1 - REPLICATES / 40],
        clusters: clusters.len(),
        n: clusters.iter().map(|c| c.1).sum(),
    })
}

pub fn mean(v: impl IntoIterator<Item = f32>) -> f32 {
    let (mut sum, mut n) = (0.0, 0.0);
    for x in v {
        sum += x;
        n += 1.0;
    }
    if n == 0.0 {
        0.0
    } else {
        sum / n
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repeated_evidence_from_one_cluster_does_not_narrow_the_interval() {
        let packs = [0.1, 0.9, 0.4, 0.6, 0.2, 0.8];
        let width = |copies: usize| {
            let rows = packs
                .iter()
                .enumerate()
                .flat_map(|(p, v)| std::iter::repeat_n((p, *v), copies));
            let e = estimate(rows).unwrap();
            assert!((e.mean - 0.5).abs() < 1e-6);
            e.hi - e.lo
        };
        assert!((width(1) - width(100)).abs() < 1e-6);
        assert!(width(1) > 0.3);
    }

    #[test]
    fn nothing_measured_gives_no_estimate() {
        assert_eq!(estimate(Vec::<(u8, f32)>::new()), None);
    }
}
