//! Every tile's place, from how the tiles match each other.

use crate::matching::{Link, Pair, Views, link, patches};
use crate::session::Captured;
use crate::solve::{Normal, median};
use crate::tile::{Tile, percentile};
use cwb_moon_stack::plane::Plane;
use rayon::prelude::*;

type Place = (f64, f64);

/// Where a tile lies: its centre from the Moon's (pixels), its turn
/// (radians), and a smooth small shift over it.
#[derive(Clone, Debug)]
pub struct Pose {
    pub x: f64,
    pub y: f64,
    pub turn: f64,
    pub warp: Warp,
}

impl Pose {
    pub fn at(x: f64, y: f64) -> Self {
        Self {
            x,
            y,
            turn: 0.0,
            warp: Warp::default(),
        }
    }

    /// Where the tile's point p goes, without its warp.
    pub fn rigid(&self, p: (f64, f64)) -> (f64, f64) {
        let (s, c) = self.turn.sin_cos();
        (self.x + c * p.0 - s * p.1, self.y + s * p.0 + c * p.1)
    }

    pub fn place(&self, p: (f64, f64)) -> (f64, f64) {
        let (x, y) = self.rigid(p);
        let d = self.warp.at(p);
        (x + d.0, y + d.1)
    }

    /// The tile's point that goes to (x, y). The warp is small and smooth,
    /// so one correction is enough.
    pub fn find(&self, x: f64, y: f64) -> (f64, f64) {
        let (s, c) = self.turn.sin_cos();
        let back = |x: f64, y: f64| {
            let (u, v) = (x - self.x, y - self.y);
            (c * u + s * v, -s * u + c * v)
        };
        let d = self.warp.at(back(x, y));
        back(x - d.0, y - d.1)
    }
}

/// Shifts on a grid over a tile; none when empty.
#[derive(Clone, Debug, Default)]
pub struct Warp {
    nx: usize,
    ny: usize,
    left: f64,
    top: f64,
    v: Vec<(f64, f64)>,
}

const WARP_STEP: f64 = 32.0;
/// How far a patch's shift reaches, and how many patches' worth of "no
/// shift" it is weighed against.
const WARP_SPREAD: f64 = 60.0;
const WARP_HOLD: f64 = 1.0;

impl Warp {
    /// Smooths the shifts `(place, shift, weight)` over a tile.
    fn from(t: &Tile, marks: &[(Place, Place, f64)]) -> Self {
        if marks.is_empty() {
            return Self::default();
        }
        let nx = (t.w as f64 / WARP_STEP).ceil() as usize + 1;
        let ny = (t.h as f64 / WARP_STEP).ceil() as usize + 1;
        let v = (0..nx * ny)
            .into_par_iter()
            .map(|k| {
                let x = t.left + (k % nx) as f64 * WARP_STEP;
                let y = t.top + (k / nx) as f64 * WARP_STEP;
                let (mut sx, mut sy, mut n) = (0.0, 0.0, WARP_HOLD);
                for &(p, d, w) in marks {
                    let r2 = (p.0 - x).powi(2) + (p.1 - y).powi(2);
                    if r2 < (4.0 * WARP_SPREAD).powi(2) {
                        let w = w * (-r2 / (2.0 * WARP_SPREAD * WARP_SPREAD)).exp();
                        sx += w * d.0;
                        sy += w * d.1;
                        n += w;
                    }
                }
                (sx / n, sy / n)
            })
            .collect();
        Self {
            nx,
            ny,
            left: t.left,
            top: t.top,
            v,
        }
    }

