//! The mosaic in memory, and its files.

use anyhow::{Context, Result, bail};
use cwb_moon_stack::plane::Plane;
use rayon::prelude::*;
use std::{fs::File, io::BufReader, io::BufWriter, path::Path};
use tiff::{
    decoder::{Decoder, DecodingResult, Limits},
    encoder::{Compression, TiffEncoder, colortype},
};

pub struct Picture {
    /// Red, green and blue, 0 to 65535.
    pub rgb: [Plane; 3],
    /// How far each pixel is covered by a tile, 0 to 1.
    pub alpha: Vec<f32>,
    /// From a grey camera: the three are the same, and one is written.
    pub mono: bool,
}

impl Picture {
    pub fn w(&self) -> usize {
        self.rgb[0].w
    }

    pub fn h(&self) -> usize {
        self.rgb[0].h
    }

    /// The stitch's 16-bit TIFF: colour or grey, with alpha.
    pub fn read(path: &Path) -> Result<Self> {
        let file = File::open(path).with_context(|| format!("opening {}", path.display()))?;
        let mut d = Decoder::new(BufReader::new(file))?.with_limits(Limits::unlimited());
        let (w, h) = d.dimensions()?;
        let (w, h) = (w as usize, h as usize);
        let DecodingResult::U16(v) = d.read_image()? else {
            bail!("{} isn't 16 bits a channel", path.display());
        };
        let n = v.len() / (w * h).max(1);
        if n != 2 && n != 4 {
            bail!("{} isn't a fresh stitch (it has no alpha)", path.display());
        }
        let mono = n == 2;
        Ok(Self {
            rgb: [0, 1, 2].map(|c| Plane {
                w,
                h,
                v: v.chunks_exact(n)
                    .map(|p| f32::from(p[if mono { 0 } else { c }]))
                    .collect(),
            }),
            alpha: v
                .chunks_exact(n)
                .map(|p| f32::from(p[n - 1]) / 65535.0)
                .collect(),
            mono,
        })
    }

    pub fn grey(&self) -> Plane {
        let [r, g, b] = &self.rgb;
        Plane {
            w: r.w,
            h: r.h,
            v: (0..r.v.len())
                .map(|i| (r.v[i] + g.v[i] + b.v[i]) / 3.0)
                .collect(),
        }
    }

    pub fn covered(&self) -> Vec<bool> {
        self.alpha.iter().map(|a| *a > 0.5).collect()
    }

    /// Turned clockwise as seen, by `deg`, on a canvas cut to what is covered.
    pub fn turned(&self, deg: f64) -> Self {
        let (w, h) = (self.w() as f64, self.h() as f64);
        let (s, c) = deg.to_radians().sin_cos();
        let nw = (w * c.abs() + h * s.abs()).round() as usize;
        let nh = (w * s.abs() + h * c.abs()).round() as usize;
        let alpha = Plane {
            w: self.w(),
            h: self.h(),
            v: self.alpha.clone(),
        };
        let turn = |f: &(dyn Fn(f64, f64) -> f32 + Sync)| {
            let mut out = Plane::new(nw, nh);
            out.v.par_chunks_mut(nw).enumerate().for_each(|(y, row)| {
                let v = y as f64 - (nh - 1) as f64 / 2.0;
                for (x, o) in row.iter_mut().enumerate() {
                    let u = x as f64 - (nw - 1) as f64 / 2.0;
                    *o = f(
                        c * u + s * v + (w - 1.0) / 2.0,
                        c * v - s * u + (h - 1.0) / 2.0,
                    );
                }
            });
            out
        };
        let cover = turn(&|x, y| alpha.sample(x as f32, y as f32).unwrap_or(0.0));
        let rgb = [0, 1, 2].map(|k| turn(&|x, y| lanczos(&self.rgb[k], x, y)));
        let (mut x0, mut x1, mut y0, mut y1) = (nw, 0, nh, 0);
        for (i, a) in cover.v.iter().enumerate() {
            if *a > 0.0 {
                let (x, y) = (i % nw, i / nw);
                (x0, x1, y0, y1) = (x0.min(x), x1.max(x + 1), y0.min(y), y1.max(y + 1));
            }
        }
        if x0 >= x1 {
            (x0, x1, y0, y1) = (0, nw, 0, nh);
        }
        let cut = |p: &Plane| Plane::from_fn(x1 - x0, y1 - y0, |x, y| p.at(x + x0, y + y0));
        Self {
            rgb: rgb.each_ref().map(cut),
            alpha: cut(&cover).v,
            mono: self.mono,
        }
    }

