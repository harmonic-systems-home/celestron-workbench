//! The session log: the plan, and where each tile was when it was recorded.

use anyhow::{Context, Result};
use serde::Deserialize;
use std::{collections::BTreeMap, path::Path};

#[derive(Clone, Copy, Debug, Deserialize, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

/// Sky offsets to pixel offsets, and the scale.
#[derive(Clone, Debug, Deserialize)]
pub struct Calibration {
    pub a: f64,
    pub b: f64,
    pub c: f64,
    pub d: f64,
    #[serde(rename = "arcsecPerPixel")]
    pub arcsec_per_pixel: f64,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    pub calibration: Calibration,
    pub frame_width: usize,
    pub frame_height: usize,
    pub moon_radius_pixels: f64,
    pub tiles: Vec<PlannedTile>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct PlannedTile {
    pub id: u32,
    pub center: Point,
}

/// A captured tile; places are of its centre, from the Moon's, in pixels.
#[derive(Clone, Debug)]
pub struct Captured {
    pub id: u32,
    pub file: String,
    pub start: String,
    pub logged: Point,
    pub planned: Point,
}

#[derive(Deserialize)]
struct TileLine {
    id: u32,
    #[serde(default)]
    state: String,
    #[serde(default)]
    file: Option<String>,
    #[serde(default)]
    start: Option<String>,
    #[serde(default)]
    measured: Option<Point>,
}

/// The last plan, and every finished shot of each tile since: a tile shot
/// again has a video of its own (2026-12-22), and `choose` picks one.
pub fn read(path: &Path) -> Result<(Plan, Vec<Captured>)> {
    let text =
        std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    parse(&text)
}

pub fn parse(text: &str) -> Result<(Plan, Vec<Captured>)> {
    let mut plan: Option<Plan> = None;
    // Each tile's finished shots, in order, one per video (before
    // 2026-12-22 a shot again reused the name: the last of those counts).
    let mut shots: BTreeMap<u32, Vec<TileLine>> = BTreeMap::new();
    for (n, line) in text.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        let v: serde_json::Value =
            serde_json::from_str(line).with_context(|| format!("line {}", n + 1))?;
        match v.get("type").and_then(|t| t.as_str()) {
            Some("plan") => {
                plan = Some(serde_json::from_value(v).context("the plan")?);
                shots.clear();
            }
            Some("tile") => {
                let t: TileLine = serde_json::from_value(v)
                    .with_context(|| format!("the tile on line {}", n + 1))?;
                if t.state == "done" {
                    let list = shots.entry(t.id).or_default();
                    list.retain(|o| o.file != t.file);
                    list.push(t);
                }
            }
            _ => {}
        }
    }
    let plan = plan.context("no plan in the session log")?;
    let mut out = Vec::new();
    for t in shots.into_values().flatten() {
        let planned = plan
            .tiles
            .iter()
            .find(|p| p.id == t.id)
            .with_context(|| format!("tile {} isn't in the plan", t.id))?
            .center;
        out.push(Captured {
            id: t.id,
            file: t.file.context("a finished tile without a file")?,
            start: t.start.unwrap_or_default(),
            logged: t.measured.unwrap_or(planned),
            planned,
        });
    }
    Ok((plan, out))
}

