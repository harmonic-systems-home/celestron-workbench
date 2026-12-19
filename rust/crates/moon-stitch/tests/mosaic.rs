//! Cuts a made-up Moon into tiles the way a capture does (aimed a little
//! wrong, turned, distorted, of uneven brightness) and joins them again.

use cwb_moon_stack::plane::{Plane, blur};
use cwb_moon_stitch::{
    blend::{Canvas, blend},
    place::{full_moon, place},
    session::{Captured, Point},
    tile::Tile,
};

const R: f32 = 520.0;
const SIDE: usize = 1144;
const W: usize = 600;
const H: usize = 450;

struct Rng(u64);
impl Rng {
    fn unit(&mut self) -> f32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 40) as f32 / (1u64 << 24) as f32
    }
    fn within(&mut self, r: f32) -> f64 {
        f64::from(r * (2.0 * self.unit() - 1.0))
    }
}

/// A cratered disc in the middle, lit from one side.
fn moon() -> Plane {
    let mut p = Plane::from_fn(SIDE, SIDE, |x, y| {
        let (x, y) = (x as f32 - 571.5, y as f32 - 571.5);
        if x.hypot(y) > R {
            0.0
        } else {
            16000.0 + 12.0 * x
        }
    });
    let mut rng = Rng(5);
    for _ in 0..2600 {
        let (cx, cy) = (rng.unit() * SIDE as f32, rng.unit() * SIDE as f32);
        let (r, a) = (2.5 + 7.0 * rng.unit(), 7000.0 * (rng.unit() - 0.5));
        let reach = (3.0 * r) as isize;
        for y in -reach..=reach {
            for x in -reach..=reach {
                let (px, py) = (cx as isize + x, cy as isize + y);
                if px < 0 || py < 0 || px >= SIDE as isize || py >= SIDE as isize {
                    continue;
                }
                let v = &mut p.v[py as usize * SIDE + px as usize];
                let d2 = (x * x + y * y) as f32 / (r * r);
                if *v > 0.0 {
                    *v = (*v + a * (1.0 - d2) * (-d2).exp()).max(1500.0);
                }
            }
        }
    }
    blur(&p, 1)
}

fn capture(moon: &Plane) -> (Vec<Tile>, Vec<Captured>) {
    let mut rng = Rng(11);
    let mut tiles = Vec::new();
    let mut log = Vec::new();
    for row in 0..4 {
        for column in 0..3 {
            let id = tiles.len() as u32;
            let planned = Point {
                x: f64::from(column - 1) * 360.0,
                y: f64::from(row) * 270.0 - 405.0,
            };
            let (x, y) = (planned.x + rng.within(20.0), planned.y + rng.within(20.0));
            let turn = f64::from(id) * 0.0008 - 0.0044;
            let gain = 1.0 + rng.within(0.06) as f32;
            let (a, b) = (rng.within(3.0), rng.within(3.0));
            let (s, c) = turn.sin_cos();
            let mut rgb = Vec::with_capacity(W * H * 3);
            for v in 0..H {
                for u in 0..W {
                    let (p, q) = (u as f64 - 299.5, v as f64 - 224.5);
                    let mx = x + c * p - s * q + 0.8 * (q / 70.0 + a).sin();
                    let my = y + s * p + c * q + 0.8 * (p / 70.0 + b).sin();
                    let m = moon
                        .sample((mx + 571.5) as f32, (my + 571.5) as f32)
                        .unwrap_or(0.0);
                    let m = m * gain + 60.0 * (rng.unit() - 0.5) + 200.0;
                    rgb.extend([0.6 * m, m, 0.4 * m].map(|v| v as u16));
                }
            }
            tiles.push(Tile::whole(W, H, rgb));
            log.push(Captured {
                id,
                file: String::new(),
                start: String::new(),
                logged: Point {
                    x: x + rng.within(25.0),
                    y: y + rng.within(25.0),
                },
                planned,
            });
        }
    }
    (tiles, log)
}

