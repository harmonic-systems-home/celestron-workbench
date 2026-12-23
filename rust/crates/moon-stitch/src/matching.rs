//! Where two tiles overlap, and by how much patches of the overlap differ.

use crate::tile::{Tile, detail};
use cwb_moon_stack::plane::Plane;
use rayon::prelude::*;

/// The views of one tile that matching uses.
pub struct Views {
    pub coarse: Plane,
    pub fine: Plane,
    /// The fine view's brightness, for comparing exposures.
    pub grey: Plane,
}

pub const COARSE: usize = 4;
pub const FINE: usize = 2;

impl Views {
    pub fn of(t: &Tile) -> Self {
        let grey = t.grey(FINE);
        Self {
            coarse: detail(&t.grey(COARSE)),
            fine: detail(&grey),
            grey,
        }
    }
}

/// How well b fits a when b's pixel (x, y) is a's (x+dx, y+dy): the
/// correlation over their overlap; None if that is too small or plain.
fn agreement(a: &Plane, b: &Plane, dx: isize, dy: isize, least: usize) -> Option<f32> {
    let span = |d: isize, na: usize, nb: usize| {
        let lo = d.max(0);
        let hi = (na as isize).min(nb as isize + d);
        (lo, hi)
    };
    let (x0, x1) = span(dx, a.w, b.w);
    let (y0, y1) = span(dy, a.h, b.h);
    if x1 - x0 < 8 || y1 - y0 < 8 || ((x1 - x0) * (y1 - y0)) as usize <= least {
        return None;
    }
    let n = (x1 - x0) as usize;
    let (mut sa, mut sb, mut aa, mut bb, mut ab) = (0.0f64, 0.0f64, 0.0f64, 0.0f64, 0.0f64);
    for y in y0..y1 {
        let i = y as usize * a.w + x0 as usize;
        let j = (y - dy) as usize * b.w + (x0 - dx) as usize;
        let s = sums(&a.v[i..i + n], &b.v[j..j + n]);
        sa += f64::from(s[0]);
        sb += f64::from(s[1]);
        aa += f64::from(s[2]);
        bb += f64::from(s[3]);
        ab += f64::from(s[4]);
    }
    let m = (n as isize * (y1 - y0)) as f64;
    let (va, vb) = (aa - sa * sa / m, bb - sb * sb / m);
    // Under one count of 65535 of detail is noise.
    if va < m || vb < m {
        return None;
    }
    Some(((ab - sa * sb / m) / (va * vb).sqrt()) as f32)
}

/// Sums of a, b, a², b² and ab, in lanes the compiler can vectorize.
fn sums(a: &[f32], b: &[f32]) -> [f32; 5] {
    let mut l = [[0.0f32; 8]; 5];
    let (ca, ra) = a.as_chunks::<8>();
    let (cb, rb) = b.as_chunks::<8>();
    for (p, q) in ca.iter().zip(cb) {
        for k in 0..8 {
            l[0][k] += p[k];
            l[1][k] += q[k];
            l[2][k] += p[k] * p[k];
            l[3][k] += q[k] * q[k];
            l[4][k] += p[k] * q[k];
        }
    }
    let mut s = l.map(|v| v.iter().sum::<f32>());
    for (p, q) in ra.iter().zip(rb) {
        s[0] += p;
        s[1] += q;
        s[2] += p * p;
        s[3] += q * q;
        s[4] += p * q;
    }
    s
}

/// Two tiles matched: j's centre less i's, in pixels.
#[derive(Clone, Copy, Debug)]
pub struct Link {
    pub i: usize,
    pub j: usize,
    pub dx: f64,
    pub dy: f64,
    pub score: f32,
}

/// A match may be this far from the log's shift, in pixels, at least: the
/// log is right to a minute or two of arc, and searched further a
/// crescent's limb matches itself falsely. 200 px is two minutes with the
/// ASI482MC but one with the ASI662MC: `reach` scales it to the camera
/// (2026-12-22: the log was off by 150″ between two rows, and three rows
/// were placed by the log alone).
pub const REACH: f64 = 200.0;
/// How far the log may be off between neighbours, in arcseconds.
pub const REACH_ARCSEC: f64 = 180.0;