    /// 16 bits a channel, for editing by hand; no alpha.
    pub fn write(&self, path: &Path) -> Result<()> {
        let channels = if self.mono { 1 } else { 3 };
        let mut px = Vec::with_capacity(self.alpha.len() * channels);
        for i in 0..self.alpha.len() {
            px.extend(
                self.rgb[..channels]
                    .iter()
                    .map(|c| c.v[i].round().clamp(0.0, 65535.0) as u16),
            );
        }
        let file = File::create(path).with_context(|| format!("creating {}", path.display()))?;
        let mut enc = TiffEncoder::new(BufWriter::new(file))?.with_compression(Compression::Lzw);
        let (w, h) = (self.w() as u32, self.h() as u32);
        if self.mono {
            enc.write_image::<colortype::Gray16>(w, h, &px)?;
        } else {
            enc.write_image::<colortype::RGB16>(w, h, &px)?;
        }
        Ok(())
    }

    /// Which pixels any tile covered, as a black and white PNG: on the black
    /// sky an uncovered place and the sky look the same.
    pub fn write_coverage(covered: &[bool], w: usize, path: &Path) -> Result<()> {
        let h = covered.len() / w;
        let mut bits = vec![0u8; w.div_ceil(8) * h];
        for (i, _) in covered.iter().enumerate().filter(|(_, c)| **c) {
            bits[(i / w) * w.div_ceil(8) + (i % w) / 8] |= 0x80 >> ((i % w) % 8);
        }
        let file = File::create(path).with_context(|| format!("creating {}", path.display()))?;
        let mut enc = png::Encoder::new(BufWriter::new(file), w as u32, h as u32);
        enc.set_color(png::ColorType::Grayscale);
        enc.set_depth(png::BitDepth::One);
        enc.write_header()?.write_image_data(&bits)?;
        Ok(())
    }
}

/// Lanczos, three lobes: keeps fine detail where bilinear would blur it.
/// Held to its nearest pixels' range, so it can't ring. 0 off the picture.
fn lanczos(p: &Plane, x: f64, y: f64) -> f32 {
    let (x0, y0) = (x.floor(), y.floor());
    if x < 0.0 || y < 0.0 || x > (p.w - 1) as f64 || y > (p.h - 1) as f64 {
        return 0.0;
    }
    let weights = |t: f64| {
        let mut k = [0.0f64; 6];
        for (i, v) in k.iter_mut().enumerate() {
            let d = (i as f64 - 2.0 - t) * std::f64::consts::PI;
            *v = if d.abs() < 1e-9 {
                1.0
            } else {
                3.0 * d.sin() * (d / 3.0).sin() / (d * d)
            };
        }
        let sum: f64 = k.iter().sum();
        k.map(|v| v / sum)
    };
    let (kx, ky) = (weights(x - x0), weights(y - y0));
    let col = |i: usize| (x0 as isize + i as isize - 2).clamp(0, p.w as isize - 1) as usize;
    let line = |j: usize| (y0 as isize + j as isize - 2).clamp(0, p.h as isize - 1) as usize;
    let mut sum = 0.0;
    let (mut lo, mut hi) = (f32::MAX, f32::MIN);
    for (j, b) in ky.iter().enumerate() {
        let row = &p.v[line(j) * p.w..][..p.w];
        for (i, a) in kx.iter().enumerate() {
            let v = row[col(i)];
            sum += a * b * f64::from(v);
            if (1..=4).contains(&i) && (1..=4).contains(&j) {
                (lo, hi) = (lo.min(v), hi.max(v));
            }
        }
    }
    (sum as f32).clamp(lo, hi)
}
