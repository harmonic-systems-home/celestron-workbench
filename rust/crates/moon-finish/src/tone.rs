//! The JPEG: sharpened as far as the noise allows, and its tones stretched.

use crate::filter::{gaussian, mean};
use cwb_moon_stack::plane::Plane;
use rayon::prelude::*;
use serde::Serialize;

/// y = log(1 + k·x) / log(1 + k), black at the sky, white at the brightest
/// 0.05% of the Moon: lifts the maria about 1.8× and keeps the highlights.
pub const TONE_K: f32 = 3.0;
pub const QUALITY: u8 = 95;

const SIGMA: f32 = 1.5;
/// The noise sharpening may leave in the smoothest lit places, as a share of
/// the Moon's typical brightness.
const NOISE: f32 = 0.008;
const MOST: f32 = 8.0;

#[derive(Clone, Debug, Serialize)]
pub struct Sharpened {
    pub sigma_px: f32,
    pub amount: f64,
    pub noise_before_pct: f64,
    pub noise_after_pct: f64,
}

#[derive(Clone, Debug, Serialize)]
pub struct Jpeg {
    pub black: i64,
    pub white: i64,
    pub full_scale: u32,
    pub tone_k: f32,
    pub quality: u8,
    pub greyscale: bool,
    pub sharpen: Sharpened,
}

/// Between samples, as numpy has it.
pub fn percentile(mut v: Vec<f32>, p: f64) -> f32 {
    if v.is_empty() {
        return 0.0;
    }
    let at = (v.len() - 1) as f64 * p;
    let k = at as usize;
    let (_, low, above) = v.select_nth_unstable_by(k, f32::total_cmp);
    let low = *low;
    let high = above.iter().copied().fold(f32::MAX, f32::min);
    if above.is_empty() {
        low
    } else {
        low + (high - low) * (at - k as f64) as f32
    }
}

/// The noise in the Moon's smoothest lit places (the quietest 5%): a robust
/// spread of the fine residual there.
fn flat_noise(p: &Plane, lit: &[bool]) -> f32 {
    let smooth = mean(p, 2);
    let hp: Vec<f32> = p.v.iter().zip(&smooth.v).map(|(a, b)| a - b).collect();
    let size = Plane {
        w: p.w,
        h: p.h,
        v: hp.iter().map(|v| v.abs()).collect(),
    };
    let local = mean(&size, 10);
    let pick = |v: &[f32], on: &dyn Fn(usize) -> bool| -> Vec<f32> {
        (0..v.len())
            .filter(|&i| lit[i] && on(i))
            .map(|i| v[i])
            .collect()
    };
    let quiet = percentile(pick(&local.v, &|_| true), 0.05);
    let q = pick(&hp, &|i| local.v[i] <= quiet);
    let mid = percentile(q.clone(), 0.5);
    1.4826 * percentile(q.into_iter().map(|v| (v - mid).abs()).collect(), 0.5)
}

/// An unsharp mask as strong as the stack's noise allows.
pub fn sharpen(lum: &Plane) -> (Plane, Sharpened) {
    let bright = 0.3 * percentile(lum.v.clone(), 0.99);
    let lit: Vec<bool> = lum.v.iter().map(|v| *v > bright).collect();
    let level = percentile(lum.v.iter().copied().filter(|v| *v > bright).collect(), 0.5);
    let soft = gaussian(lum, SIGMA);
    let by = |k: f32| Plane {
        w: lum.w,
        h: lum.h,
        v: lum
            .v
            .par_iter()
            .zip(&soft.v)
            .map(|(a, b)| a + k * (a - b))
            .collect(),
    };
    let before = flat_noise(lum, &lit);
    let allowed = NOISE * level;
    let (mut lo, mut hi) = (0.0, MOST);
    if flat_noise(&by(MOST), &lit) <= allowed {
        lo = MOST;
    } else {
        for _ in 0..10 {
            let k = (lo + hi) / 2.0;
            if flat_noise(&by(k), &lit) <= allowed {
                lo = k;
            } else {
                hi = k;
            }
        }
    }
    let out = by(lo);
    let share = |v: f32| (f64::from(v / level.max(1.0)) * 1e4).round() / 100.0;
    let done = Sharpened {
        sigma_px: SIGMA,
        amount: (f64::from(lo) * 100.0).round() / 100.0,
        noise_before_pct: share(before),
        noise_after_pct: share(flat_noise(&out, &lit)),
    };
    (out, done)
}

/// The grey 8-bit picture. Colour in it would be only noise.
pub fn picture(lum: &Plane) -> (Vec<u8>, Jpeg) {
    let black = percentile(lum.v.clone(), 0.05);
    let most = lum.v.iter().copied().fold(0.0, f32::max);
    let floor = black + 0.1 * (most - black);
    let lit: Vec<f32> = lum.v.iter().copied().filter(|v| *v > floor).collect();
    let white = if lit.is_empty() {
        most
    } else {
        percentile(lit, 0.9995)
    };
    let (sharp, sharpen) = sharpen(lum);
    let range = (white - black).max(1.0);
    let px = sharp
        .v
        .par_iter()
        .map(|v| {
            let x = ((v - black) / range).max(0.0);
            let y = (TONE_K * x).ln_1p() / TONE_K.ln_1p();
            (y.min(1.0) * 255.0 + 0.5) as u8
        })
        .collect();
    (
        px,
        Jpeg {
            black: black.round() as i64,
            white: white.round() as i64,
            full_scale: 65535,
            tone_k: TONE_K,
            quality: QUALITY,
            greyscale: true,
            sharpen,
        },
    )
}
