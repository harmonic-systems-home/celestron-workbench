//! The Moon's limb in a picture, and where its lit half points.

use crate::filter::{eroded, gaussian, grown};
use crate::tone::percentile;
use cwb_moon_stack::plane::Plane;

/// A circle, in the picture's pixels.
#[derive(Clone, Copy, Debug)]
pub struct Circle {
    pub x: f64,
    pub y: f64,
    pub r: f64,
}

/// Work is done at about this size.
const SIZE: f64 = 1500.0;

fn smaller(lum: &Plane, covered: &[bool]) -> (usize, Plane, Vec<bool>) {
    let k = ((lum.w.max(lum.h) as f64 / SIZE).round() as usize).max(1);
    let (w, h) = (lum.w.div_ceil(k), lum.h.div_ceil(k));
    let a = Plane::from_fn(w, h, |x, y| lum.at(x * k, y * k));
    let c: Vec<bool> = (0..w * h)
        .map(|i| covered[(i / w) * k * lum.w + (i % w) * k])
        .collect();
    (k, gaussian(&a, 1.0), eroded(&c, w, 4, true))
}

/// A fit to the lit area's sharpest edge, which is the limb (the
/// terminator's is soft), outliers left out.
pub fn limb_circle(lum: &Plane, covered: &[bool]) -> Option<Circle> {
    let (k, a, cov) = smaller(lum, covered);
    let (w, h) = (a.w, a.h);
    let seen: Vec<f32> =
        a.v.iter()
            .zip(&cov)
            .filter(|(_, c)| **c)
            .map(|(v, _)| *v)
            .collect();
    let bright = 0.25 * percentile(seen, 0.995);
    let lit: Vec<bool> =
        a.v.iter()
            .zip(&cov)
            .map(|(v, c)| *c && *v > bright)
            .collect();
    let lit = grown(&eroded(&lit, w, 2, true), w, 2);
    let lit = filled(&largest(&lit, w)?, w);
    let (inner, well_in) = (eroded(&lit, w, 1, true), eroded(&cov, w, 3, true));
    let mut edge: Vec<(f64, f64, f32)> = Vec::new();
    for y in 1..h - 1 {
        for x in 1..w - 1 {
            let i = y * w + x;
            if lit[i] && !inner[i] && well_in[i] {
                edge.push((x as f64, y as f64, slope(&a, x, y)));
            }
        }
    }
    if edge.len() < 50 {
        return None;
    }
    let sharp = percentile(edge.iter().map(|e| e.2).collect(), 0.5);
    let edge: Vec<(f64, f64)> = edge
        .iter()
        .filter(|e| e.2 > sharp)
        .map(|e| (e.0, e.1))
        .collect();
    if edge.len() < 3 {
        return None;
    }
    // Circles through three points at a time: the one most others lie on.
    let mut rng = 0x9e37_79b9_7f4a_7c15u64;
    let mut pick = || {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        edge[(rng >> 33) as usize % edge.len()]
    };
    let near = |c: &Circle, p: &(f64, f64)| ((p.0 - c.x).hypot(p.1 - c.y) - c.r).abs() < 1.5;
    let mut best: (usize, Option<Circle>) = (0, None);
    for _ in 0..2000 {
        let Some(c) = fit(&[pick(), pick(), pick()]) else {
            continue;
        };
        let n = edge.iter().filter(|p| near(&c, p)).count();
        if n > best.0 {
            best = (n, Some(c));
        }
    }
    let c = best.1?;
    let on: Vec<(f64, f64)> = edge.into_iter().filter(|p| near(&c, p)).collect();
    let c = fit(&on)?;
    let k = k as f64;
    Some(Circle {
        x: c.x * k,
        y: c.y * k,
        r: c.r * k,
    })
}

fn slope(a: &Plane, x: usize, y: usize) -> f32 {
    let d = |x0: usize, y0: usize, x1: usize, y1: usize| a.at(x1, y1) - a.at(x0, y0);
    let gx =
        d(x - 1, y - 1, x + 1, y - 1) + 2.0 * d(x - 1, y, x + 1, y) + d(x - 1, y + 1, x + 1, y + 1);
    let gy =
        d(x - 1, y - 1, x - 1, y + 1) + 2.0 * d(x, y - 1, x, y + 1) + d(x + 1, y - 1, x + 1, y + 1);
    gx.hypot(gy)
}