    fn at(&self, p: (f64, f64)) -> (f64, f64) {
        if self.v.is_empty() {
            return (0.0, 0.0);
        }
        let gx = ((p.0 - self.left) / WARP_STEP).clamp(0.0, (self.nx - 1) as f64);
        let gy = ((p.1 - self.top) / WARP_STEP).clamp(0.0, (self.ny - 1) as f64);
        let (i, j) = (
            (gx as usize).min(self.nx - 2),
            (gy as usize).min(self.ny - 2),
        );
        let (fx, fy) = (gx - i as f64, gy - j as f64);
        let k = j * self.nx + i;
        let mix = |f: fn(&(f64, f64)) -> f64| {
            (f(&self.v[k]) * (1.0 - fx) + f(&self.v[k + 1]) * fx) * (1.0 - fy)
                + (f(&self.v[k + self.nx]) * (1.0 - fx) + f(&self.v[k + self.nx + 1]) * fx) * fy
        };
        (mix(|v| v.0), mix(|v| v.1))
    }

    fn add(&mut self, other: &Warp) {
        if self.v.is_empty() {
            *self = other.clone();
        } else if !other.v.is_empty() {
            for (a, b) in self.v.iter_mut().zip(&other.v) {
                *a = (a.0 + b.0, a.1 + b.1);
            }
        }
    }
}

pub struct Placed {
    pub poses: Vec<Pose>,
    pub gains: Vec<f32>,
    /// Tiles of sky alone, and others nothing matched (by index).
    pub sky: Vec<bool>,
    pub unmatched: Vec<bool>,
    /// Matched to each other but to none of the largest group: placed as a
    /// group by the log, so off by as much as the log is (2026-12-22).
    pub apart: Vec<bool>,
    pub pairs_matched: usize,
    pub pairs_agree: usize,
    pub control_points: usize,
    /// How far apart matched patches are, before and after the warps.
    pub rigid_off: Vec<f64>,
    pub seam_off: Vec<f64>,
}

/// The brightness the sunlit Moon reaches in the tiles.
pub fn full_moon(quarter: &[Plane]) -> f32 {
    quarter
        .iter()
        .map(|g| percentile(&g.v, 0.995))
        .fold(0.0, f32::max)
}

pub fn place(tiles: &[Tile], log: &[Captured], warp: bool) -> Placed {
    place_within(tiles, log, warp, crate::matching::REACH)
}

/// `place`, searching up to `reach` pixels from the log's shifts.
pub fn place_within(tiles: &[Tile], log: &[Captured], warp: bool, reach: f64) -> Placed {
    let n = tiles.len();
    let views: Vec<Views> = tiles.par_iter().map(Views::of).collect();
    let quarter: Vec<Plane> = tiles.par_iter().map(|t| t.grey(4)).collect();
    let top = full_moon(&quarter);
    // Under 0.3% of the frame Moon: nothing to match but noise and glow.
    let sky: Vec<bool> = quarter
        .iter()
        .map(|g| {
            let lit = g.v.iter().filter(|&&v| v > 0.06 * top).count();
            (lit as f64) < 0.003 * g.v.len() as f64
        })
        .collect();
    let logged = |i: usize, j: usize| {
        (
            log[j].logged.x - log[i].logged.x,
            log[j].logged.y - log[i].logged.y,
        )
    };
    let mut near = Vec::new();
    for i in 0..n {
        for j in i + 1..n {
            let d = logged(i, j);
            if !sky[i]
                && !sky[j]
                && d.0.abs() < 1.3 * tiles[i].w as f64
                && d.1.abs() < 1.3 * tiles[i].h as f64
            {
                near.push((i, j));
            }
        }
    }
    let links: Vec<Link> = near
        .par_iter()
        .filter_map(|&(i, j)| link(i, j, tiles, &views, logged(i, j), reach))
        .collect();
    let pairs_matched = links.len();
    let (mut poses, matched, links, separate) = rough(log, links, tiles[0].h as f64);

    let mut pairs: Vec<Pair> = links
        .iter()
        .flat_map(|l| {
            let mut found = patches(l, tiles, &views, 0.06 * top);
            // An overlap too narrow for patches still says where its tiles
            // are against each other.
            if found.len() < 4 {
                found.extend(whole_overlap(l, tiles));
            }
            found
        })
        .collect();
    refine(&mut poses, &mut pairs, &matched);
    let apart = |poses: &[Pose], pairs: &[Pair]| -> Vec<f64> {
        pairs
            .iter()
            .map(|c| {
                let (a, b) = (poses[c.i].place(c.p), poses[c.j].place(c.q));
                (a.0 - b.0).hypot(a.1 - b.1)
            })
            .collect()
    };
    let rigid_off = apart(&poses, &pairs);
    if warp {
        // Each tile goes half way; what smoothing leaves, again.
        for _ in 0..3 {
            let mut marks = vec![Vec::new(); n];
            for c in &pairs {
                let (a, b) = (poses[c.i].place(c.p), poses[c.j].place(c.q));
                let d = ((b.0 - a.0) / 2.0, (b.1 - a.1) / 2.0);
                let w = f64::from(c.score);
                marks[c.i].push((c.p, d, w));
                marks[c.j].push((c.q, (-d.0, -d.1), w));
            }
            for (k, m) in marks.iter().enumerate() {
                let more = Warp::from(&tiles[k], m);
                poses[k].warp.add(&more);
            }
        }
    }
    let seam_off = apart(&poses, &pairs);
    Placed {
        gains: gains(n, &pairs),
        unmatched: (0..n).map(|k| !matched[k] && !sky[k]).collect(),
        apart: separate,
        sky,
        pairs_matched,
        pairs_agree: links.len(),
        control_points: pairs.len(),
        poses,
        rigid_off,
        seam_off,
    }
}

