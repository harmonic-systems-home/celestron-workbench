//! The stack itself.

use crate::align::{Correlator, Field, Grid, Registrar};
use crate::detail::{Detail, compare};
use crate::plane::{Plane, band, blur, colours, gradients, half_size};
use crate::ser::Ser;
use rayon::prelude::*;

#[derive(Clone, Copy, Debug)]
pub struct Options {
    /// The share of the frames averaged at each place, sharpest first.
    pub share: f32,
    /// Follow the air's local distortion, not just the whole frame's motion.
    pub local_shifts: bool,
    /// Choose the sharpest frames place by place, not once for the frame.
    pub local_choice: bool,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            share: 0.25,
            local_shifts: true,
            local_choice: true,
        }
    }
}

pub struct Stacked {
    pub width: usize,
    pub height: usize,
    pub channels: usize,
    /// Interleaved, 65535 the sensor's full scale.
    pub pixels: Vec<u16>,
    /// Frames averaged at each place.
    pub used: usize,
    /// Frames that didn't match the rest.
    pub rejected: usize,
    /// Whether there was enough Moon to align on.
    pub aligned: bool,
    /// Typical local shift (rms, full-size pixels) where there is texture.
    pub warp_rms: f32,
    /// How well two halves of the frames agree, by size of detail.
    pub detail: Detail,
}

/// Grid spacing and window, in half-size pixels.
const STEP: usize = 16;
const WINDOW: usize = 12;
/// The fewest frames worth averaging.
const FEWEST: usize = 5;
/// Moon enough to align on: this share of the frame above this brightness.
const LIT_SHARE: f32 = 0.02;
const LIT_LEVEL: f32 = 0.06;

/// Work is split into this many fixed parts, so the sums (and the picture)
/// are the same whatever the machine.
const PARTS: usize = 16;

