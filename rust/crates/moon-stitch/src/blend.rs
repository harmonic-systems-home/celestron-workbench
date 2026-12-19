//! Tiles to one picture.

use crate::place::Pose;
use crate::tile::Tile;
use cwb_moon_stack::plane::{Plane, blur};
use rayon::prelude::*;

/// 16 bits a channel: red, green, blue, and alpha (65535 where any tile is).
#[derive(Clone)]
pub struct Canvas {
    pub w: usize,
    pub h: usize,
    pub rgba: Vec<u16>,
}

/// Detail changes from one tile to the next over this many pixels, and
/// brightness over a frame edge's distance up to this many.
const SEAM: f32 = 32.0;
const WIDE: f32 = 250.0;
/// A stack's outermost pixels saw fewer frames.
const MARGIN: f32 = 6.0;
/// Brightness means coarser than about this many pixels: a running mean
/// over 2·LOW+1 cells of 4 px, twice.
const LOW: usize = 6;

struct Ready<'a> {
    tile: &'a Tile,
    pose: &'a Pose,
    gain: f32,
    low: [Plane; 3],
    /// Near the Moon, not open sky, in 4-px cells.
    near: Plane,
    /// The canvas rows and columns it can reach.
    rows: (f64, f64),
    columns: (f64, f64),
}

/// `top` is the sunlit Moon's brightness. Sky well past the limb is left
/// out, so a tile a little out of place can't cut into a neighbour's limb.
pub fn blend(tiles: &[(&Tile, &Pose, f32)], side: usize, top: f32) -> Canvas {
    let ready: Vec<Ready> = tiles
        .par_iter()
        .map(|&(tile, pose, gain)| prepare(tile, pose, gain, top))
        .collect();
    let mid = (side - 1) as f64 / 2.0;
    let mut rgba = vec![0u16; side * side * 4];
    rgba.par_chunks_mut(side * 4)
        .enumerate()
        .for_each(|(y, row)| line(&ready, y as f64 - mid, mid, row));
    trimmed(&Canvas {
        w: side,
        h: side,
        rgba,
    })
}

/// Without the rows and columns no tile reaches.
fn trimmed(c: &Canvas) -> Canvas {
    let on = |x: usize, y: usize| c.rgba[(y * c.w + x) * 4 + 3] > 0;
    let rows: Vec<usize> = (0..c.h).filter(|&y| (0..c.w).any(|x| on(x, y))).collect();
    let columns: Vec<usize> = (0..c.w).filter(|&x| (0..c.h).any(|y| on(x, y))).collect();
    let (Some(&y0), Some(&y1), Some(&x0), Some(&x1)) =
        (rows.first(), rows.last(), columns.first(), columns.last())
    else {
        return c.clone();
    };
    let mut rgba = Vec::with_capacity((y1 - y0 + 1) * (x1 - x0 + 1) * 4);
    for y in y0..=y1 {
        rgba.extend_from_slice(&c.rgba[(y * c.w + x0) * 4..(y * c.w + x1 + 1) * 4]);
    }
    Canvas {
        w: x1 - x0 + 1,
        h: y1 - y0 + 1,
        rgba,
    }
}

fn prepare<'a>(tile: &'a Tile, pose: &'a Pose, gain: f32, top: f32) -> Ready<'a> {
    let (w, h) = (tile.w / 4, tile.h / 4);
    let low = [0, 1, 2].map(|c| {
        let p = Plane::from_fn(w, h, |x, y| {
            let mut s = 0.0;
            for r in 0..4 {
                for k in 0..4 {
                    s += f32::from(tile.rgb[((y * 4 + r) * tile.w + x * 4 + k) * 3 + c]);
                }
            }
            s / 16.0
        });
        blur(&p, LOW)
    });
    let grey = tile.grey(4);
    let lit = Plane::from_fn(w, h, |x, y| f32::from(grey.at(x, y) > 0.04 * top));
    let mut near = blur(&lit, 4);
    near.v.iter_mut().for_each(|v| *v = f32::from(*v > 1e-3));
    let corners = [
        (tile.left, tile.top),
        (tile.left + tile.w as f64, tile.top),
        (tile.left, tile.top + tile.h as f64),
        (tile.left + tile.w as f64, tile.top + tile.h as f64),
    ]
    .map(|p| pose.rigid(p));
    let range = |f: fn(&(f64, f64)) -> f64| {
        let v = corners.iter().map(f);
        (
            v.clone().fold(f64::MAX, f64::min) - 20.0,
            v.fold(f64::MIN, f64::max) + 20.0,
        )
    };
    Ready {
        tile,
        pose,
        gain,
        low,
        near,
        rows: range(|c| c.1),
        columns: range(|c| c.0),
    }
}

