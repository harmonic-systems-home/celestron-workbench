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

/// The last plan, and the last line about each tile since.
pub fn read(path: &Path) -> Result<(Plan, Vec<Captured>)> {
    let text =
        std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    parse(&text)
}

pub fn parse(text: &str) -> Result<(Plan, Vec<Captured>)> {
    let mut plan: Option<Plan> = None;
    let mut last: BTreeMap<u32, TileLine> = BTreeMap::new();
    for (n, line) in text.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        let v: serde_json::Value =
            serde_json::from_str(line).with_context(|| format!("line {}", n + 1))?;
        match v.get("type").and_then(|t| t.as_str()) {
            Some("plan") => {
                plan = Some(serde_json::from_value(v).context("the plan")?);
                last.clear();
            }
            Some("tile") => {
                let t: TileLine = serde_json::from_value(v)
                    .with_context(|| format!("the tile on line {}", n + 1))?;
                last.insert(t.id, t);
            }
            _ => {}
        }
    }
    let plan = plan.context("no plan in the session log")?;
    let mut out = Vec::new();
    for t in last.into_values().filter(|t| t.state == "done") {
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
}