pub fn stack(ser: &Ser, opt: Options) -> Stacked {
    let all: Vec<usize> = (0..ser.count).collect();
    let keep = ((opt.share * ser.count as f32).round() as usize)
        .max(FEWEST)
        .min(ser.count);
    let small = |i: usize| half_size(&ser.frame(i), ser.width, ser.height);

    let middle = small(ser.count / 2);
    let quiet = blur(&middle, 1);
    let lit = quiet
        .v
        .iter()
        .filter(|&&v| v > LIT_LEVEL * ser.full_scale)
        .count();
    let (w, h) = (middle.w, middle.h);
    let grid = Grid::over(w, h, STEP);
    if (lit as f32) < LIT_SHARE * (w * h) as f32 {
        // Almost all sky: nothing to align on, so a plain mean.
        let still = Field {
            whole: (0.0, 0.0),
            dx: vec![0.0; grid.len()],
            dy: vec![0.0; grid.len()],
        };
        let each: Vec<Placed> = all
            .iter()
            .map(|&frame| Placed {
                frame,
                field: still.clone(),
                weight: vec![1.0; grid.len()],
                gain: 1.0,
            })
            .collect();
        return average(ser, &grid, &each, ser.count, 0, false, 0.0);
    }

    let bands: Vec<Plane> = all.par_iter().map(|&i| band(&small(i))).collect();
    let sharp: Vec<f32> = bands.par_iter().map(|b| mean(&energy(b).v)).collect();
    let best = ranked(&sharp);

    // Everything against the sharpest frame, then against the sharpest
    // frames' mean, centred on where the Moon was for most of the video.
    let first = &bands[best[0]];
    let correlator = Correlator::new(first);
    let reg = Registrar::new(first.clone(), grid.clone(), WINDOW);
    let rough: Vec<((f32, f32), f32)> = bands
        .par_iter()
        .map(|b| reg.whole(b, correlator.shift(b)))
        .collect();
    let typical = median(rough.iter().map(|r| r.1).collect());
    let good: Vec<usize> = best
        .iter()
        .copied()
        .filter(|&i| rough[i].1 > 0.5 * typical)
        .collect();
    let origin = (
        median(good.iter().map(|&i| rough[i].0.0).collect()),
        median(good.iter().map(|&i| rough[i].0.1).collect()),
    );
    let starts: Vec<(f32, f32)> = rough
        .iter()
        .map(|r| (r.0.0 - origin.0, r.0.1 - origin.1))
        .collect();
    let sharpest = &good[..keep.min(good.len())];
    let fields: Vec<(usize, Field)> = sharpest
        .iter()
        .map(|&i| (i, reg.still(starts[i])))
        .collect();
    let mut reg = Registrar::new(mean_of(&reg, &bands, &fields), grid.clone(), WINDOW);

    // Twice: the second reference is the sharper for the first's shifts.
    let mut placed: Vec<(usize, Field)> = Vec::new();
    for pass in 0..2 {
        placed = good
            .par_iter()
            .map(|&i| {
                let (whole, _) = reg.whole(&bands[i], starts[i]);
                let field = if opt.local_shifts {
                    reg.local(&bands[i], whole)
                } else {
                    reg.still(whole)
                };
                (i, field)
            })
            .collect();
        if pass == 0 && opt.local_shifts {
            let next = mean_of(&reg, &bands, &placed[..sharpest.len()]);
            reg = Registrar::new(next, grid.clone(), WINDOW);
        } else {
            break;
        }
    }

    // How sharp each frame is round each point, once in place.
    let scores: Vec<Vec<f32>> = placed
        .par_iter()
        .map(|(i, field)| {
            let (warped, _) = reg.warped(&bands[*i], field);
            grid.read(&blur(&energy(&warped), WINDOW))
        })
        .collect();
    let keep = keep.min(placed.len());
    let mut weights = vec![vec![0.0f32; grid.len()]; placed.len()];
    let texture = reg.texture();
    let enough = 0.02 * percentile(texture.clone(), 0.95);
    for (k, &seen) in texture.iter().enumerate() {
        // `placed` is sharpest frame first, so without a choice of its own a
        // point takes the first ones.
        let order = if opt.local_choice && seen > enough {
            ranked(&scores.iter().map(|s| s[k]).collect::<Vec<_>>())
        } else {
            (0..placed.len()).collect()
        };
        for &n in &order[..keep] {
            weights[n][k] = 1.0;
        }
    }

    let (mut sum, mut n) = (0.0f64, 0usize);
    for (_, f) in &placed {
        for (k, &seen) in texture.iter().enumerate() {
            if seen > enough {
                sum += f64::from(f.dx[k].powi(2) + f.dy[k].powi(2));
                n += 1;
            }
        }
    }
    let warp_rms = 2.0 * (sum / n.max(1) as f64).sqrt() as f32;

    // Thin cloud or a brightening sky shouldn't show as patches where the
    // choice of frames changes: bring all to the typical brightness.
    let levels: Vec<f32> = placed
        .par_iter()
        .map(|(i, f)| {
            let (p, on) = reg.warped(&small(*i), &reg.still(f.whole));
            let (mut s, mut n) = (0.0f64, 0usize);
            for (v, on) in p.v.iter().zip(&on) {
                if *on {
                    s += f64::from(*v);
                    n += 1;
                }
            }
            (s / n.max(1) as f64) as f32
        })
        .collect();
    let level = median(levels.clone());
    let rejected = ser.count - placed.len();
    let each: Vec<Placed> = placed
        .into_iter()
        .zip(weights)
        .zip(&levels)
        .map(|(((frame, field), weight), &l)| Placed {
            frame,
            field,
            weight,
            gain: if l > 0.0 {
                (level / l).clamp(0.5, 2.0)
            } else {
                1.0
            },
        })
        .filter(|p| p.weight.iter().any(|&w| w > 0.0))
        .collect();
    average(ser, &grid, &each, keep, rejected, true, warp_rms)
}

