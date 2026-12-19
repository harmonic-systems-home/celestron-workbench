//! A made-up half Moon, its bright limb pointing a known way, is turned,
//! put on a black sky and made into a JPEG's tones.

use cwb_moon_finish::{Glow, Sky, black_sky, picture::Picture, tone, trim_glow, turn_to_zenith};
use cwb_moon_stack::plane::Plane;

const R: f64 = 300.0;

/// Lit from `limb` degrees clockwise from up, at a 100° phase, on a glowing
/// sky, with a rim no tile covered.
fn half_moon(limb: f64) -> Picture {
    let (s, c) = limb.to_radians().sin_cos();
    let phase = 100f64.to_radians();
    let grey = Plane::from_fn(800, 700, |x, y| {
        let (x, y) = (x as f64 - 390.0, y as f64 - 360.0);
        let edge = (R + 0.5 - x.hypot(y)).clamp(0.0, 1.0);
        let z = (R * R - x * x - y * y).max(0.0).sqrt();
        // The Sun: phase degrees from the viewer, towards the bright limb.
        let sun = ((x * s - y * c) * phase.sin() + z * phase.cos()) / R;
        let glow = 300.0 / (1.0 + (x.hypot(y) - R).abs() / 20.0);
        // A fixed grain, so there is noise to hold sharpening back.
        let grain = ((x * 12.9898 + y * 78.233).sin() * 43758.5453).fract();
        (500.0 + glow + edge * 30000.0 * sun.max(0.0).powf(0.6) + 60.0 * grain) as f32
    });
    let alpha = (0..800 * 700).map(|i| f32::from(i % 800 > 5)).collect();
    Picture {
        rgb: [grey.clone(), grey.clone(), grey],
        alpha,
        mono: true,
    }
}

#[test]
fn turns_the_zenith_up_and_blackens_the_sky() {
    for (limb, up) in [(163.0, 151.0), (84.0, 86.5), (3.0, 355.0)] {
        let sky = Sky {
            bright_limb: up,
            phase_angle: 100.0,
        };
        let (mut p, turn) = turn_to_zenith(half_moon(limb), sky);
        let seen = turn.measured_deg.expect("a clear lit arc");
        assert!((seen - limb).abs() < 0.5, "{limb}: {seen}");
        // Once turned, it points the right way.
        let (_, again) = turn_to_zenith(
            Picture {
                rgb: p.rgb.clone(),
                alpha: p.alpha.clone(),
                mono: true,
            },
            sky,
        );
        assert!(again.turned_deg.abs() <= 0.3, "{limb}: {again:?}");
        let level = black_sky(&mut p);
        assert!(
            level.iter().all(|v| (500.0..700.0).contains(v)),
            "{level:?}"
        );
        assert!(
            matches!(trim_glow(&mut p), Glow::Trimmed { radius_px, .. } if (radius_px as f64 - R).abs() < 2.0)
        );
        assert_eq!(p.grey().at(2, 2), 0.0);
        let (px, jpeg) = tone::picture(&p.grey());
        assert_eq!(px[2 * p.w() + 2], 0);
        assert!(jpeg.sharpen.noise_after_pct <= 0.81, "{jpeg:?}");
        assert!(px.iter().any(|v| *v > 240));
    }
}

#[test]
fn leaves_a_near_full_moon() {
    let sky = Sky {
        bright_limb: 90.0,
        phase_angle: 10.0,
    };
    let (p, turn) = turn_to_zenith(half_moon(0.0), sky);
    assert!(turn.why_not.is_some());
    assert_eq!((p.w(), p.h()), (800, 700));
}
