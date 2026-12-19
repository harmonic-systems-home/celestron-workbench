//! Colours balanced, and the picture turned to the sky's view.

use crate::blend::Canvas;
use crate::session::Calibration;
use crate::tile::percentile;
use anyhow::{Context, Result};
use std::{fs::File, io::BufWriter, path::Path};
use tiff::encoder::{Compression, TiffEncoder, colortype};
use tiff::tags::Tag;

/// Scales the colours so the lit Moon's medians match (it is near enough
/// grey; a colour sensor's raw green runs strong), then all together so the
/// brightest stays below full scale. Returns the gains.
pub fn balance(c: &mut Canvas) -> [f32; 3] {
    let covered: Vec<&[u16; 4]> = c
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .filter(|p| p[3] > 0)
        .collect();
    if covered.is_empty() {
        return [1.0; 3];
    }
    let grey = |p: &[u16; 4]| (f32::from(p[0]) + f32::from(p[1]) + f32::from(p[2])) / 3.0;
    let lum: Vec<f32> = covered.iter().map(|p| grey(p)).collect();
    let floor = 0.1 * percentile(&lum, 0.999);
    let channel = |k: usize, lit: bool| -> Vec<f32> {
        covered
            .iter()
            .zip(&lum)
            .filter(|(_, l)| !lit || **l > floor)
            .map(|(p, _)| f32::from(p[k]))
            .collect()
    };
    let mid = [0, 1, 2].map(|k| percentile(&channel(k, true), 0.5).max(1.0));
    let most = mid.iter().copied().fold(0.0, f32::max);
    let mut g = mid.map(|m| most / m);
    let top = (0..3)
        .map(|k| percentile(&channel(k, false), 0.9999) * g[k])
        .fold(1.0, f32::max);
    let all = (65535.0 * 0.98 / top).min(1.0);
    g = g.map(|v| v * all);
    for p in c.rgba.as_chunks_mut::<4>().0 {
        for k in 0..3 {
            p[k] = (f32::from(p[k]) * g[k]).min(65535.0) as u16;
        }
    }
    g
}

/// Turns and flips the picture (camera pixels) to the view on the sky:
/// altitude up, unmirrored, to the nearest quarter turn. The calibration
/// takes sky offsets to pixel offsets and a feature at pixel offset p is at
/// sky offset -M⁻¹p; rows count down, so the view is D·(-M⁻¹), D flipping y.
pub fn to_sky(c: Canvas, cal: &Calibration) -> (Canvas, String) {
    let det = cal.a * cal.d - cal.b * cal.c;
    let k = 1.0 / det.abs().sqrt();
    let s = det.signum() * k;
    // D · -(1/det)[d -b; -c a], scaled to unit size.
    let t = [[-cal.d * s, cal.b * s], [-cal.c * s, cal.a * s]];
    let mirrored = t[0][0] * t[1][1] - t[0][1] * t[1][0] < 0.0;
    let swap = t[0][1].abs() > t[0][0].abs();
    let (qx, qy) = if swap {
        (t[0][1].signum(), t[1][0].signum())
    } else {
        (t[0][0].signum(), t[1][1].signum())
    };
    let (w, h) = if swap { (c.h, c.w) } else { (c.w, c.h) };
    let mut rgba = Vec::with_capacity(c.rgba.len());
    for y in 0..h {
        for x in 0..w {
            let u = if qx < 0.0 { w - 1 - x } else { x };
            let v = if qy < 0.0 { h - 1 - y } else { y };
            let (sx, sy) = if swap { (v, u) } else { (u, v) };
            let i = (sy * c.w + sx) * 4;
            rgba.extend_from_slice(&c.rgba[i..i + 4]);
        }
    }
    // What turn is left: t · snapped⁻¹, its first column.
    let (c0, c1) = if swap {
        (t[0][1] * qx, t[1][1] * qx)
    } else {
        (t[0][0] * qx, t[1][0] * qx)
    };
    let left = c1.atan2(c0).to_degrees().abs();
    let mut how = Vec::new();
    if swap {
        how.push("swapped".to_owned());
    }
    if qx < 0.0 {
        how.push("flipped left-right".to_owned());
    }
    if qy < 0.0 {
        how.push("flipped top-bottom".to_owned());
    }
    how.push(format!("{left:.1}° of turn left"));
    let what = format!(
        "{}turned to altitude up ({})",
        if mirrored { "unmirrored and " } else { "" },
        how.join(", ")
    );
    (Canvas { w, h, rgba }, what)
}

pub fn write(path: &Path, c: &Canvas) -> Result<()> {
    let file = File::create(path).with_context(|| format!("creating {}", path.display()))?;
    let mut enc = TiffEncoder::new(BufWriter::new(file))?.with_compression(Compression::Lzw);
    let mut image = enc.new_image::<colortype::RGBA16>(c.w as u32, c.h as u32)?;
    // Says the fourth channel is alpha, not multiplied into the colours;
    // without it readers take it for a colour.
    image.encoder().write_tag(Tag::ExtraSamples, &[2u16][..])?;
    image.write_data(&c.rgba)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cal(a: f64, b: f64, c: f64, d: f64) -> Calibration {
        Calibration {
            a,
            b,
            c,
            d,
            arcsec_per_pixel: 0.6,
        }
    }

    fn corners() -> Canvas {
        // 1 2
        // 3 4
        let rgba = [1u16, 2, 3, 4].iter().flat_map(|&v| [v, v, v, 9]).collect();
        Canvas { w: 2, h: 2, rgba }
    }

    #[test]
    fn turns_to_the_sky_s_view() {
        // A feature right of centre is at less azimuth, one below centre at
        // more altitude: both axes flip.
        let (c, how) = to_sky(corners(), &cal(1.6, 0.0, 0.0, -1.6));
        let seen: Vec<u16> = c.rgba.iter().step_by(4).copied().collect();
        assert_eq!(seen, [4, 3, 2, 1]);
        assert!(how.starts_with("turned"), "{how}");
        // The December camera: turned a quarter and not mirrored.
        let (c, how) = to_sky(corners(), &cal(0.046, 1.657, -1.657, 0.046));
        let seen: Vec<u16> = c.rgba.iter().step_by(4).copied().collect();
        assert_eq!(seen, [1, 3, 2, 4]);
        assert!(how.contains("swapped, 1.6°"), "{how}");
    }

    #[test]
    fn makes_the_moon_grey() {
        let rgba = (0..4000u16)
            .flat_map(|i| {
                let v = 1000 + i;
                [v, 2 * v, v / 2, 65535]
            })
            .collect();
        let mut c = Canvas {
            w: 100,
            h: 40,
            rgba,
        };
        let g = balance(&mut c);
        assert!((g[0] - 2.0).abs() < 0.01 && (g[2] - 4.0).abs() < 0.01);
        let p = &c.rgba[8000..8003];
        assert!(p[0].abs_diff(p[1]) < 5 && p[2].abs_diff(p[1]) < 5);
    }
}