fn line(ready: &[Ready], y: f64, mid: f64, row: &mut [u16]) {
    let here: Vec<&Ready> = ready
        .iter()
        .filter(|r| y >= r.rows.0 && y <= r.rows.1)
        .collect();
    let mut seen: Vec<(&Ready, f32, f32, f32)> = Vec::with_capacity(8);
    for (n, out) in row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
        let x = n as f64 - mid;
        seen.clear();
        for r in &here {
            if x < r.columns.0 || x > r.columns.1 {
                continue;
            }
            let p = r.pose.find(x, y);
            let (u, v) = ((p.0 - r.tile.left) as f32, (p.1 - r.tile.top) as f32);
            let (w, h) = (r.tile.w as f32, r.tile.h as f32);
            let edge = u.min(v).min(w - 1.0 - u).min(h - 1.0 - v) - MARGIN;
            if edge <= 0.0 {
                continue;
            }
            let cell = |a: f32, n: usize| ((a / 4.0) as usize).min(n - 1);
            if r.near.at(cell(u, r.near.w), cell(v, r.near.h)) > 0.0 {
                seen.push((r, u, v, edge));
            }
        }
        if seen.is_empty() {
            continue;
        }
        let most = seen.iter().map(|s| s.3).fold(0.0, f32::max);
        let (mut low, mut high) = ([0.0f32; 3], [0.0f32; 3]);
        let (mut wl, mut wh) = (0.0f32, 0.0f32);
        for &(r, u, v, edge) in &seen {
            let a = edge.min(WIDE);
            let b = (edge - (most - SEAM).max(0.0)).max(0.0);
            wl += a;
            wh += b;
            let (cu, cv) = (
                ((u - 1.5) / 4.0).clamp(0.0, (r.near.w - 1) as f32),
                ((v - 1.5) / 4.0).clamp(0.0, (r.near.h - 1) as f32),
            );
            let l = [0, 1, 2].map(|c| r.low[c].sample(cu, cv).unwrap_or(0.0));
            for c in 0..3 {
                low[c] += a * r.gain * l[c];
            }
            if b > 0.0 {
                let s = cubic(r.tile, u, v);
                for c in 0..3 {
                    high[c] += b * r.gain * (s[c] - l[c]);
                }
            }
        }
        for c in 0..3 {
            out[c] = (low[c] / wl + high[c] / wh).round().clamp(0.0, 65535.0) as u16;
        }
        out[3] = 65535;
    }
}

/// Catmull-Rom sample, at least a pixel inside the tile.
fn cubic(t: &Tile, u: f32, v: f32) -> [f32; 3] {
    let weights = |f: f32| {
        let (f2, f3) = (f * f, f * f * f);
        [
            0.5 * (-f + 2.0 * f2 - f3),
            0.5 * (2.0 - 5.0 * f2 + 3.0 * f3),
            0.5 * (f + 4.0 * f2 - 3.0 * f3),
            0.5 * (f3 - f2),
        ]
    };
    let (x, y) = (
        (u as usize).clamp(1, t.w - 3),
        (v as usize).clamp(1, t.h - 3),
    );
    let (kx, ky) = (weights(u - x as f32), weights(v - y as f32));
    let mut out = [0.0; 3];
    for (j, b) in ky.iter().enumerate() {
        let i = ((y + j - 1) * t.w + x - 1) * 3;
        let px = &t.rgb[i..i + 12];
        for (c, o) in out.iter_mut().enumerate() {
            let mut s = 0.0;
            for (n, a) in kx.iter().enumerate() {
                s += a * f32::from(px[n * 3 + c]);
            }
            *o += b * s;
        }
    }
    out
}
