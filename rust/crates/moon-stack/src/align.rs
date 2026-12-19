//! How far one picture is shifted from another, whole or place by place.
//! A shift (dx, dy) means: the reference's (x, y) is at (x+dx, y+dy).

use crate::plane::{Plane, blur, gradients};
use rustfft::{Fft, FftPlanner, num_complex::Complex32};
use std::sync::Arc;

/// Whole-picture cross-correlation by FFT against one reference.
pub struct Correlator {
    w: usize,
    h: usize,
    window: Vec<f32>,
    fwd: [Arc<dyn Fft<f32>>; 2],
    inv: [Arc<dyn Fft<f32>>; 2],
    reference: Vec<Complex32>,
}

impl Correlator {
    pub fn new(reference: &Plane) -> Self {
        let (w, h) = (reference.w, reference.h);
        let hann = |i: usize, n: usize| {
            0.5 - 0.5 * (std::f32::consts::TAU * i as f32 / (n - 1) as f32).cos()
        };
        let window = Plane::from_fn(w, h, |x, y| hann(x, w) * hann(y, h)).v;
        let mut plan = FftPlanner::new();
        let mut c = Self {
            w,
            h,
            window,
            fwd: [plan.plan_fft_forward(w), plan.plan_fft_forward(h)],
            inv: [plan.plan_fft_inverse(w), plan.plan_fft_inverse(h)],
            reference: Vec::new(),
        };
        c.reference = c.spectrum(reference);
        c
    }

    fn spectrum(&self, p: &Plane) -> Vec<Complex32> {
        let mut f: Vec<Complex32> =
            p.v.iter()
                .zip(&self.window)
                .map(|(v, k)| Complex32::new(v * k, 0.0))
                .collect();
        self.fwd[0].process(&mut f);
        let mut t = transpose(&f, self.w, self.h);
        self.fwd[1].process(&mut t);
        t
    }

    /// The shift to the nearest pixel.
    pub fn shift(&self, p: &Plane) -> (f32, f32) {
        let mut f = self.spectrum(p);
        for (a, b) in f.iter_mut().zip(&self.reference) {
            *a *= b.conj();
        }
        self.inv[1].process(&mut f);
        let mut t = transpose(&f, self.h, self.w);
        self.inv[0].process(&mut t);
        let best = t
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.re.total_cmp(&b.1.re))
            .map_or(0, |(i, _)| i);
        let signed = |i: usize, n: usize| {
            if i > n / 2 {
                i as f32 - n as f32
            } else {
                i as f32
            }
        };
        (signed(best % self.w, self.w), signed(best / self.w, self.h))
    }
}

fn transpose(v: &[Complex32], w: usize, h: usize) -> Vec<Complex32> {
    let mut out = vec![Complex32::default(); v.len()];
    const B: usize = 32;
    for y0 in (0..h).step_by(B) {
        for x0 in (0..w).step_by(B) {
            for y in y0..(y0 + B).min(h) {
                for x in x0..(x0 + B).min(w) {
                    out[x * h + y] = v[y * w + x];
                }
            }
        }
    }
    out
}

/// Points every `step` pixels over a picture, with a value at each.
#[derive(Clone, Debug)]
pub struct Grid {
    pub nx: usize,
    pub ny: usize,
    pub step: usize,
}

impl Grid {
    pub fn over(w: usize, h: usize, step: usize) -> Self {
        Self {
            nx: w.div_ceil(step) + 1,
            ny: h.div_ceil(step) + 1,
            step,
        }
    }

