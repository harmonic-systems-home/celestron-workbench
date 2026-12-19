//! Single-channel pictures and the few operations stacking needs.

use crate::ser::Pattern;

#[derive(Clone, Debug)]
pub struct Plane {
    pub w: usize,
    pub h: usize,
    pub v: Vec<f32>,
}

impl Plane {
    pub fn new(w: usize, h: usize) -> Self {
        Self {
            w,
            h,
            v: vec![0.0; w * h],
        }
    }

    pub fn from_fn(w: usize, h: usize, f: impl Fn(usize, usize) -> f32) -> Self {
        let mut v = Vec::with_capacity(w * h);
        for y in 0..h {
            for x in 0..w {
                v.push(f(x, y));
            }
        }
        Self { w, h, v }
    }

    pub fn at(&self, x: usize, y: usize) -> f32 {
        self.v[y * self.w + x]
    }

    /// Bilinear sample; None outside the picture.
    pub fn sample(&self, x: f32, y: f32) -> Option<f32> {
        if !(x >= 0.0 && y >= 0.0 && x <= (self.w - 1) as f32 && y <= (self.h - 1) as f32) {
            return None;
        }
        let (x0, y0) = ((x as usize).min(self.w - 2), (y as usize).min(self.h - 2));
        let (fx, fy) = (x - x0 as f32, y - y0 as f32);
        let i = y0 * self.w + x0;
        let top = self.v[i] * (1.0 - fx) + self.v[i + 1] * fx;
        let low = self.v[i + self.w] * (1.0 - fx) + self.v[i + self.w + 1] * fx;
        Some(top * (1.0 - fy) + low * fy)
    }
}

/// Each 2×2 cell's mean: for a colour sensor, one red, two green, one blue,
/// whatever the pattern.
pub fn half_size(raw: &[f32], w: usize, h: usize) -> Plane {
    Plane::from_fn(w / 2, h / 2, |x, y| {
        let i = 2 * y * w + 2 * x;
        (raw[i] + raw[i + 1] + raw[i + w] + raw[i + w + 1]) / 4.0
    })
}

/// A (2r+1)-square running mean, edges clamped, done twice: near a Gaussian.
pub fn blur(p: &Plane, r: usize) -> Plane {
    let once = |p: &Plane| columns(&rows(p, r), r);
    once(&once(p))
}

fn rows(p: &Plane, r: usize) -> Plane {
    let mut out = Plane::new(p.w, p.h);
    let k = (2 * r + 1) as f32;
    let last = p.w - 1;
    for (src, dst) in p.v.chunks_exact(p.w).zip(out.v.chunks_exact_mut(p.w)) {
        // f64, so a long row's running sum doesn't drift.
        let mut sum: f64 = f64::from(src[0]) * r as f64;
        for i in 0..=r {
            sum += f64::from(src[i.min(last)]);
        }
        for x in 0..p.w {
            dst[x] = sum as f32 / k;
            sum += f64::from(src[(x + r + 1).min(last)]) - f64::from(src[x.saturating_sub(r)]);
        }
    }
    out
}

fn columns(p: &Plane, r: usize) -> Plane {
    let mut out = Plane::new(p.w, p.h);
    let k = (2 * r + 1) as f32;
    let last = p.h - 1;
    let row = |y: usize| &p.v[y * p.w..(y + 1) * p.w];
    let mut sum: Vec<f64> = row(0).iter().map(|&v| f64::from(v) * r as f64).collect();
    for i in 0..=r {
        for (s, &v) in sum.iter_mut().zip(row(i.min(last))) {
            *s += f64::from(v);
        }
    }
    for y in 0..p.h {
        for (d, &s) in out.v[y * p.w..(y + 1) * p.w].iter_mut().zip(&sum) {
            *d = s as f32 / k;
        }
        let (add, sub) = (row((y + r + 1).min(last)), row(y.saturating_sub(r)));
        for ((s, &a), &b) in sum.iter_mut().zip(add).zip(sub) {
            *s += f64::from(a) - f64::from(b);
        }
    }
    out
}

