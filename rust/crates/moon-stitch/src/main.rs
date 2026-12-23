use anyhow::{Context, Result, ensure};
use clap::Parser;
use cwb_moon_stack::detail::Detail;
use cwb_moon_stitch::{
    Report, blend, finish,
    place::{self, Placed},
    session::{self, Captured, Plan},
    solve::median,
    tile::{Tile, tint_grey},
};
use rayon::prelude::*;
use std::{
    fmt::Write as _,
    path::{Path, PathBuf},
    time::Instant,
};

/// Joins a session's stacked tiles into one 16-bit TIFF.
#[derive(Parser)]
struct Args {
    /// The session's log (session.ndjson).
    log: PathBuf,
    /// The folder of stacked tiles, <video's name>.tif each.
    stacked: PathBuf,
    out: PathBuf,
    /// Writes what was done here, as JSON.
    #[arg(long)]
    report: Option<PathBuf>,
    /// Writes each tile's place here, as CSV.
    #[arg(long)]
    placement: Option<PathBuf>,
    /// Tiles to leave out, by id.
    #[arg(long, value_delimiter = ',')]
    leave_out: Vec<u32>,
    /// Keep each tile rigid: seams may not quite meet.
    #[arg(long)]
    rigid: bool,
}

fn main() -> Result<()> {
    let a = Args::parse();
    let (plan, mut shots) = session::read(&a.log)?;
    shots.retain(|t| !a.leave_out.contains(&t.id));
    let (log, shots_chosen) = session::choose(shots, &a.stacked);
    ensure!(!log.is_empty(), "no captured tiles in the session log");
    let started = Instant::now();
    let mut tiles: Vec<Tile> = log
        .par_iter()
        .map(|t| {
            let stem = PathBuf::from(&t.file).with_extension("tif");
            let name = stem.file_name().context("a tile without a file name")?;
            Tile::read(&a.stacked.join(name))
        })
        .collect::<Result<_>>()?;
    tint_grey(&mut tiles);
    let reach = cwb_moon_stitch::matching::reach(plan.calibration.arcsec_per_pixel);
    let placed = place::place_within(&tiles, &log, !a.rigid, reach);
    let mut report = describe(&plan, &log, &placed);
    report.shots_chosen = shots_chosen;
    if let Some(d) = detail(&log, &a.stacked, &placed) {
        let round = |v: f64| (v * 100.0).round() / 100.0;
        let scale = plan.calibration.arcsec_per_pixel;
        report.blur_px = d.blur_px().map(round);
        report.blur_arcsec = d.blur_px().map(|v| round(v * scale));
        report.clear_detail_px = d.clear_px().map(round);
        report.clear_detail_arcsec = d.clear_px().map(|v| round(v * scale));
    }

    let top = place::full_moon(&tiles.par_iter().map(|t| t.grey(4)).collect::<Vec<_>>());
    let all_sky = placed.sky.iter().all(|&s| s);
    let dropped = covered(&tiles, &placed, top);
    let mut used = Vec::new();
    for (k, t) in tiles.iter().enumerate() {
        if placed.sky[k] && !all_sky {
            continue;
        }
        if dropped.contains(&k) {
            report.covered_left_out.push(log[k].id);
            continue;
        }
        if placed.unmatched[k] {
            report.placed_from_log_alone.push(log[k].id);
        }
        used.push((t, &placed.poses[k], placed.gains[k]));
    }
    let side = side(&used, plan.moon_radius_pixels, top);
    let mut canvas = blend::blend(&used, side, top);
    report.colour_gains = Some(finish::balance(&mut canvas));
    let (canvas, how) = finish::to_sky(canvas, &plan.calibration);
    report.orientation = how;
    finish::write(&a.out, &canvas)?;
    if let Some(p) = &a.placement {
        std::fs::write(p, placement(&plan, &log, &placed))?;
    }
    if let Some(p) = &a.report {
        std::fs::write(p, serde_json::to_string_pretty(&report)? + "\n")?;
    }
    print(&report, tiles.len(), started);
    Ok(())
}

/// The canvas's side: 2.2 Moon radii, or 3 when sunlit Moon lies outside
/// that, as when the plan's centre was well off the Moon's (by 170 px on
/// 2026-12-19, which cut the limb off). What no tile reaches is trimmed.
fn side(tiles: &[(&Tile, &place::Pose, f32)], radius: f64, top: f32) -> usize {
    let usual = (2.2 * radius) as usize & !1;
    let half = usual as f64 / 2.0 - 8.0;
    let outside = tiles.par_iter().any(|(t, pose, _)| {
        let g = t.grey(8);
        (0..g.h).any(|y| {
            (0..g.w).any(|x| {
                let p = pose.place(t.place(x as f64, y as f64, 8));
                g.at(x, y) > 0.04 * top && p.0.abs().max(p.1.abs()) > half
            })
        })
    });
    if outside {
        (3.0 * radius) as usize & !1
    } else {
        usual
    }
}