/// Rms difference from the truth over the disc, of the Moon's brightness,
/// where every pixel of it must be covered. The log sets the whole's place
/// only roughly, so the best whole shift and turn are allowed.
fn error(c: &Canvas, moon: &Plane) -> f32 {
    let green = Plane::from_fn(c.w, c.h, |x, y| f32::from(c.rgba[(y * c.w + x) * 4 + 1]));
    let score = |p: [f32; 3], step: usize| -> f32 {
        let (mut e, mut n, mut sum) = (0.0f64, 0.0f64, (0.0f64, 0.0f64));
        let (s, k) = p[2].sin_cos();
        for y in (0..SIDE).step_by(step) {
            for x in (0..SIDE).step_by(step) {
                let (u, v) = (x as f32 - 571.5, y as f32 - 571.5);
                if u.hypot(v) < R - 12.0 {
                    let (a, b) = (k * u - s * v + p[0], s * u + k * v + p[1]);
                    let t = f64::from(moon.at(x, y));
                    let g = green
                        .sample(a + (c.w - 1) as f32 / 2.0, b + (c.h - 1) as f32 / 2.0)
                        .unwrap_or(0.0);
                    let g = f64::from(g) - 200.0;
                    e += (g - t).powi(2);
                    sum = (sum.0 + g, sum.1 + t);
                    n += 1.0;
                }
            }
        }
        let bias = (sum.0 - sum.1) / n;
        ((e / n - bias * bias).max(0.0).sqrt() / (sum.1 / n)) as f32
    };
    let mut best = [0.0f32; 3];
    // Down from a coarse grid: shifts to 24 px, then finer with the turn.
    for dy in -12..=12 {
        for dx in -12..=12 {
            let p = [2.0 * dx as f32, 2.0 * dy as f32, 0.0];
            if score(p, 12) < score(best, 12) {
                best = p;
            }
        }
    }
    for size in [1.0f32, 0.5, 0.25, 0.1] {
        for _ in 0..8 {
            for (k, unit) in [(0, size), (1, size), (2, size / 500.0)] {
                for d in [-unit, unit] {
                    let mut p = best;
                    p[k] += d;
                    if score(p, 6) < score(best, 6) {
                        best = p;
                    }
                }
            }
        }
    }
    score(best, 3)
}

#[test]
fn a_cut_up_moon_goes_back_together() {
    let moon = moon();
    let (tiles, log) = capture(&moon);
    let top = full_moon(&tiles.iter().map(|t| t.grey(4)).collect::<Vec<_>>());
    let join = |warp: bool| {
        let placed = place(&tiles, &log, warp);
        let used: Vec<_> = tiles
            .iter()
            .zip(&placed.poses)
            .zip(&placed.gains)
            .map(|((t, p), g)| (t, p, *g))
            .collect();
        (blend(&used, SIDE, top), placed)
    };
    let (whole, placed) = join(true);
    assert!(placed.unmatched.iter().all(|u| !u));
    // Every side-by-side pair: 8 across, 9 down.
    assert!(placed.pairs_agree >= 17);
    assert!(placed.control_points > 200);
    let mid = cwb_moon_stitch::solve::median;
    println!(
        "apart {:.2} px, at the seams {:.2}",
        mid(&placed.rigid_off),
        mid(&placed.seam_off)
    );
    assert!(mid(&placed.seam_off) < 0.6 * mid(&placed.rigid_off));
    let (off, rigid) = (error(&whole, &moon), error(&join(false).0, &moon));
    println!("error {off:.4}, rigid tiles {rigid:.4}");
    assert!(off < 0.01, "{off}");
    assert!(off < rigid);
    // No holes in the disc.
    let (mx, my) = (whole.w as f32 / 2.0, whole.h as f32 / 2.0);
    for y in 0..whole.h {
        for x in 0..whole.w {
            if (x as f32 - mx).hypot(y as f32 - my) < R - 30.0 {
                assert!(whole.rgba[(y * whole.w + x) * 4 + 3] > 0, "hole at {x},{y}");
            }
        }
    }
}