/// Craters and the limb, without the finest noise, glow or a cloud's gradient.
pub fn band(p: &Plane) -> Plane {
    let mut fine = blur(p, 1);
    let broad = blur(p, 6);
    for (a, b) in fine.v.iter_mut().zip(&broad.v) {
        *a -= b;
    }
    fine
}

/// Central differences, zero on the border.
pub fn gradients(p: &Plane) -> (Plane, Plane) {
    let (mut gx, mut gy) = (Plane::new(p.w, p.h), Plane::new(p.w, p.h));
    for y in 1..p.h - 1 {
        for x in 1..p.w - 1 {
            let i = y * p.w + x;
            gx.v[i] = (p.v[i + 1] - p.v[i - 1]) / 2.0;
            gy.v[i] = (p.v[i + p.w] - p.v[i - p.w]) / 2.0;
        }
    }
    (gx, gy)
}

/// Red, green and blue at every pixel, interleaved: each colour's missing
/// samples are the mean of its nearest ones. A mono frame gives one channel.
pub fn colours(raw: &[f32], w: usize, h: usize, pattern: Pattern) -> (Vec<f32>, usize) {
    let Pattern::Bayer { red } = pattern else {
        return (raw.to_vec(), 1);
    };
    let mut out = vec![0.0; w * h * 3];
    // Mirrored about the edge pixel, so a neighbour keeps its colour.
    let edge = |i: isize, n: usize| -> usize {
        if i < 0 {
            (-i) as usize
        } else if i as usize >= n {
            2 * (n - 1) - i as usize
        } else {
            i as usize
        }
    };
    for y in 0..h {
        let (up, down) = (edge(y as isize - 1, h) * w, edge(y as isize + 1, h) * w);
        let here = y * w;
        let red_row = y % 2 == red.0;
        for x in 0..w {
            let (l, r) = (edge(x as isize - 1, w), edge(x as isize + 1, w));
            let across = (raw[here + l] + raw[here + r]) / 2.0;
            let along = (raw[up + x] + raw[down + x]) / 2.0;
            let own = raw[here + x];
            let red_col = x % 2 == red.1;
            let px = match (red_row, red_col) {
                (true, true) | (false, false) => {
                    let corners = (raw[up + l] + raw[up + r] + raw[down + l] + raw[down + r]) / 4.0;
                    let green = (across + along) / 2.0;
                    if red_row {
                        [own, green, corners]
                    } else {
                        [corners, green, own]
                    }
                }
                (true, false) => [across, own, along],
                (false, true) => [along, own, across],
            };
            out[(here + x) * 3..(here + x) * 3 + 3].copy_from_slice(&px);
        }
    }
    (out, 3)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blur_keeps_a_flat_picture_and_a_spot_s_total() {
        let flat = Plane::from_fn(40, 30, |_, _| 3.0);
        assert!(blur(&flat, 6).v.iter().all(|v| (v - 3.0).abs() < 1e-5));
        let mut spot = Plane::new(41, 41);
        spot.v[20 * 41 + 20] = 1.0;
        let b = blur(&spot, 3);
        assert!((b.v.iter().sum::<f32>() - 1.0).abs() < 1e-4);
        assert!((b.at(17, 20) - b.at(23, 20)).abs() < 1e-7);
        assert!((b.at(20, 17) - b.at(17, 20)).abs() < 1e-7);
    }

    #[test]
    fn every_pattern_gives_back_a_flat_colour() {
        for red in [(0, 0), (0, 1), (1, 0), (1, 1)] {
            let (w, h) = (8, 6);
            let raw: Vec<f32> = (0..w * h)
                .map(|i| match ((i / w) % 2 == red.0, (i % w) % 2 == red.1) {
                    (true, true) => 10.0,
                    (false, false) => 30.0,
                    _ => 20.0,
                })
                .collect();
            let (rgb, n) = colours(&raw, w, h, Pattern::Bayer { red });
            assert_eq!(n, 3);
            for px in rgb.as_chunks::<3>().0 {
                assert_eq!(*px, [10.0, 20.0, 30.0]);
            }
        }
    }
}