/// The search reach in pixels for this scale (arcseconds a pixel).
pub fn reach(arcsec_per_pixel: f64) -> f64 {
    (REACH_ARCSEC / arcsec_per_pixel).max(REACH)
}
/// The least share of a frame two tiles must share, and the least agreement.
const LEAST_SHARE: f64 = 0.06;
const LEAST_SCORE: f32 = 0.5;

/// Matches tile j to tile i near the shift (j less i) the log gives.
pub fn link(
    i: usize,
    j: usize,
    tiles: &[Tile],
    views: &[Views],
    logged: (f64, f64),
    reach: f64,
) -> Option<Link> {
    let (a, b) = (&views[i].coarse, &views[j].coarse);
    let (ta, tb) = (&tiles[i], &tiles[j]);
    let s = COARSE as f64;
    // Covered parts may start at different places in the frame.
    let corner = (tb.left - ta.left, tb.top - ta.top);
    let to_cells = |d: f64, c: f64| ((d + c) / s).round() as isize;
    let (cx, cy) = (to_cells(logged.0, corner.0), to_cells(logged.1, corner.1));
    let r = (reach / s) as isize;
    let least = (LEAST_SHARE * (a.w * a.h) as f64) as usize;
    let (mut best, mut at) = (LEAST_SCORE, None);
    for dy in cy - r..=cy + r {
        for dx in cx - r..=cx + r {
            // Two tiles on one spot match on the sensor's pattern alone.
            let off = (dx as f64 * s - corner.0, dy as f64 * s - corner.1);
            if off.0.abs() < 6.0 * s && off.1.abs() < 6.0 * s {
                continue;
            }
            if let Some(v) = agreement(a, b, dx, dy, least)
                && v > best
            {
                (best, at) = (v, Some((dx, dy)));
            }
        }
    }
    let (dx, dy) = at?;
    let k = (COARSE / FINE) as isize;
    let (a, b) = (&views[i].fine, &views[j].fine);
    let least = (0.05 * (a.w * a.h) as f64) as usize;
    let (mut best, mut at) = (LEAST_SCORE, None);
    for ey in dy * k - k..=dy * k + k {
        for ex in dx * k - k..=dx * k + k {
            if let Some(v) = agreement(a, b, ex, ey, least)
                && v > best
            {
                (best, at) = (v, Some((ex, ey)));
            }
        }
    }
    let (ex, ey) = at?;
    Some(Link {
        i,
        j,
        dx: (ex * FINE as isize) as f64 - corner.0,
        dy: (ey * FINE as isize) as f64 - corner.1,
        score: best,
    })
}

/// The same spot of the Moon in two tiles, each place from its frame's centre.
#[derive(Clone, Copy, Debug)]
pub struct Pair {
    pub i: usize,
    pub j: usize,
    pub p: (f64, f64),
    pub q: (f64, f64),
    pub score: f32,
    /// The patch's brightness in each tile.
    pub level: (f32, f32),
}

/// Half a patch, the spacing of patches, and how far each is sought, in
/// cells of the fine view.
const HALF: usize = 24;
const SPACING: usize = 24;
const SEEK: isize = 10;
const LEAST_PATCH: f32 = 0.75;