/// A link as matched points at the overlap's corners, with no say about
/// brightness.
fn whole_overlap(l: &Link, tiles: &[Tile]) -> Vec<Pair> {
    let (a, b) = (&tiles[l.i], &tiles[l.j]);
    let span = |a0: f64, an: usize, b0: f64, bn: usize, d: f64| {
        (a0.max(b0 + d), (a0 + an as f64).min(b0 + d + bn as f64))
    };
    let (x0, x1) = span(a.left, a.w, b.left, b.w, l.dx);
    let (y0, y1) = span(a.top, a.h, b.top, b.h, l.dy);
    [(x0, y0), (x1, y0), (x0, y1), (x1, y1)]
        .map(|(x, y)| Pair {
            i: l.i,
            j: l.j,
            p: (x, y),
            q: (x - l.dx, y - l.dy),
            score: l.score / 4.0,
            level: (0.0, 0.0),
        })
        .to_vec()
}

/// Places from whole-overlap matches, false ones dropped; which tiles they
/// reached; and the links that agree.
fn rough(
    log: &[Captured],
    mut links: Vec<Link>,
    frame: f64,
) -> (Vec<Pose>, Vec<bool>, Vec<Link>, Vec<bool>) {
    let n = log.len();
    let logged: Vec<Place> = log.iter().map(|t| (t.logged.x, t.logged.y)).collect();
    // A false match disagrees by tens of pixels, a true one by a few (the
    // field turns as the Moon crosses the sky): drop the worst, one by one.
    let solved = loop {
        let at = join(&logged, &links);
        let off: Vec<f64> = links
            .iter()
            .map(|l| (at[l.j].0 - at[l.i].0 - l.dx).hypot(at[l.j].1 - at[l.i].1 - l.dy))
            .collect();
        let limit = (4.0 * median(&off)).max(25.0);
        match off.iter().enumerate().max_by(|a, b| a.1.total_cmp(b.1)) {
            Some((k, v)) if *v > limit => {
                links.remove(k);
            }
            _ => break at,
        }
    };
    let group = groups(n, &links);
    let size = |g: usize| group.iter().filter(|&&k| k == g).count();
    let main = (0..n).max_by_key(|&g| (size(g), n - g)).unwrap_or(0);
    let members: Vec<usize> = (0..n)
        .filter(|&k| group[k] == main && size(main) > 1)
        .collect();
    // The largest group agrees with the log on most of its tiles. The rest
    // go by the log corrected as that group shows it needs: its scale and
    // turn are a little off.
    let shift =
        |f: &dyn Fn(usize) -> f64| median(&members.iter().map(|&k| f(k)).collect::<Vec<_>>());
    let sx = shift(&|k| solved[k].0 - logged[k].0);
    let sy = shift(&|k| solved[k].1 - logged[k].1);
    let fix = similarity(
        &members
            .iter()
            .map(|&k| (logged[k], (solved[k].0 - sx, solved[k].1 - sy)))
            .collect::<Vec<_>>(),
    );
    let mut at: Vec<Place> = logged.iter().map(|p| fix(p.0, p.1)).collect();
    // Other groups keep their shape, and sit where that puts them.
    let joined = join(&at, &links);
    let mut matched: Vec<bool> = group.iter().map(|&g| size(g) > 1).collect();
    for k in 0..n {
        let p = if group[k] == main {
            (solved[k].0 - sx, solved[k].1 - sy)
        } else {
            joined[k]
        };
        // Far beyond what the log can be wrong by: matched falsely after all.
        matched[k] &= (p.0 - logged[k].0).hypot(p.1 - logged[k].1) <= 1.5 * frame;
        if matched[k] {
            at[k] = p;
        }
    }
    links.retain(|l| matched[l.i] && matched[l.j]);
    let apart = (0..n).map(|k| matched[k] && group[k] != main).collect();
    (
        at.into_iter().map(|(x, y)| Pose::at(x, y)).collect(),
        matched,
        links,
        apart,
    )
}

