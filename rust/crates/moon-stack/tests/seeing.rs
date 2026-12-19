//! Stacks a made-up tile whose truth is known: a cratered disc seen through
//! moving, distorting, unevenly sharp air by a noisy colour camera.

use cwb_moon_stack::{Options, Ser, plane::Plane, plane::blur, ser::encode, stack};

const W: usize = 320;
const H: usize = 240;

/// A small fixed-seed generator: the test is the same every time.
struct Rng(u64);
impl Rng {
    fn unit(&mut self) -> f32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 40) as f32 / (1u64 << 24) as f32
    }
    fn normal(&mut self) -> f32 {
        (0..12).map(|_| self.unit()).sum::<f32>() - 6.0
    }
}

fn truth() -> Plane {
    let mut rng = Rng(7);
    let craters: Vec<(f32, f32, f32, f32)> = (0..260)
        .map(|_| {
            (
                rng.unit() * W as f32,
                rng.unit() * H as f32,
                2.0 + 5.0 * rng.unit(),
                60.0 * (rng.unit() - 0.5),
            )
        })
        .collect();
    let p = Plane::from_fn(W, H, |x, y| {
        let (x, y) = (x as f32, y as f32);
        // The limb crosses the right-hand side; sky beyond.
        let off = (x + 400.0).hypot(y - 120.0) - 670.0;
        if off > 0.0 {
            return 0.0;
        }
        let mut v = 110.0;
        for &(cx, cy, r, a) in &craters {
            let d2 = ((x - cx).powi(2) + (y - cy).powi(2)) / (r * r);
            if d2 < 9.0 {
                v += a * (1.0 - d2) * (-d2).exp();
            }
        }
        v
    });
    blur(&p, 1)
}

fn video(t: &Plane, frames: usize) -> Vec<u8> {
    let mut rng = Rng(99);
    let soft = [blur(t, 1), blur(t, 2), blur(t, 3)];
    let shots = (0..frames)
        .map(|n| {
            let (mx, my) = (4.0 * rng.normal() / 2.0, 4.0 * rng.normal() / 2.0);
            let (a, b) = (rng.unit() * 6.3, rng.unit() * 6.3);
            let pic = &soft[n % 3];
            let mut out = Vec::with_capacity(W * H);
            for y in 0..H {
                for x in 0..W {
                    let (fx, fy) = (x as f32, y as f32);
                    let sx = fx - mx - 1.2 * (fy / 23.0 + a).sin();
                    let sy = fy - my - 1.2 * (fx / 27.0 + b).sin();
                    let sx = sx.clamp(0.0, (W - 1) as f32);
                    let sy = sy.clamp(0.0, (H - 1) as f32);
                    let v = pic.sample(sx, sy).unwrap_or(0.0);
                    // Red, green and blue see it at different strengths.
                    let k = match (y % 2, x % 2) {
                        (0, 0) => 0.8,
                        (1, 1) => 0.6,
                        _ => 1.0,
                    };
                    let noisy = v * k + 4.0 * rng.normal() + 8.0;
                    out.push(noisy.round().clamp(0.0, 255.0) as u8);
                }
            }
            out
        })
        .collect::<Vec<_>>();
    encode(W, H, 8, &shots)
}

/// Rms difference from the truth in green's detail, after the best scale.
fn error(s: &cwb_moon_stack::Stacked, t: &Plane) -> f32 {
    let g = Plane::from_fn(W, H, |x, y| {
        f32::from(s.pixels[(y * W + x) * 3 + 1]) / 257.0
    });
    // The picture sits where the Moon mostly was, not at the truth's zero.
    let mut best = f32::MAX;
    for i in -12..=12 {
        for j in -12..=12 {
            let (dx, dy) = (i as f32 / 4.0, j as f32 / 4.0);
            let (mut e, mut n) = (0.0f64, 0);
            for y in (20..H - 20).step_by(3) {
                for x in (20..W - 20).step_by(3) {
                    let v = g.sample(x as f32 + dx, y as f32 + dy).unwrap_or(0.0) - 8.0;
                    e += f64::from((v - t.at(x, y)).powi(2));
                    n += 1;
                }
            }
            best = best.min((e / f64::from(n)).sqrt() as f32);
        }
    }
    best
}

#[test]
fn following_the_air_place_by_place_beats_whole_frames() {
    let t = truth();
    let ser = Ser::parse(video(&t, 60)).unwrap();
    let run = |local: bool, share: f32| {
        stack(
            &ser,
            Options {
                share,
                local_shifts: local,
                local_choice: local,
            },
        )
    };
    let full = run(true, 0.3);
    assert!(full.aligned);
    assert_eq!((full.used, full.rejected, full.channels), (18, 0, 3));
    let (local, whole) = (error(&full, &t), error(&run(false, 0.3), &t));
    println!(
        "local {local:.2}, whole {whole:.2}, warp {:.2}",
        full.warp_rms
    );
    assert!(local < 0.92 * whole, "local {local}, whole {whole}");
    assert!(local < 3.0, "{local}");
    // Colours keep their strengths, and nothing is left unfilled.
    let mean = |c: usize| {
        let i = (120 * W + 100) * 3;
        (0..40)
            .map(|n| f32::from(full.pixels[i + n * 3 + c]))
            .sum::<f32>()
            / 40.0
            / 257.0
            - 8.0
    };
    assert!((mean(0) / mean(1) - 0.8).abs() < 0.04);
    assert!((mean(2) / mean(1) - 0.6).abs() < 0.04);
    assert!(full.pixels.iter().all(|&v| v > 0));
    // The same picture every time.
    assert!(run(true, 0.3).pixels == full.pixels);
}

#[test]
fn a_tile_of_sky_is_averaged_as_it_is() {
    let sky = vec![vec![5u8; W * H]; 6];
    let s = stack(
        &Ser::parse(encode(W, H, 8, &sky)).unwrap(),
        Options::default(),
    );
    assert!(!s.aligned);
    assert!(s.pixels.iter().all(|&v| v == 5 * 257));
}