    pub fn len(&self) -> usize {
        self.nx * self.ny
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// The picture's values at the points (the last ones clamped to its edge).
    pub fn read(&self, p: &Plane) -> Vec<f32> {
        let mut out = Vec::with_capacity(self.len());
        for j in 0..self.ny {
            for i in 0..self.nx {
                out.push(p.at((i * self.step).min(p.w - 1), (j * self.step).min(p.h - 1)));
            }
        }
        out
    }

    /// Between the points, for each x of 0..w of row y: bilinear.
    pub fn row(&self, values: &[f32], x0: f32, dx: f32, y: f32, out: &mut [f32]) {
        let gy = (y / self.step as f32).clamp(0.0, (self.ny - 1) as f32);
        let j = (gy as usize).min(self.ny - 2);
        let fy = gy - j as f32;
        let line: Vec<f32> = (0..self.nx)
            .map(|i| values[j * self.nx + i] * (1.0 - fy) + values[(j + 1) * self.nx + i] * fy)
            .collect();
        for (n, o) in out.iter_mut().enumerate() {
            let gx = ((x0 + dx * n as f32) / self.step as f32).clamp(0.0, (self.nx - 1) as f32);
            let i = (gx as usize).min(self.nx - 2);
            let fx = gx - i as f32;
            *o = line[i] * (1.0 - fx) + line[i + 1] * fx;
        }
    }
}

/// A frame's shifts: the whole frame's, and what is left at each grid point.
#[derive(Clone, Debug)]
pub struct Field {
    pub whole: (f32, f32),
    pub dx: Vec<f32>,
    pub dy: Vec<f32>,
}

/// Lucas-Kanade registration against one reference.
pub struct Registrar {
    reference: Plane,
    gx: Plane,
    gy: Plane,
    grid: Grid,
    /// Half-width of the window round each point (blurred twice).
    window: usize,
    /// Windowed gradient products at each point.
    xx: Vec<f32>,
    xy: Vec<f32>,
    yy: Vec<f32>,
}

/// How far the air is expected to move a patch, in half-size pixels: what
/// the local solution is weighed against.
const EXPECTED_WARP: f32 = 0.5;
/// The band filter spreads each pixel's noise over about this many.
const NOISE_AREA: f32 = 12.0;

impl Registrar {
    pub fn new(reference: Plane, grid: Grid, window: usize) -> Self {
        let (gx, gy) = gradients(&reference);
        let product = |a: &Plane, b: &Plane| {
            let p = Plane {
                w: a.w,
                h: a.h,
                v: a.v.iter().zip(&b.v).map(|(a, b)| a * b).collect(),
            };
            grid.read(&blur(&p, window))
        };
        let (xx, xy, yy) = (product(&gx, &gx), product(&gx, &gy), product(&gy, &gy));
        Self {
            reference,
            gx,
            gy,
            grid,
            window,
            xx,
            xy,
            yy,
        }
    }

    /// How much there is to see round each point.
    pub fn texture(&self) -> Vec<f32> {
        self.xx.iter().zip(&self.yy).map(|(a, b)| a + b).collect()
    }

    /// The frame moved onto the reference by `field`, zero off its edge,
    /// with whether each pixel was on it.
    pub fn warped(&self, frame: &Plane, field: &Field) -> (Plane, Vec<bool>) {
        let mut out = Plane::new(frame.w, frame.h);
        let mut on = vec![false; out.v.len()];
        let (mut sx, mut sy) = (vec![0.0; frame.w], vec![0.0; frame.w]);
        for y in 0..frame.h {
            self.grid.row(&field.dx, 0.0, 1.0, y as f32, &mut sx);
            self.grid.row(&field.dy, 0.0, 1.0, y as f32, &mut sy);
            for x in 0..frame.w {
                if let Some(v) = frame.sample(
                    x as f32 + field.whole.0 + sx[x],
                    y as f32 + field.whole.1 + sy[x],
                ) {
                    out.v[y * frame.w + x] = v;
                    on[y * frame.w + x] = true;
                }
            }
        }
        (out, on)
    }

    pub fn still(&self, whole: (f32, f32)) -> Field {
        Field {
            whole,
            dx: vec![0.0; self.grid.len()],
            dy: vec![0.0; self.grid.len()],
        }
    }

    /// Refines a whole-frame shift to a small part of a pixel. Also the
    /// correlation with the reference it ends at (1: the same picture).
    pub fn whole(&self, frame: &Plane, start: (f32, f32)) -> ((f32, f32), f32) {
        let mut s = start;
        let mut agreement = 0.0;
        for _ in 0..6 {
            let (warped, on) = self.warped(frame, &self.still(s));
            let (mut rf, mut rr, mut ff) = (0.0f64, 0.0f64, 0.0f64);
            for ((&r, &f), &on) in self.reference.v.iter().zip(&warped.v).zip(&on) {
                if on {
                    rf += f64::from(r * f);
                    rr += f64::from(r * r);
                    ff += f64::from(f * f);
                }
            }
            if rr <= 0.0 || ff <= 0.0 {
                return (start, 0.0);
            }
            agreement = (rf / (rr * ff).sqrt()) as f32;
            let gain = (rf / rr) as f32;
            if gain <= 0.0 {
                return (start, agreement);
            }
            let (mut a, mut b, mut c, mut p, mut q) = (0.0f64, 0.0f64, 0.0f64, 0.0f64, 0.0f64);
            for (i, &on) in on.iter().enumerate() {
                if on {
                    let (gx, gy) = (self.gx.v[i] * gain, self.gy.v[i] * gain);
                    let e = self.reference.v[i] * gain - warped.v[i];
                    a += f64::from(gx * gx);
                    b += f64::from(gx * gy);
                    c += f64::from(gy * gy);
                    p += f64::from(gx * e);
                    q += f64::from(gy * e);
                }
            }
            let det = a * c - b * b;
            if det <= 1e-6 * (a + c) * (a + c) {
                break;
            }
            let step = (
                ((c * p - b * q) / det).clamp(-2.0, 2.0) as f32,
                ((a * q - b * p) / det).clamp(-2.0, 2.0) as f32,
            );
            s = (s.0 + step.0, s.1 + step.1);
            if step.0.hypot(step.1) < 0.005 {
                break;
            }
        }
        (s, agreement)
    }