struct Placed {
    frame: usize,
    field: Field,
    weight: Vec<f32>,
    gain: f32,
}

fn average(
    ser: &Ser,
    grid: &Grid,
    each: &[Placed],
    used: usize,
    rejected: usize,
    aligned: bool,
    warp_rms: f32,
) -> Stacked {
    let (w, h) = (ser.width, ser.height);
    let channels = if ser.pattern == crate::ser::Pattern::Mono {
        1
    } else {
        3
    };
    // Per pixel: the colours' sums, then the weight's.
    let cell = channels + 1;
    // Frames dealt out in turn, so even and odd parts are two halves alike.
    let sums: Vec<Vec<f32>> = (0..PARTS)
        .into_par_iter()
        .map(|k| {
            let mut acc = vec![0.0f32; w * h * cell];
            for p in each.iter().skip(k).step_by(PARTS) {
                add(&mut acc, ser, grid, p, channels);
            }
            acc
        })
        .collect();
    let add_up = |total: &mut [f32], s: &[f32]| {
        total
            .par_chunks_mut(w * cell)
            .zip(s.par_chunks(w * cell))
            .for_each(|(t, s)| t.iter_mut().zip(s).for_each(|(t, s)| *t += s));
    };
    let mut halves = [vec![0.0f32; w * h * cell], vec![0.0f32; w * h * cell]];
    for (k, s) in sums.iter().enumerate() {
        add_up(&mut halves[k % 2], s);
    }
    drop(sums);
    // Green where there are colours: the sensor sees it best.
    let green = channels / 2;
    let [a, b] = halves.each_ref().map(|s| Plane {
        w,
        h,
        v: s.par_chunks(cell)
            .map(|t| t[green] / t[channels].max(1e-9))
            .collect(),
    });
    let detail = if aligned {
        compare(&a, &b)
    } else {
        Detail::default()
    };
    let [mut total, other] = halves;
    add_up(&mut total, &other);
    let scale = 65535.0 / ser.full_scale;
    let mut pixels = vec![0u16; w * h * channels];
    pixels
        .par_chunks_mut(channels)
        .zip(total.par_chunks(cell))
        .for_each(|(out, t)| {
            let n = t[channels];
            if n > 0.0 {
                for (o, s) in out.iter_mut().zip(t) {
                    *o = (s / n * scale).round().clamp(0.0, 65535.0) as u16;
                }
            }
        });
    Stacked {
        width: w,
        height: h,
        channels,
        pixels,
        used,
        rejected,
        aligned,
        warp_rms,
        detail,
    }
}

/// Off the frame's edge its nearest pixel stands in, at this weight: it
/// counts only where no frame reached.
const OFF_EDGE: f32 = 1e-4;