/// Matches patches all over a link's overlap.
pub fn patches(l: &Link, tiles: &[Tile], views: &[Views], lit: f32) -> Vec<Pair> {
    let (ta, tb) = (&tiles[l.i], &tiles[l.j]);
    let (a, b) = (&views[l.i].fine, &views[l.j].fine);
    let f = FINE as f64;
    let dx = ((l.dx + tb.left - ta.left) / f).round() as isize;
    let dy = ((l.dy + tb.top - ta.top) / f).round() as isize;
    let edge = HALF as isize;
    let mut centres = Vec::new();
    for y in (HALF..a.h.saturating_sub(HALF)).step_by(SPACING) {
        for x in (HALF..a.w.saturating_sub(HALF)).step_by(SPACING) {
            let (u, v) = (x as isize - dx, y as isize - dy);
            let room = edge + SEEK + 1;
            if u >= room && v >= room && u + room <= b.w as isize && v + room <= b.h as isize {
                centres.push((x, y, u as usize, v as usize));
            }
        }
    }
    let spread = |p: &Plane, x: usize, y: usize| {
        let (mut s, mut s2) = (0.0f64, 0.0f64);
        for r in y - HALF..y + HALF {
            for v in &p.v[r * p.w + x - HALF..r * p.w + x + HALF] {
                s += f64::from(*v);
                s2 += f64::from(v * v);
            }
        }
        let n = (4 * HALF * HALF) as f64;
        (s2 / n - (s / n).powi(2)).max(0.0).sqrt()
    };
    centres
        .par_iter()
        .filter_map(|&(x, y, u, v)| {
            let level = |g: &Plane, x: usize, y: usize| {
                let mut s = 0.0;
                for r in y - HALF..y + HALF {
                    s += g.v[r * g.w + x - HALF..r * g.w + x + HALF]
                        .iter()
                        .sum::<f32>();
                }
                s / (4 * HALF * HALF) as f32
            };
            let la = level(&views[l.i].grey, x, y);
            // Detail worth matching: well over a stack's noise.
            if la < lit || spread(a, x, y) < 0.004 * f64::from(la) {
                return None;
            }
            let side = (2 * SEEK + 1) as usize;
            let mut map = vec![-1.0f32; side * side];
            let (mut best, mut at) = (LEAST_PATCH, None);
            for ey in -SEEK..=SEEK {
                for ex in -SEEK..=SEEK {
                    let (cu, cv) = ((u as isize + ex) as usize, (v as isize + ey) as usize);
                    let mut t = [0.0f64; 5];
                    for r in 0..2 * HALF {
                        let i = (y - HALF + r) * a.w + x - HALF;
                        let j = (cv - HALF + r) * b.w + cu - HALF;
                        let s = sums(&a.v[i..i + 2 * HALF], &b.v[j..j + 2 * HALF]);
                        t.iter_mut().zip(s).for_each(|(t, s)| *t += f64::from(s));
                    }
                    let n = (4 * HALF * HALF) as f64;
                    let (va, vb) = (t[2] - t[0] * t[0] / n, t[3] - t[1] * t[1] / n);
                    let c = if va > 0.0 && vb > 0.0 {
                        ((t[4] - t[0] * t[1] / n) / (va * vb).sqrt()) as f32
                    } else {
                        -1.0
                    };
                    map[((ey + SEEK) as usize) * side + (ex + SEEK) as usize] = c;
                    if c > best {
                        (best, at) = (c, Some((ex, ey)));
                    }
                }
            }
            let (ex, ey) = at?;
            if ex.abs() == SEEK || ey.abs() == SEEK {
                return None;
            }
            let m = |x: isize, y: isize| map[((y + SEEK) as usize) * side + (x + SEEK) as usize];
            // A peak that is only a ridge (a smooth limb) says where along
            // one line, not where: skip it.
            let cx = m(ex - 1, ey) - 2.0 * best + m(ex + 1, ey);
            let cy = m(ex, ey - 1) - 2.0 * best + m(ex, ey + 1);
            let cxy = (m(ex + 1, ey + 1) - m(ex - 1, ey + 1) - m(ex + 1, ey - 1)
                + m(ex - 1, ey - 1))
                / 4.0;
            let (half_sum, det) = ((cx + cy) / 2.0, cx * cy - cxy * cxy);
            let root = (half_sum * half_sum - det).max(0.0).sqrt();
            let (flat, steep) = (-(half_sum + root), -(half_sum - root));
            if det <= 0.0 || flat < 0.1 * steep || flat < 0.002 {
                return None;
            }
            let gx = (m(ex + 1, ey) - m(ex - 1, ey)) / 2.0;
            let gy = (m(ex, ey + 1) - m(ex, ey - 1)) / 2.0;
            let sx = (-(cy * gx - cxy * gy) / det).clamp(-1.0, 1.0);
            let sy = (-(cx * gy - cxy * gx) / det).clamp(-1.0, 1.0);
            // A patch's middle is half a cell before its centre index.
            let (px, py) = (x as f64 - 0.5, y as f64 - 0.5);
            let qx = (u as isize + ex) as f64 + f64::from(sx) - 0.5;
            let qy = (v as isize + ey) as f64 + f64::from(sy) - 0.5;
            let lb = level(
                &views[l.j].grey,
                (u as isize + ex) as usize,
                (v as isize + ey) as usize,
            );
            Some(Pair {
                i: l.i,
                j: l.j,
                p: ta.place(px, py, FINE),
                q: tb.place(qx, qy, FINE),
                score: best,
                level: (la, lb),
            })
        })
        .collect()
}