/// One shot of each tile: the latest, unless an earlier one has clearly more
/// Moon in it (the stacker's alignment places, in `<video>.json` beside the
/// stack), as when a shot again at the limb caught only sky. Shots with no
/// stack are passed over while another has one. Says what it chose where a
/// tile had more than one shot.
pub fn choose(shots: Vec<Captured>, stacked: &Path) -> (Vec<Captured>, Vec<String>) {
    let mut by_id: BTreeMap<u32, Vec<Captured>> = BTreeMap::new();
    for t in shots {
        by_id.entry(t.id).or_default().push(t);
    }
    let stem = |t: &Captured| {
        Path::new(&t.file)
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_default()
    };
    let mut out = Vec::new();
    let mut notes = Vec::new();
    for (id, mut list) in by_id {
        if list.len() == 1 {
            out.push(list.pop().unwrap());
            continue;
        }
        let total = list.len();
        let has_stack: Vec<bool> = list
            .iter()
            .map(|t| stacked.join(format!("{}.tif", stem(t))).exists())
            .collect();
        let places: Vec<Option<f64>> = list
            .iter()
            .map(|t| {
                let text =
                    std::fs::read_to_string(stacked.join(format!("{}.json", stem(t)))).ok()?;
                let v: serde_json::Value = serde_json::from_str(&text).ok()?;
                v.get("places")?.as_f64()
            })
            .collect();
        let usable: Vec<usize> = if has_stack.iter().any(|&b| b) {
            (0..total).filter(|&k| has_stack[k]).collect()
        } else {
            (0..total).collect()
        };
        let latest = *usable.last().unwrap();
        // The most Moon; on a tie, the later.
        let best = usable
            .iter()
            .copied()
            .max_by(|&a, &b| {
                places[a]
                    .unwrap_or(-1.0)
                    .total_cmp(&places[b].unwrap_or(-1.0))
                    .then(a.cmp(&b))
            })
            .unwrap();
        let pick = match (places[latest], places[best]) {
            (Some(l), Some(b)) if b > 0.0 && l < 0.9 * b => best,
            _ => latest,
        };
        let say =
            |k: usize| places[k].map_or("no record".to_string(), |p| format!("{p:.0} places"));
        let others: Vec<String> = (0..total)
            .filter(|&k| k != pick)
            .map(|k| format!("shot {} {}", k + 1, say(k)))
            .collect();
        notes.push(format!(
            "tile {id}: shot {} of {total} used ({}; {})",
            pick + 1,
            say(pick),
            others.join(", ")
        ));
        out.push(list.swap_remove(pick));
    }
    (out, notes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_the_last_word_on_each_tile() {
        let plan = r#"{"type":"plan","calibration":{"a":1,"b":0,"c":0,"d":1,"arcsecPerPixel":0.6},"frameWidth":1920,"frameHeight":1080,"moonRadiusPixels":1500,"tiles":[{"id":0,"center":{"x":1,"y":2}},{"id":1,"center":{"x":3,"y":4}}]}"#;
        let text = format!(
            "{plan}\n{}\n{}\n{}\n{}\n",
            r#"{"type":"tile","id":0,"state":"failed"}"#,
            r#"{"type":"note"}"#,
            r#"{"type":"tile","id":0,"state":"done","file":"a.ser","measured":{"x":5,"y":6}}"#,
            r#"{"type":"tile","id":1,"state":"failed"}"#
        );
        let (p, t) = parse(&text).unwrap();
        assert_eq!(p.frame_width, 1920);
        assert_eq!(t.len(), 1);
        assert_eq!(t[0].logged, Point { x: 5.0, y: 6.0 });
        assert_eq!(t[0].planned, Point { x: 1.0, y: 2.0 });
        assert!(parse("").is_err());
    }

    #[test]
    fn every_shot_is_kept_and_the_one_with_the_moon_is_chosen() {
        let plan = r#"{"type":"plan","calibration":{"a":1,"b":0,"c":0,"d":1,"arcsecPerPixel":0.6},"frameWidth":1920,"frameHeight":1080,"moonRadiusPixels":1500,"tiles":[{"id":0,"center":{"x":1,"y":2}},{"id":1,"center":{"x":3,"y":4}}]}"#;
        let text = format!(
            "{plan}\n{}\n{}\n{}\n{}\n",
            r#"{"type":"tile","id":0,"state":"done","file":"t0.ser"}"#,
            r#"{"type":"tile","id":1,"state":"done","file":"t1.ser"}"#,
            r#"{"type":"tile","id":0,"state":"done","file":"t0-2.ser"}"#,
            r#"{"type":"tile","id":1,"state":"failed"}"#
        );
        let (_, shots) = parse(&text).unwrap();
        // A shot again that failed doesn't lose the first.
        assert_eq!(
            shots.iter().map(|t| t.file.as_str()).collect::<Vec<_>>(),
            ["t0.ser", "t0-2.ser", "t1.ser"]
        );
        let dir = std::env::temp_dir().join(format!("choose-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let put = |stem: &str, places: u32| {
            std::fs::write(dir.join(format!("{stem}.tif")), b"x").unwrap();
            std::fs::write(
                dir.join(format!("{stem}.json")),
                format!(r#"{{"places":{places}}}"#),
            )
            .unwrap();
        };
        put("t1", 300);
        // The shot again caught only sky: the first is used.
        put("t0", 528);
        put("t0-2", 0);
        let (chosen, notes) = choose(shots.clone(), &dir);
        assert_eq!(
            chosen.iter().map(|t| t.file.as_str()).collect::<Vec<_>>(),
            ["t0.ser", "t1.ser"]
        );
        assert!(
            notes[0].starts_with("tile 0: shot 1 of 2 used"),
            "{notes:?}"
        );
        // Both on the Moon: the later.
        put("t0-2", 500);
        let (chosen, _) = choose(shots.clone(), &dir);
        assert_eq!(chosen[0].file, "t0-2.ser");
        // The later not stacked: the earlier.
        std::fs::remove_file(dir.join("t0-2.tif")).unwrap();
        let (chosen, _) = choose(shots, &dir);
        assert_eq!(chosen[0].file, "t0.ser");
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
