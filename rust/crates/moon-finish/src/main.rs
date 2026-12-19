use anyhow::{Context, Result, ensure};
use clap::Parser;
use cwb_moon_finish::{Glow, Sky, black_sky, picture::Picture, tone, trim_glow, turn_to_zenith};
use cwb_moon_stack::plane::Plane;
use serde_json::{Map, Value, json};
use std::path::PathBuf;

/// Finishes a stitched Moon mosaic in place, and writes a JPEG beside it.
#[derive(Parser)]
struct Args {
    /// The stitch's 16-bit TIFF, still with its alpha.
    mosaic: PathBuf,
    /// Where the bright limb points at the middle of the capture with the
    /// zenith up, degrees clockwise from up. Without it nothing is turned.
    #[arg(long, requires = "phase_angle", allow_negative_numbers = true)]
    bright_limb: Option<f64>,
    /// The Moon's phase angle then, degrees (0 full, 180 new).
    #[arg(long)]
    phase_angle: Option<f64>,
    /// Records what was done in this JSON file, keeping what else it holds.
    #[arg(long)]
    record: Option<PathBuf>,
    /// Writes which pixels the tiles covered here, as a PNG.
    #[arg(long)]
    coverage: Option<PathBuf>,
}

fn main() -> Result<()> {
    let a = Args::parse();
    let mut p = Picture::read(&a.mosaic)?;
    ensure!(p.w() > 16 && p.h() > 16, "the mosaic is empty");
    let mut done = Map::new();
    if let (Some(bright_limb), Some(phase_angle)) = (a.bright_limb, a.phase_angle) {
        let turn;
        (p, turn) = turn_to_zenith(
            p,
            Sky {
                bright_limb,
                phase_angle,
            },
        );
        match (&turn.why_not, turn.measured_deg) {
            (None, Some(seen)) => println!(
                "Turned {:.1}° {} to put the zenith up (bright limb {seen:.1}° → {:.1}°).",
                turn.turned_deg.abs(),
                if turn.turned_deg > 0.0 {
                    "clockwise"
                } else {
                    "counterclockwise"
                },
                turn.expected_deg
            ),
            _ => println!("Left as stitched (couldn't find the bright limb's direction)."),
        }
        done.insert("zenith_turn".into(), serde_json::to_value(turn)?);
    }
    let covered = p.covered();
    let sky = black_sky(&mut p);
    let glow = trim_glow(&mut p);
    if let Glow::Left { why_not } = &glow {
        println!("Glow past the limb left as it was ({why_not}).");
    }
    if let Some(path) = &a.coverage {
        Picture::write_coverage(&covered, p.w(), path)?;
    }
    p.write(&a.mosaic)?;

    let [r, g, b] = &p.rgb;
    let lum = Plane {
        w: p.w(),
        h: p.h(),
        v: (0..r.v.len())
            .map(|i| 0.2126 * r.v[i] + 0.7152 * g.v[i] + 0.0722 * b.v[i])
            .collect(),
    };
    let (px, jpeg) = tone::picture(&lum);
    let out = a.mosaic.with_extension("jpg");
    jpeg_encoder::Encoder::new_file(&out, tone::QUALITY)?
        .encode(
            &px,
            u16::try_from(p.w())?,
            u16::try_from(p.h())?,
            jpeg_encoder::ColorType::Luma,
        )
        .with_context(|| format!("writing {}", out.display()))?;
    println!(
        "Wrote {}, sharpened ×{:.1} (noise {:.2}% → {:.2}%).",
        out.display(),
        jpeg.sharpen.amount,
        jpeg.sharpen.noise_before_pct,
        jpeg.sharpen.noise_after_pct
    );

    if let Some(path) = &a.record {
        done.insert("flattened_sky".into(), json!(sky.map(|v| v.round() as i64)));
        done.insert("sky_subtracted".into(), json!(true));
        done.insert("bits".into(), json!(16));
        done.insert("limb_glow".into(), serde_json::to_value(glow)?);
        done.insert("jpeg".into(), serde_json::to_value(jpeg)?);
        let mut all: Map<String, Value> = match std::fs::read_to_string(path) {
            Ok(s) => {
                serde_json::from_str(&s).with_context(|| format!("reading {}", path.display()))?
            }
            Err(_) => Map::new(),
        };
        // Measured on the last stitch, so stale.
        all.remove("selenographic");
        all.remove("zenith_turn");
        all.extend(done);
        std::fs::write(path, serde_json::to_string_pretty(&all)? + "\n")?;
    }
    Ok(())
}