/// How fine the mosaic's detail is, from what the stacker wrote beside each
/// tile; None unless every tile in the mosaic has it.
fn detail(log: &[Captured], stacked: &Path, p: &Placed) -> Option<Detail> {
    let mut sum = Detail::default();
    for (t, _) in log.iter().zip(&p.sky).filter(|(_, sky)| !**sky) {
        let name = Path::new(&t.file).with_extension("json");
        let text = std::fs::read_to_string(stacked.join(name.file_name()?)).ok()?;
        sum.add(&serde_json::from_str(&text).ok()?);
    }
    Some(sum)
}

/// Tiles matched to nothing whose Moon the matched ones show already: the
/// log alone can be 100 px off, and a misplaced one shows past the limb.
fn covered(tiles: &[Tile], placed: &Placed, top: f32) -> Vec<usize> {
    (0..tiles.len())
        .filter(|&k| placed.unmatched[k])
        .filter(|&k| {
            let g = tiles[k].grey(8);
            let (mut moon, mut seen) = (0usize, 0usize);
            for y in 0..g.h {
                for x in 0..g.w {
                    if g.at(x, y) <= 0.04 * top {
                        continue;
                    }
                    moon += 1;
                    let p = placed.poses[k].place(tiles[k].place(x as f64, y as f64, 8));
                    let by_another = tiles.iter().enumerate().any(|(j, t)| {
                        let q = placed.poses[j].find(p.0, p.1);
                        !placed.unmatched[j]
                            && !placed.sky[j]
                            && (q.0 - t.left - t.w as f64 / 2.0).abs() < t.w as f64 / 2.0
                            && (q.1 - t.top - t.h as f64 / 2.0).abs() < t.h as f64 / 2.0
                    });
                    seen += usize::from(by_another);
                }
            }
            seen as f64 >= 0.97 * moon as f64
        })
        .collect()
}

fn p95(v: &[f64]) -> f32 {
    let mut s = v.to_vec();
    s.sort_by(f64::total_cmp);
    s.get((s.len() * 95 / 100).min(s.len().saturating_sub(1)))
        .copied()
        .unwrap_or(0.0) as f32
}

fn describe(plan: &Plan, log: &[Captured], p: &Placed) -> Report {
    let ids = |on: &[bool]| -> Vec<u32> {
        log.iter()
            .zip(on)
            .filter(|(_, on)| **on)
            .map(|(t, _)| t.id)
            .collect()
    };
    let scale = plan.calibration.arcsec_per_pixel;
    let off = |f: &dyn Fn(&Captured) -> session::Point| -> Vec<f64> {
        log.iter()
            .zip(&p.poses)
            .map(|(t, q)| (q.x - f(t).x).hypot(q.y - f(t).y) * scale)
            .collect()
    };
    let (from_log, from_plan) = (off(&|t| t.logged), off(&|t| t.planned));
    let worst = |v: &[f64]| v.iter().copied().fold(0.0, f64::max).round() as i64;
    let stretch = stretch(log, p).unwrap_or([1.0, 0.0, 0.0, 1.0]);
    let round = |v: f64, n: i32| (v * 10f64.powi(n)).round() / 10f64.powi(n);
    Report {
        stitcher: "the Rust stitcher".into(),
        pairs_matched: p.pairs_matched,
        pairs_agree: p.pairs_agree,
        tiles_placed_by_images: (0..log.len())
            .filter(|&k| !p.sky[k] && !p.unmatched[k] && !p.apart[k])
            .count(),
        sky_tiles: ids(&p.sky),
        unmatched: ids(&p.unmatched),
        apart_from_the_rest: ids(&p.apart),
        control_points: p.control_points,
        overlap_off_median_px: median(&p.rigid_off) as f32,
        overlap_off_p95_px: p95(&p.rigid_off),
        seam_off_median_px: median(&p.seam_off) as f32,
        seam_off_p95_px: p95(&p.seam_off),
        tile_gains: [
            p.gains.iter().copied().fold(f32::MAX, f32::min),
            p.gains.iter().copied().fold(0.0, f32::max),
        ],
        scale_across: round(stretch[0].hypot(stretch[2]), 4),
        scale_up_down: round(stretch[1].hypot(stretch[3]), 4),
        turn_deg: round(stretch[2].atan2(stretch[0]).to_degrees(), 2),
        log_off_median_arcsec: median(&from_log).round() as i64,
        log_off_worst_arcsec: worst(&from_log),
        tiles_over_60_arcsec: from_log.iter().filter(|v| **v > 60.0).count(),
        plan_off_median_arcsec: median(&from_plan).round() as i64,
        plan_off_worst_arcsec: worst(&from_plan),
        ..Report::default()
    }
}

