//! Smoothing, with edges mirrored.

use cwb_moon_stack::plane::Plane;
use rayon::prelude::*;

pub fn transposed(p: &Plane) -> Plane {
    let mut out = Plane::new(p.h, p.w);
    out.v.par_chunks_mut(p.h).enumerate().for_each(|(x, row)| {
        for (y, v) in row.iter_mut().enumerate() {
            *v = p.v[y * p.w + x];
        }
    });
    out
}

/// Index `i` of a line of `n`, reflected at its ends (edge samples twice).
fn mirror(i: isize, n: usize) -> usize {
    let n = n as isize;
    let i = i.rem_euclid(2 * n);
    (if i < n { i } else { 2 * n - 1 - i }) as usize
}

fn rows(p: &Plane, r: usize, f: impl Fn(&[f32], &mut [f32]) + Sync) -> Plane {
    let mut out = Plane::new(p.w, p.h);
    out.v
        .par_chunks_mut(p.w)
        .zip(p.v.par_chunks(p.w))
        .for_each_init(
            || vec![0.0f32; p.w + 2 * r],
            |line, (out, row)| {
                for (k, v) in line.iter_mut().enumerate() {
                    *v = row[mirror(k as isize - r as isize, row.len())];
                }
                f(line, out);
            },
        );
    out
}

fn both(p: &Plane, r: usize, f: impl Fn(&[f32], &mut [f32]) + Sync) -> Plane {
    let across = rows(p, r, &f);
    transposed(&rows(&transposed(&across), r, &f))
}

pub fn gaussian(p: &Plane, sigma: f32) -> Plane {
    let r = (4.0 * sigma + 0.5) as usize;
    let mut k: Vec<f32> = (0..=2 * r)
        .map(|i| (-0.5 * ((i as f32 - r as f32) / sigma).powi(2)).exp())
        .collect();
    let sum: f32 = k.iter().sum();
    k.iter_mut().for_each(|v| *v /= sum);
    both(p, r, |line, out| {
        for (o, w) in out.iter_mut().zip(line.windows(2 * r + 1)) {
            *o = w.iter().zip(&k).map(|(a, b)| a * b).sum();
        }
    })
}

/// The mean over a (2r+1)-square.
pub fn mean(p: &Plane, r: usize) -> Plane {
    let n = (2 * r + 1) as f64;
    both(p, r, |line, out| {
        let mut sum: f64 = line[..2 * r].iter().map(|&v| f64::from(v)).sum();
        for (i, o) in out.iter_mut().enumerate() {
            sum += f64::from(line[i + 2 * r]);
            *o = (sum / n) as f32;
            sum -= f64::from(line[i]);
        }
    })
}

/// A mask worn away by `n` pixels, counted along rows and columns; off the
/// picture counts as outside it when `open`.
pub fn eroded(m: &[bool], w: usize, n: usize, open: bool) -> Vec<bool> {
    let h = m.len() / w;
    let mut a = m.to_vec();
    for _ in 0..n {
        a = (0..a.len())
            .map(|i| {
                let (x, y) = (i % w, i / w);
                a[i] && (if x > 0 { a[i - 1] } else { !open })
                    && (if x + 1 < w { a[i + 1] } else { !open })
                    && (if y > 0 { a[i - w] } else { !open })
                    && (if y + 1 < h { a[i + w] } else { !open })
            })
            .collect();
    }
    a
}

pub fn grown(m: &[bool], w: usize, n: usize) -> Vec<bool> {
    let not: Vec<bool> = m.iter().map(|v| !v).collect();
    eroded(&not, w, n, false).into_iter().map(|v| !v).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn smoothing_keeps_flat_and_spreads_a_point() {
        let flat = Plane::from_fn(30, 20, |_, _| 7.0);
        for p in [gaussian(&flat, 1.5), mean(&flat, 10)] {
            assert!(p.v.iter().all(|v| (v - 7.0).abs() < 1e-4));
        }
        let dot = Plane::from_fn(41, 41, |x, y| f32::from(x == 20 && y == 20));
        assert!((mean(&dot, 2).at(22, 18) - 0.04).abs() < 1e-6);
        assert!(mean(&dot, 2).at(23, 20).abs() < 1e-6);
        let g = gaussian(&dot, 1.5);
        assert!((g.at(20, 20) - 0.0707).abs() < 1e-3);
        assert!((g.at(22, 20) - g.at(20, 18)).abs() < 1e-7);
    }

    #[test]
    fn masks_wear_and_grow() {
        let m: Vec<bool> = (0..49)
            .map(|i| (1..6).contains(&(i % 7)) && (7..42).contains(&i))
            .collect();
        let count = |m: &[bool]| m.iter().filter(|v| **v).count();
        assert_eq!(count(&m), 25);
        assert_eq!(count(&eroded(&m, 7, 1, true)), 9);
        assert_eq!(count(&grown(&eroded(&m, 7, 1, true), 7, 1)), 21);
    }
}
