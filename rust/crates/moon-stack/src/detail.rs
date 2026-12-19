//! How fine a stack's detail is, from the video itself: its frames are
//! averaged in two halves, and what both show is the Moon (with the air's
//! blur), and what only one shows is noise.

use crate::plane::Plane;
use rayon::prelude::*;
use rustfft::{FftPlanner, num_complex::Complex32};
use serde::{Deserialize, Serialize};

/// Edges of the bands of detail, by size (period) in pixels.
pub const SIZES: [f64; 11] = [40.0, 24.0, 16.0, 12.0, 9.0, 7.0, 5.6, 4.6, 3.8, 3.2, 2.6];
const BANDS: usize = SIZES.len() - 1;
const SIDE: usize = 96;
/// The Moon's own detail weakens with size as its period to this power, near
/// enough: chosen so the blur matches that measured against a map's renders
/// on eight December 2026 captures (ADR 0026).
const TERRAIN: f64 = 0.75;
/// The bands the blur is read from: finer ones are mostly noise, and what
/// the sensor does the same in every frame.
const READ: usize = 7;
/// Too few places say more about what is in them than about the blur.
const FEWEST: usize = 100;

/// Sums over the sunlit places looked at, so tiles can be added together.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Detail {
    pub places: usize,
    /// For each band: what the halves share, and each half's own power.
    pub shared: [f64; BANDS],
    pub first: [f64; BANDS],
    pub second: [f64; BANDS],
}

impl Detail {
    pub fn add(&mut self, o: &Self) {
        self.places += o.places;
        for k in 0..BANDS {
            self.shared[k] += o.shared[k];
            self.first[k] += o.first[k];
            self.second[k] += o.second[k];
        }
    }

    /// The halves' correlation in each band.
    pub fn agreement(&self) -> [f64; BANDS] {
        std::array::from_fn(|k| {
            let p = (self.first[k] * self.second[k]).sqrt();
            if p > 0.0 { self.shared[k] / p } else { 0.0 }
        })
    }
}

impl Detail {
    /// How wide a point of light is spread (full width at half its height,
    /// in pixels), from how fast the shared detail weakens towards the fine:
    /// lower is sharper. None with too little sunlit Moon to tell.
    pub fn blur_px(&self) -> Option<f64> {
        if self.places < FEWEST || self.shared[..READ].iter().any(|s| *s <= 0.0) {
            return None;
        }
        let (mut n, mut sum) = ([0.0f64; BANDS], [0.0f64; BANDS]);
        for i in 0..SIDE * SIDE {
            if let Some(k) = band(i) {
                n[k] += 1.0;
                sum[k] += frequency(i);
            }
        }
        // ln(amplitude) + TERRAIN·ln f = a - 2π²σ²f²
        let points: Vec<(f64, f64)> = (0..READ)
            .map(|k| {
                let f = sum[k] / n[k];
                (f * f, 0.5 * (self.shared[k] / n[k]).ln() + TERRAIN * f.ln())
            })
            .collect();
        let mean = |g: &dyn Fn(&(f64, f64)) -> f64| points.iter().map(g).sum::<f64>() / READ as f64;
        let (mx, my) = (mean(&|p| p.0), mean(&|p| p.1));
        let slope = mean(&|p| (p.0 - mx) * (p.1 - my)) / mean(&|p| (p.0 - mx).powi(2));
        let variance = -slope / (2.0 * std::f64::consts::PI.powi(2));
        Some((8.0 * 2f64.ln() * variance.max(0.0)).sqrt())
    }

    /// The size (period, in pixels) of the finest detail that stands clear
    /// of the noise: where the halves' agreement falls to a half.
    pub fn clear_px(&self) -> Option<f64> {
        if self.places < FEWEST {
            return None;
        }
        let size = |k: usize| (SIZES[k] * SIZES[k + 1]).sqrt();
        let a = self.agreement();
        let k = (1..BANDS).find(|&k| a[k] < 0.5).unwrap_or(BANDS);
        if k == BANDS {
            return Some(size(BANDS - 1));
        }
        let part = ((a[k - 1] - 0.5) / (a[k - 1] - a[k])).clamp(0.0, 1.0);
        Some(size(k - 1) * (size(k) / size(k - 1)).powf(part))
    }
}

/// Cycles a pixel of a spectrum's cell.
fn frequency(i: usize) -> f64 {
    let f = |k: usize| k.min(SIDE - k) as f64 / SIDE as f64;
    f(i % SIDE).hypot(f(i / SIDE))
}

fn band(i: usize) -> Option<usize> {
    let size = 1.0 / frequency(i);
    (0..BANDS).find(|&k| size < SIZES[k] && size >= SIZES[k + 1])
}

