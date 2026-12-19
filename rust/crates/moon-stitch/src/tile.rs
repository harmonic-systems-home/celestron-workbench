//! A stacked tile and the views of it that matching needs.

use anyhow::{Context, Result, bail, ensure};
use cwb_moon_stack::plane::{Plane, blur};
use std::{fs::File, io::BufReader, path::Path};
use tiff::{
    ColorType,
    decoder::{Decoder, DecodingResult, Limits},
};

/// The part of the frame a stack covers, in colour. Places in a tile are
/// from the frame's centre, so a trimmed stack and a whole one agree.
#[derive(Clone)]
pub struct Tile {
    pub w: usize,
    pub h: usize,
    /// Where the covered part's first pixel is, from the frame's centre.
    pub left: f64,
    pub top: f64,
    /// Red, green, blue, interleaved.
    pub rgb: Vec<u16>,
}

/// Gives grey tiles (a simple stack's) the raw colours' strengths when the
/// others are in colour, so balancing the colours leaves them grey too.
pub fn tint_grey(tiles: &mut [Tile]) {
    let grey: Vec<bool> = tiles
        .iter()
        .map(|t| {
            t.rgb
                .as_chunks::<3>()
                .0
                .iter()
                .all(|p| p[0] == p[1] && p[1] == p[2])
        })
        .collect();
    if grey.iter().all(|g| *g) || !grey.contains(&true) {
        return;
    }
    let mut sum = [0.0f64; 3];
    for (t, _) in tiles.iter().zip(&grey).filter(|(_, g)| !**g) {
        for p in t.rgb.as_chunks::<3>().0 {
            for c in 0..3 {
                sum[c] += f64::from(p[c]);
            }
        }
    }
    // A grey stack smoothed the sensor's cells: half green, a quarter each
    // of red and blue.
    let whole = (sum[0] + 2.0 * sum[1] + sum[2]) / 4.0;
    if whole <= 0.0 {
        return;
    }
    let k = sum.map(|v| v / whole);
    for (t, _) in tiles.iter_mut().zip(&grey).filter(|(_, g)| **g) {
        for p in t.rgb.as_chunks_mut::<3>().0 {
            for c in 0..3 {
                p[c] = (f64::from(p[c]) * k[c]).min(65535.0) as u16;
            }
        }
    }
}

impl Tile {
    /// `rgb` covering the whole frame.
    pub fn whole(w: usize, h: usize, rgb: Vec<u16>) -> Self {
        assert_eq!(rgb.len(), w * h * 3);
        Self {
            w,
            h,
            left: -((w - 1) as f64) / 2.0,
            top: -((h - 1) as f64) / 2.0,
            rgb,
        }
    }

    /// A 16-bit TIFF, grey or colour, with or without alpha. One smaller
    /// than the frame (PSS trims) is taken to sit in its middle.
    pub fn read(path: &Path) -> Result<Self> {
        Self::decode(path).with_context(|| format!("{}", path.display()))
    }

    fn decode(path: &Path) -> Result<Self> {
        let mut d =
            Decoder::new(BufReader::new(File::open(path)?))?.with_limits(Limits::unlimited());
        let (w, h) = d.dimensions()?;
        let (w, h) = (w as usize, h as usize);
        let (n, alpha) = match d.colortype()? {
            ColorType::Gray(16) => (1, false),
            ColorType::GrayA(16) => (2, true),
            ColorType::RGB(16) => (3, false),
            ColorType::RGBA(16) => (4, true),
            ColorType::Multiband {
                bit_depth: 16,
                num_samples: s @ (2 | 4),
            } => (s as usize, true),
            other => bail!("{other:?} isn't supported"),
        };
        let DecodingResult::U16(v) = d.read_image()? else {
            bail!("not 16-bit");
        };
        ensure!(v.len() == w * h * n, "unexpected size");
        // The covered part: a rectangle, as stackers leave it.
        let (mut x0, mut x1, mut y0, mut y1) = (0, w, 0, h);
        if alpha {
            let on = |x: usize, y: usize| v[(y * w + x) * n + n - 1] > 0;
            let (mx, my) = (w / 2, h / 2);
            ensure!(on(mx, my), "nothing in the middle");
            x0 = (0..w).find(|&x| on(x, my)).unwrap_or(0);
            x1 = (0..w).rev().find(|&x| on(x, my)).map_or(w, |x| x + 1);
            y0 = (0..h).find(|&y| on(mx, y)).unwrap_or(0);
            y1 = (0..h).rev().find(|&y| on(mx, y)).map_or(h, |y| y + 1);
        }
        ensure!(x1 - x0 >= 128 && y1 - y0 >= 128, "too small");
        let mut rgb = Vec::with_capacity((x1 - x0) * (y1 - y0) * 3);
        for y in y0..y1 {
            for x in x0..x1 {
                let px = &v[(y * w + x) * n..];
                if n < 3 {
                    rgb.extend_from_slice(&[px[0]; 3]);
                } else {
                    rgb.extend_from_slice(&px[..3]);
                }
            }
        }
        Ok(Self {
            w: x1 - x0,
            h: y1 - y0,
            left: x0 as f64 - (w - 1) as f64 / 2.0,
            top: y0 as f64 - (h - 1) as f64 / 2.0,
            rgb,
        })
    }

    /// The mean of the colours, each `step`×`step` cell averaged.
    pub fn grey(&self, step: usize) -> Plane {
        let (w, h) = (self.w / step, self.h / step);
        let mut out = Plane::new(w, h);
        for y in 0..h * step {
            let row = &self.rgb[y * self.w * 3..];
            let line = &mut out.v[(y / step) * w..(y / step + 1) * w];
            for (x, o) in line.iter_mut().enumerate() {
                for v in &row[x * step * 3..(x + 1) * step * 3] {
                    *o += f32::from(*v);
                }
            }
        }
        let k = 1.0 / (3 * step * step) as f32;
        out.v.iter_mut().for_each(|v| *v *= k);
        out
    }

    /// Where cell (x, y) of a `step`-reduced view has its centre.
    pub fn place(&self, x: f64, y: f64, step: usize) -> (f64, f64) {
        let s = step as f64;
        (
            self.left + x * s + (s - 1.0) / 2.0,
            self.top + y * s + (s - 1.0) / 2.0,
        )
    }
}

/// Craters and the limb, not glow or cloud; less the sensor's row and column
/// pattern, which every tile shares.
pub fn detail(grey: &Plane) -> Plane {
    let mut b = blur(grey, 1);
    let broad = blur(grey, 6);
    for (a, c) in b.v.iter_mut().zip(&broad.v) {
        *a -= c;
    }
    let (w, h) = (b.w, b.h);
    let columns: Vec<f32> = (0..w)
        .map(|x| (0..h).map(|y| b.v[y * w + x]).sum::<f32>() / h as f32)
        .collect();
    for row in b.v.chunks_exact_mut(w) {
        row.iter_mut().zip(&columns).for_each(|(v, c)| *v -= c);
        let m = row.iter().sum::<f32>() / w as f32;
        row.iter_mut().for_each(|v| *v -= m);
    }
    b
}

pub fn percentile(v: &[f32], p: f64) -> f32 {
    if v.is_empty() {
        return 0.0;
    }
    let mut s = v.to_vec();
    let k = ((s.len() - 1) as f64 * p).round() as usize;
    *s.select_nth_unstable_by(k, f32::total_cmp).1
}