/// How the log's places map onto the images': [xx, xy, yx, yy].
fn stretch(log: &[Captured], p: &Placed) -> Option<[f64; 4]> {
    let fit = |f: &dyn Fn(usize) -> f64| {
        let mut eq = cwb_moon_stitch::solve::Normal::new(3);
        for (k, t) in log.iter().enumerate() {
            eq.add(&[(0, t.logged.x), (1, t.logged.y), (2, 1.0)], f(k), 1.0);
        }
        eq.solve()
    };
    let (x, y) = (fit(&|k| p.poses[k].x)?, fit(&|k| p.poses[k].y)?);
    Some([x[0], x[1], y[0], y[1]])
}

fn placement(plan: &Plan, log: &[Captured], p: &Placed) -> String {
    let s = plan.calibration.arcsec_per_pixel;
    let mut rows: Vec<_> = log.iter().zip(&p.poses).collect();
    rows.sort_by(|a, b| a.0.start.cmp(&b.0.start));
    let mut out = String::from(
        "id,start,file,image_x,image_y,log_off_arcsec,log_dx_arcsec,log_dy_arcsec,plan_off_arcsec,turn_deg\n",
    );
    for (t, q) in rows {
        let (dx, dy) = (q.x - t.logged.x, q.y - t.logged.y);
        let plan = (q.x - t.planned.x).hypot(q.y - t.planned.y);
        let _ = writeln!(
            out,
            "{},{},{},{:.1},{:.1},{:.0},{:.0},{:.0},{:.0},{:.3}",
            t.id,
            t.start,
            t.file,
            q.x,
            q.y,
            dx.hypot(dy) * s,
            dx * s,
            dy * s,
            plan * s,
            q.turn.to_degrees()
        );
    }
    out
}

fn print(r: &Report, n: usize, started: Instant) {
    if let (Some(px), Some(sec), Some(clear)) = (r.blur_px, r.blur_arcsec, r.clear_detail_arcsec) {
        println!(
            "  Sharpness: a point spreads to {sec:.1}″ ({px:.1} px); detail clear of noise to {clear:.1}″."
        );
    }
    let list = |v: &[u32]| v.iter().map(u32::to_string).collect::<Vec<_>>().join(", ");
    if !r.apart_from_the_rest.is_empty() {
        println!(
            "  WARNING: tiles {} matched each other but none of the rest: placed together by the log, they may be off by its error.",
            list(&r.apart_from_the_rest)
        );
    }
    for s in &r.shots_chosen {
        println!("  Shot again: {s}.");
    }
    println!(
        "  {} pairs matched; {} agree; {} of {n} tiles placed by them.",
        r.pairs_matched, r.pairs_agree, r.tiles_placed_by_images
    );
    if !r.sky_tiles.is_empty() {
        println!("  Sky alone, left out: tiles {}.", list(&r.sky_tiles));
    }
    if !r.covered_left_out.is_empty() {
        println!(
            "  Left out, matched to no neighbour and covered by others: tiles {}.",
            list(&r.covered_left_out)
        );
    }
    if !r.placed_from_log_alone.is_empty() {
        println!(
            "  Placed from the log alone: tiles {}.",
            list(&r.placed_from_log_alone)
        );
    }
    println!(
        "  {} patches matched in the overlaps: {:.2} px apart (95% within {:.1}); {:.2} px ({:.1}) at the seams once shared out.",
        r.control_points,
        r.overlap_off_median_px,
        r.overlap_off_p95_px,
        r.seam_off_median_px,
        r.seam_off_p95_px
    );
    println!(
        "  The images against the log: ×{:.3} across, ×{:.3} up and down, turned {:+.2}°; off by median {}″, worst {}″.",
        r.scale_across,
        r.scale_up_down,
        r.turn_deg,
        r.log_off_median_arcsec,
        r.log_off_worst_arcsec
    );
    println!(
        "  Tile brightness ×{:.3} to ×{:.3}. {}. {:.1} s.",
        r.tile_gains[0],
        r.tile_gains[1],
        r.orientation,
        started.elapsed().as_secs_f32()
    );
}