/// The places that best fit the links. `near` barely holds each linked group
/// where it is, and alone places a tile with no links.
fn join(near: &[Place], links: &[Link]) -> Vec<Place> {
    let solve = |d: fn(&Link) -> f64, p: fn(&Place) -> f64| {
        let mut eq = Normal::new(near.len());
        for l in links {
            eq.add(&[(l.j, 1.0), (l.i, -1.0)], d(l), f64::from(l.score));
        }
        for (k, v) in near.iter().enumerate() {
            eq.add(&[(k, 1.0)], p(v), 1e-6);
        }
        eq.solve().unwrap_or_else(|| near.iter().map(p).collect())
    };
    let (x, y) = (solve(|l| l.dx, |p| p.0), solve(|l| l.dy, |p| p.1));
    x.into_iter().zip(y).collect()
}

/// A number for each tile, the same for tiles linked to each other.
fn groups(n: usize, links: &[Link]) -> Vec<usize> {
    let mut id: Vec<usize> = (0..n).collect();
    for _ in 0..n {
        for l in links {
            let m = id[l.i].min(id[l.j]);
            (id[l.i], id[l.j]) = (m, m);
        }
    }
    id
}

/// The shift, turn and scale that best take the first places to the second;
/// the typical shift alone with fewer than four to go by.
fn similarity(m: &[(Place, Place)]) -> impl Fn(f64, f64) -> Place + use<> {
    let dx = median(&m.iter().map(|(a, b)| b.0 - a.0).collect::<Vec<_>>());
    let dy = median(&m.iter().map(|(a, b)| b.1 - a.1).collect::<Vec<_>>());
    let mut k = [1.0, 0.0, dx, dy];
    if m.len() >= 4 {
        let mut eq = Normal::new(4);
        for &(a, b) in m {
            eq.add(&[(0, a.0), (1, -a.1), (2, 1.0)], b.0, 1.0);
            eq.add(&[(0, a.1), (1, a.0), (3, 1.0)], b.1, 1.0);
        }
        if let Some(s) = eq.solve()
            && (s[0] - 1.0).abs() < 0.1
            && s[1].abs() < 0.1
        {
            k = [s[0], s[1], s[2], s[3]];
        }
    }
    move |x, y| (k[0] * x - k[1] * y + k[2], k[1] * x + k[0] * y + k[3])
}

