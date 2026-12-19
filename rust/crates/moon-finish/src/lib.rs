//! Finishes a stitched Moon mosaic (ADR 0025).
//!
//! 1. The picture is turned so the zenith is up: the Moon's bright limb is
//!    found in it, and the ephemeris says where it should point.
//! 2. The sky's level is taken off, and the glow past the limb made black.
//! 3. For the JPEG, the luminance is sharpened as far as its noise allows
//!    and its tones stretched.

pub mod filter;
pub mod limb;
pub mod picture;
pub mod tone;

use limb::{Circle, limb_circle, lit_direction};
use picture::Picture;
use serde::Serialize;

/// Where the bright limb points at the middle of the capture, with the
/// zenith up.
#[derive(Clone, Copy, Debug)]
pub struct Sky {
    /// Degrees clockwise from up.
    pub bright_limb: f64,
    /// 0 full, 180 new.
    pub phase_angle: f64,
}

#[derive(Clone, Debug, Default, Serialize)]
pub struct Turn {
    pub expected_deg: f64,
    pub phase_angle: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub measured_deg: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lit_arc_deg: Option<f64>,
    pub turned_deg: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub why_not: Option<String>,
}

/// What became of the glow past the limb.
#[derive(Clone, Debug, Serialize)]
#[serde(untagged)]
pub enum Glow {
    Trimmed {
        radius_px: i64,
        full_to_px: i64,
        none_from_px: i64,
    },
    Left {
        why_not: String,
    },
}

/// Below this phase angle the Moon is too near full for its bright limb to
/// say which way is up.
const LEAST_PHASE: f64 = 25.0;

fn to(v: f64, places: i32) -> f64 {
    let k = 10f64.powi(places);
    (v * k).round() / k
}

/// Turns the picture so the zenith is up. Leaves it, and says why, when its
/// bright limb can't be measured.
pub fn turn_to_zenith(p: Picture, sky: Sky) -> (Picture, Turn) {
    let mut done = Turn {
        expected_deg: to(sky.bright_limb, 1),
        phase_angle: to(sky.phase_angle, 1),
        ..Turn::default()
    };
    let seen = (sky.phase_angle > LEAST_PHASE)
        .then(|| lit_direction(&p.grey(), &p.covered()))
        .flatten();
    let Some(seen) = seen else {
        done.why_not = Some("no clear lit arc, cusp to cusp".into());
        return (p, done);
    };
    let turn = (sky.bright_limb - seen.clockwise_from_up + 180.0).rem_euclid(360.0) - 180.0;
    done.measured_deg = Some(to(seen.clockwise_from_up, 1));
    done.lit_arc_deg = Some(to(seen.lit_arc_deg, 1));
    done.turned_deg = to(turn, 1);
    if turn.abs() < 0.3 {
        return (p, done);
    }
    (p.turned(turn), done)
}

/// Takes the sky's level off every pixel and makes what no tile covered
/// black. Returns the level taken off: the middle of the darkest tenth of
/// the covered pixels, the band of real sky the stitch keeps round the Moon.
pub fn black_sky(p: &mut Picture) -> [f32; 3] {
    let lum = p.grey();
    let full: Vec<usize> = (0..lum.v.len()).filter(|&i| p.alpha[i] > 0.99).collect();
    let mut sky = [0.0f32; 3];
    if !full.is_empty() {
        let level = tone::percentile(full.iter().map(|&i| lum.v[i]).collect(), 0.10);
        let dark: Vec<usize> = full.into_iter().filter(|&i| lum.v[i] <= level).collect();
        sky =
            [0, 1, 2].map(|c| tone::percentile(dark.iter().map(|&i| p.rgb[c].v[i]).collect(), 0.5));
    }
    for (c, sky) in p.rgb.iter_mut().zip(sky) {
        for (v, a) in c.v.iter_mut().zip(&p.alpha) {
            *v = ((*v - sky) * a).clamp(0.0, 65535.0);
        }
    }
    sky
}

/// The sky past the limb made black: each tile's real sky stays round the
/// Moon, and where the Moon's glow in it was bright it showed as a band with
/// a hard edge. The limb's own soft edge stays: full to 4 px past the fitted
/// limb (at a 1640 px radius), none from 12.
pub fn trim_glow(p: &mut Picture) -> Glow {
    let lum = p.grey();
    let everywhere = vec![true; lum.v.len()];
    let Some(Circle { x, y, r }) = limb_circle(&lum, &everywhere) else {
        return Glow::Left {
            why_not: "no limb found".into(),
        };
    };
    let past = |i: usize| {
        let (px, py) = ((i % lum.w) as f64, (i / lum.w) as f64);
        ((px - x).hypot(py - y) - r) * 1640.0 / r
    };
    let bright = 0.04 * tone::percentile(lum.v.clone(), 0.995);
    let stray = (0..lum.v.len())
        .filter(|&i| lum.v[i] > bright && past(i) > 12.0)
        .count();
    if stray > 50 {
        // Moon past the limb means a tile is misplaced: hiding it won't do.
        return Glow::Left {
            why_not: format!("{stray} px of Moon past the fitted limb"),
        };
    }
    for i in 0..lum.v.len() {
        let k = ((12.0 - past(i)) / 8.0).clamp(0.0, 1.0) as f32;
        if k < 1.0 {
            p.rgb.iter_mut().for_each(|c| c.v[i] *= k);
        }
    }
    Glow::Trimmed {
        radius_px: r.round() as i64,
        full_to_px: 4,
        none_from_px: 12,
    }
}