/// The least-squares circle through points (Kåsa's).
fn fit(p: &[(f64, f64)]) -> Option<Circle> {
    let n = p.len() as f64;
    let (mx, my) = (
        p.iter().map(|q| q.0).sum::<f64>() / n,
        p.iter().map(|q| q.1).sum::<f64>() / n,
    );
    let (mut xx, mut xy, mut yy, mut xz, mut yz, mut zz) = (0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    for q in p {
        let (x, y) = (q.0 - mx, q.1 - my);
        let z = x * x + y * y;
        xx += x * x;
        xy += x * y;
        yy += y * y;
        xz += x * z;
        yz += y * z;
        zz += z;
    }
    let det = xx * yy - xy * xy;
    if det <= 1e-9 * (xx + yy).powi(2) {
        return None;
    }
    let (a, b) = (
        (xz * yy - yz * xy) / det / 2.0,
        (yz * xx - xz * xy) / det / 2.0,
    );
    Some(Circle {
        x: a + mx,
        y: b + my,
        r: (zz / n + a * a + b * b).sqrt(),
    })
}

/// Spreads from `from` through places where `open`.
fn flood(from: Vec<usize>, w: usize, open: &[bool], seen: &mut [bool]) -> Vec<usize> {
    let h = open.len() / w;
    let mut todo: Vec<usize> = from.into_iter().filter(|&i| open[i] && !seen[i]).collect();
    todo.iter().for_each(|&i| seen[i] = true);
    let mut k = 0;
    while k < todo.len() {
        let i = todo[k];
        k += 1;
        let (x, y) = (i % w, i / w);
        let next = [
            (x > 0).then(|| i - 1),
            (x + 1 < w).then_some(i + 1),
            (y > 0).then(|| i - w),
            (y + 1 < h).then_some(i + w),
        ];
        for j in next.into_iter().flatten() {
            if open[j] && !seen[j] {
                seen[j] = true;
                todo.push(j);
            }
        }
    }
    todo
}

fn largest(m: &[bool], w: usize) -> Option<Vec<bool>> {
    let mut seen = vec![false; m.len()];
    let mut best = Vec::new();
    for i in 0..m.len() {
        if m[i] && !seen[i] {
            let part = flood(vec![i], w, m, &mut seen);
            if part.len() > best.len() {
                best = part;
            }
        }
    }
    let mut out = vec![false; m.len()];
    best.iter().for_each(|&i| out[i] = true);
    (!best.is_empty()).then_some(out)
}

fn filled(m: &[bool], w: usize) -> Vec<bool> {
    let h = m.len() / w;
    let open: Vec<bool> = m.iter().map(|v| !v).collect();
    let rim = (0..m.len())
        .filter(|i| i % w == 0 || i % w == w - 1 || i / w == 0 || i / w == h - 1)
        .collect();
    let mut outside = vec![false; m.len()];
    flood(rim, w, &open, &mut outside);
    outside.into_iter().map(|v| !v).collect()
}

#[derive(Clone, Copy, Debug)]
pub struct Lit {
    /// Degrees.
    pub clockwise_from_up: f64,
    pub lit_arc_deg: f64,
}

/// Round the limb in tenths of a degree.
const ROUND: usize = 3600;

/// Where the bright limb points: the middle of the lit half of the limb,
/// which spans 180°, cusp to cusp, whatever the phase. None when the lit arc
/// measures under 100° or over 200° (near full or new), or its ends aren't
/// covered.
pub fn lit_direction(lum: &Plane, covered: &[bool]) -> Option<Lit> {
    let c = limb_circle(lum, covered)?;
    let (k, a, cov) = smaller(lum, covered);
    let k = k as f64;
    let (cx, cy, r) = (c.x / k, c.y / k, c.r / k);
    let place = |i: usize, f: f64| {
        let t = (i as f64 / 10.0).to_radians();
        (cx + f * r * t.sin(), cy - f * r * t.cos())
    };
    let ring: Vec<f32> = (0..ROUND)
        .map(|i| {
            [0.975, 0.98, 0.985, 0.99]
                .iter()
                .map(|&f| {
                    let (x, y) = place(i, f);
                    a.sample(x as f32, y as f32).unwrap_or(0.0)
                })
                .sum::<f32>()
                / 4.0
        })
        .collect();
    let ring: Vec<f32> = (0..ROUND)
        .map(|i| {
            (0..15)
                .map(|d| ring[(i + ROUND + d - 7) % ROUND])
                .sum::<f32>()
                / 15.0
        })
        .collect();
    let level = 0.1 * percentile(ring.clone(), 0.95);
    let on: Vec<bool> = ring.iter().map(|v| *v > level).collect();
    let start = on.iter().position(|v| !v)?;
    // The longest lit run, from an unlit place round to it.
    let (mut best, mut run) = ((0, 0), 0);
    for i in 0..ROUND {
        run = if on[(start + i) % ROUND] { run + 1 } else { 0 };
        if run > best.1 {
            best = (i + 1 - run, run);
        }
    }
    let span = best.1 as f64 / 10.0;
    if !(100.0..=200.0).contains(&span) {
        return None;
    }
    let inside = |i: usize| {
        let (x, y) = place((start + i) % ROUND, 0.98);
        let (x, y) = (x.round(), y.round());
        x >= 0.0
            && y >= 0.0
            && (x as usize) < a.w
            && (y as usize) < a.h
            && cov[y as usize * a.w + x as usize]
    };
    if !inside(best.0) || !inside(best.0 + best.1 - 1) {
        return None;
    }
    let mid = (start + best.0) as f64 + (best.1 - 1) as f64 / 2.0;
    Some(Lit {
        clockwise_from_up: (mid % ROUND as f64) / 10.0,
        lit_arc_deg: span,
    })
}