fn add(acc: &mut [f32], ser: &Ser, grid: &Grid, p: &Placed, channels: usize) {
    let (w, h) = (ser.width, ser.height);
    let (px, _) = colours(&ser.frame(p.frame), w, h, ser.pattern);
    let cell = channels + 1;
    let (mut sx, mut sy, mut weight) = (vec![0.0; w], vec![0.0; w], vec![0.0; w]);
    for y in 0..h {
        // Pixel x's centre is at (x - 0.5) / 2 in the half-size picture.
        let v = (y as f32 - 0.5) / 2.0;
        grid.row(&p.weight, -0.25, 0.5, v, &mut weight);
        if weight.iter().all(|&k| k <= 0.0) {
            continue;
        }
        grid.row(&p.field.dx, -0.25, 0.5, v, &mut sx);
        grid.row(&p.field.dy, -0.25, 0.5, v, &mut sy);
        let line = &mut acc[y * w * cell..(y + 1) * w * cell];
        for (x, out) in line.chunks_exact_mut(cell).enumerate() {
            let mut k = weight[x];
            if k <= 0.0 {
                continue;
            }
            let fx = x as f32 + 2.0 * (p.field.whole.0 + sx[x]);
            let fy = y as f32 + 2.0 * (p.field.whole.1 + sy[x]);
            let (cx, cy) = (fx.clamp(0.0, (w - 1) as f32), fy.clamp(0.0, (h - 1) as f32));
            if cx != fx || cy != fy {
                k *= OFF_EDGE;
            }
            let (x1, y1) = (cx as usize, cy as usize);
            let (kx, ky) = (cubic(cx - x1 as f32), cubic(cy - y1 as f32));
            for (c, o) in out[..channels].iter_mut().enumerate() {
                let mut s = 0.0;
                for (j, b) in ky.iter().enumerate() {
                    let row = (y1 + j).saturating_sub(1).min(h - 1) * w;
                    let mut r = 0.0;
                    if x1 >= 1 && x1 + 2 < w {
                        let i = (row + x1 - 1) * channels + c;
                        for (n, a) in kx.iter().enumerate() {
                            r += a * px[i + n * channels];
                        }
                    } else {
                        for (n, a) in kx.iter().enumerate() {
                            let col = (x1 + n).saturating_sub(1).min(w - 1);
                            r += a * px[(row + col) * channels + c];
                        }
                    }
                    s += b * r;
                }
                *o += s * k * p.gain;
            }
            out[channels] += k;
        }
    }
}

/// Catmull-Rom weights for the four samples round a point `t` past the second.
fn cubic(t: f32) -> [f32; 4] {
    let (t2, t3) = (t * t, t * t * t);
    [
        0.5 * (-t + 2.0 * t2 - t3),
        0.5 * (2.0 - 5.0 * t2 + 3.0 * t3),
        0.5 * (t + 4.0 * t2 - 3.0 * t3),
        0.5 * (t3 - t2),
    ]
}

fn mean_of(reg: &Registrar, bands: &[Plane], frames: &[(usize, Field)]) -> Plane {
    let (w, h) = (bands[0].w, bands[0].h);
    let part = frames.len().div_ceil(PARTS).max(1);
    let sums: Vec<(Plane, Vec<u16>)> = frames
        .par_chunks(part)
        .map(|c| {
            let (mut sum, mut n) = (Plane::new(w, h), vec![0u16; w * h]);
            for (i, field) in c {
                let (p, on) = reg.warped(&bands[*i], field);
                for (k, on) in on.iter().enumerate() {
                    if *on {
                        sum.v[k] += p.v[k];
                        n[k] += 1;
                    }
                }
            }
            (sum, n)
        })
        .collect();
    let mut out = Plane::new(w, h);
    let mut n = vec![0u32; w * h];
    for (s, m) in &sums {
        for k in 0..w * h {
            out.v[k] += s.v[k];
            n[k] += u32::from(m[k]);
        }
    }
    for (v, n) in out.v.iter_mut().zip(&n) {
        *v /= (*n).max(1) as f32;
    }
    out
}

/// Squared gradient: what blurring takes away first.
fn energy(p: &Plane) -> Plane {
    let (mut gx, gy) = gradients(p);
    for (a, b) in gx.v.iter_mut().zip(&gy.v) {
        *a = *a * *a + b * b;
    }
    gx
}

/// Indices, highest value first; equal ones in order.
fn ranked(v: &[f32]) -> Vec<usize> {
    let mut i: Vec<usize> = (0..v.len()).collect();
    i.sort_by(|&a, &b| v[b].total_cmp(&v[a]));
    i
}

fn mean(v: &[f32]) -> f32 {
    (v.iter().map(|&x| f64::from(x)).sum::<f64>() / v.len().max(1) as f64) as f32
}

fn median(v: Vec<f32>) -> f32 {
    percentile(v, 0.5)
}

fn percentile(mut v: Vec<f32>, p: f32) -> f32 {
    if v.is_empty() {
        return 0.0;
    }
    v.sort_by(f32::total_cmp);
    v[((v.len() - 1) as f32 * p).round() as usize]
}