/// Compares two halves of one stack over their sunlit places.
pub fn compare(a: &Plane, b: &Plane) -> Detail {
    let mut bright: Vec<f32> = a.v.iter().step_by(7).copied().collect();
    bright.sort_by(f32::total_cmp);
    let lit = 0.1 * bright[(bright.len() - 1) * 99 / 100];
    let mut plan = FftPlanner::new();
    let fft = plan.plan_fft_forward(SIDE);
    let window: Vec<f32> = (0..SIDE)
        .map(|i| 0.5 - 0.5 * (std::f32::consts::TAU * (i as f32 + 0.5) / SIDE as f32).cos())
        .collect();
    let bands: Vec<Option<usize>> = (0..SIDE * SIDE).map(band).collect();
    let spectrum = |p: &Plane, x0: usize, y0: usize| -> Option<Vec<Complex32>> {
        let at = |i: usize| p.at(x0 + i % SIDE, y0 + i / SIDE);
        let n = SIDE * SIDE;
        let dark = (0..n).filter(|&i| at(i) < lit).count();
        // The limb would be the sharpest thing in it, and is in both halves.
        if dark * 10 > n {
            return None;
        }
        let mean = (0..n).map(at).sum::<f32>() / n as f32;
        let mut v: Vec<Complex32> = (0..n)
            .map(|i| {
                Complex32::new(
                    (at(i) / mean - 1.0) * window[i % SIDE] * window[i / SIDE],
                    0.0,
                )
            })
            .collect();
        for _ in 0..2 {
            fft.process(&mut v);
            for y in 0..SIDE {
                for x in 0..y {
                    v.swap(y * SIDE + x, x * SIDE + y);
                }
            }
        }
        Some(v)
    };
    let starts: Vec<(usize, usize)> = (0..(a.h + 1).saturating_sub(SIDE))
        .step_by(SIDE / 2)
        .flat_map(|y| {
            (0..(a.w + 1).saturating_sub(SIDE))
                .step_by(SIDE / 2)
                .map(move |x| (x, y))
        })
        .collect();
    let each: Vec<Detail> = starts
        .par_iter()
        .filter_map(|&(x, y)| {
            let (p, q) = (spectrum(a, x, y)?, spectrum(b, x, y)?);
            let mut d = Detail {
                places: 1,
                ..Detail::default()
            };
            for ((p, q), k) in p.iter().zip(&q).zip(&bands) {
                if let Some(k) = *k {
                    d.shared[k] += f64::from(p.re * q.re + p.im * q.im);
                    d.first[k] += f64::from(p.norm_sqr());
                    d.second[k] += f64::from(q.norm_sqr());
                }
            }
            Some(d)
        })
        .collect();
    let mut out = Detail::default();
    each.iter().for_each(|d| out.add(d));
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plane::blur;

    /// Detail at every size, weakening as the Moon's does, blurred, and a
    /// half's own noise.
    fn half(radius: usize, noise: f32, seed: u64) -> Plane {
        let grain = |seed: u64| {
            let mut r = seed;
            let v = (0..1000 * 800).map(|_| {
                r ^= r << 13;
                r ^= r >> 7;
                r ^= r << 17;
                (r >> 40) as f32 / (1u64 << 24) as f32 - 0.5
            });
            Plane {
                w: 1000,
                h: 800,
                v: v.collect(),
            }
        };
        let mut p = Plane::new(1000, 800);
        for (k, r) in [1usize, 2, 4, 8, 16].into_iter().enumerate() {
            let g = blur(&grain(100 + k as u64), r);
            p.v.iter_mut()
                .zip(&g.v)
                .for_each(|(a, b)| *a += b * (r as f32).powf(0.75));
        }
        let mut p = if radius > 0 { blur(&p, radius) } else { p };
        let n = grain(seed);
        p.v.iter_mut()
            .zip(&n.v)
            .for_each(|(a, b)| *a = 1000.0 * (1.0 + 0.2 * *a) + noise * b);
        p
    }

    #[test]
    fn tells_blur_from_noise() {
        let d = |r: usize, noise: f32| compare(&half(r, noise, 7), &half(r, noise, 8));
        let (sharp, soft, noisy) = (d(1, 5.0), d(2, 5.0), d(1, 40.0));
        assert!(sharp.places > 200);
        let (a, b, c) = (
            sharp.blur_px().unwrap(),
            soft.blur_px().unwrap(),
            noisy.blur_px().unwrap(),
        );
        assert!(b > 1.2 * a, "{a} {b}");
        assert!((c - a).abs() < 0.05 * a, "noise isn't blur: {a} {c}");
        assert!(noisy.clear_px().unwrap() > 1.2 * sharp.clear_px().unwrap());
    }

    #[test]
    fn says_nothing_of_sky() {
        let sky = Plane::new(300, 300);
        assert_eq!(compare(&sky, &sky).blur_px(), None);
    }
}