/// Places and turns that best join all the patches; drops patches that
/// don't fit.
fn refine(poses: &mut [Pose], pairs: &mut Vec<Pair>, matched: &[bool]) {
    let n = poses.len();
    let before: Vec<(f64, f64)> = poses.iter().map(|p| (p.x, p.y)).collect();
    for round in 0..8 {
        let off: Vec<f64> = pairs
            .iter()
            .map(|c| {
                let (a, b) = (poses[c.i].rigid(c.p), poses[c.j].rigid(c.q));
                (a.0 - b.0).hypot(a.1 - b.1)
            })
            .collect();
        let typical = median(&off).max(0.3);
        if round >= 4 {
            let mut o = off.iter();
            pairs.retain(|_| *o.next().unwrap_or(&0.0) < (6.0 * typical).max(4.0));
        }
        // Unknowns: each tile's small further shift and turn (the turn times
        // 1000 px, to be of a size with the shifts).
        let mut eq = Normal::new(3 * n);
        for (c, off) in pairs.iter().zip(&off) {
            let (a, b) = (poses[c.i].rigid(c.p), poses[c.j].rigid(c.q));
            let ra = (a.0 - poses[c.i].x, a.1 - poses[c.i].y);
            let rb = (b.0 - poses[c.j].x, b.1 - poses[c.j].y);
            // Less say for a patch that fits badly.
            let w = f64::from(c.score) / (1.0 + (off / (2.0 * typical)).powi(2));
            let (i, j) = (3 * c.i, 3 * c.j);
            eq.add(
                &[
                    (j, 1.0),
                    (j + 2, -rb.1 / 1000.0),
                    (i, -1.0),
                    (i + 2, ra.1 / 1000.0),
                ],
                a.0 - b.0,
                w,
            );
            eq.add(
                &[
                    (j + 1, 1.0),
                    (j + 2, rb.0 / 1000.0),
                    (i + 1, -1.0),
                    (i + 2, -ra.0 / 1000.0),
                ],
                a.1 - b.1,
                w,
            );
        }
        for (k, p) in poses.iter().enumerate() {
            eq.add(&[(3 * k, 1.0)], before[k].0 - p.x, 1e-4);
            eq.add(&[(3 * k + 1, 1.0)], before[k].1 - p.y, 1e-4);
            // A turn is under a degree or so: a weak pull to none.
            eq.add(&[(3 * k + 2, 1.0)], -p.turn * 1000.0, 1e-2);
        }
        let Some(s) = eq.solve() else { return };
        for (k, p) in poses.iter_mut().enumerate() {
            if matched[k] {
                p.x += s[3 * k];
                p.y += s[3 * k + 1];
                p.turn += s[3 * k + 2] / 1000.0;
            }
        }
    }
}

/// Each tile's brightness correction, so overlaps agree.
fn gains(n: usize, pairs: &[Pair]) -> Vec<f32> {
    let mut eq = Normal::new(n);
    let mut done = Vec::new();
    for c in pairs {
        if done.contains(&(c.i, c.j)) {
            continue;
        }
        done.push((c.i, c.j));
        let r: Vec<f64> = pairs
            .iter()
            .filter(|d| (d.i, d.j) == (c.i, c.j) && d.level.1 > 0.0)
            .map(|d| f64::from(d.level.0 / d.level.1).ln())
            .collect();
        if r.len() >= 5 {
            eq.add(&[(c.j, 1.0), (c.i, -1.0)], median(&r), 1.0);
        }
    }
    for k in 0..n {
        eq.add(&[(k, 1.0)], 0.0, 0.01);
    }
    eq.solve().map_or(vec![1.0; n], |s| {
        s.iter().map(|g| g.clamp(-0.5, 0.5).exp() as f32).collect()
    })
}