    /// The shift left at each grid point once the whole frame is moved.
    /// Each is the most likely one given the picture's noise and how far air
    /// moves things, so a point with nothing to go by stays near zero.
    pub fn local(&self, frame: &Plane, whole: (f32, f32)) -> Field {
        let mut field = self.still(whole);
        for _ in 0..4 {
            let (warped, on) = self.warped(frame, &field);
            let (mut rf, mut rr) = (0.0f64, 0.0f64);
            for ((&r, &f), &on) in self.reference.v.iter().zip(&warped.v).zip(&on) {
                if on {
                    rf += f64::from(r * f);
                    rr += f64::from(r * r);
                }
            }
            let gain = if rr > 0.0 { (rf / rr) as f32 } else { 0.0 };
            if gain <= 0.0 {
                return self.still(whole);
            }
            let (mut ex, mut ey, mut ee) = (
                Plane::new(frame.w, frame.h),
                Plane::new(frame.w, frame.h),
                Plane::new(frame.w, frame.h),
            );
            for (i, &on) in on.iter().enumerate() {
                if on {
                    let e = self.reference.v[i] - warped.v[i] / gain;
                    ex.v[i] = self.gx.v[i] * e;
                    ey.v[i] = self.gy.v[i] * e;
                    ee.v[i] = e * e;
                }
            }
            let read = |p: &Plane| self.grid.read(&blur(p, self.window));
            let (px, py, noise) = (read(&ex), read(&ey), read(&ee));
            // The window's area, as many independent looks at the noise.
            let area = (2 * self.window + 1).pow(2) as f32 * 2.0;
            for k in 0..self.grid.len() {
                let hold = noise[k] * NOISE_AREA / area / (EXPECTED_WARP * EXPECTED_WARP) + 1e-9;
                let (a, b, c) = (self.xx[k] + hold, self.xy[k], self.yy[k] + hold);
                let (p, q) = (px[k] - hold * field.dx[k], py[k] - hold * field.dy[k]);
                let det = a * c - b * b;
                if det > 0.0 {
                    let limit = 4.0 * EXPECTED_WARP;
                    field.dx[k] = (field.dx[k] + (c * p - b * q) / det).clamp(-limit, limit);
                    field.dy[k] = (field.dy[k] + (a * q - b * p) / det).clamp(-limit, limit);
                }
            }
        }
        field
    }

    pub fn grid(&self) -> &Grid {
        &self.grid
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scene(x: f32, y: f32) -> f32 {
        // Uneven bumps, so no shift but the true one fits.
        (0..40)
            .map(|i| {
                let (cx, cy) = ((i * 37 % 190) as f32 + 5.0, (i * 53 % 150) as f32 + 5.0);
                let s = 2.5 + (i % 4) as f32;
                (1.0 + (i % 3) as f32)
                    * (-((x - cx).powi(2) + (y - cy).powi(2)) / (2.0 * s * s)).exp()
            })
            .sum::<f32>()
            * 20.0
    }

    #[test]
    fn finds_a_whole_shift() {
        let a = Plane::from_fn(200, 160, |x, y| scene(x as f32, y as f32));
        let b = Plane::from_fn(200, 160, |x, y| scene(x as f32 - 7.3, y as f32 + 4.6));
        let coarse = Correlator::new(&a).shift(&b);
        assert!((coarse.0 - 7.3).abs() < 1.5 && (coarse.1 + 4.6).abs() < 1.5);
        let reg = Registrar::new(a, Grid::over(200, 160, 16), 8);
        let (s, agreement) = reg.whole(&b, coarse);
        assert!((s.0 - 7.3).abs() < 0.03, "{s:?}");
        assert!((s.1 + 4.6).abs() < 0.03, "{s:?}");
        assert!(agreement > 0.99);
    }

    #[test]
    fn finds_local_shifts_and_leaves_blank_places_alone() {
        let warp = |x: f32| 0.6 * (x / 40.0).sin();
        // Nothing to see in the right-hand quarter.
        let seen = |x: f32, v: f32| if x < 150.0 { v } else { 0.0 };
        let a = Plane::from_fn(200, 160, |x, y| seen(x as f32, scene(x as f32, y as f32)));
        let b = Plane::from_fn(200, 160, |x, y| {
            let x = x as f32;
            seen(x, scene(x - warp(x), y as f32))
        });
        let reg = Registrar::new(a, Grid::over(200, 160, 16), 8);
        let f = reg.local(&b, (0.0, 0.0));
        let g = reg.grid();
        for j in 2..g.ny - 3 {
            for i in 2..8 {
                let k = j * g.nx + i;
                let want = warp((i * 16) as f32);
                assert!((f.dx[k] - want).abs() < 0.25, "{i},{j}: {} {want}", f.dx[k]);
                assert!(f.dy[k].abs() < 0.2);
            }
            assert!(f.dx[j * g.nx + 12].abs() < 0.05);
        }
    }
}
