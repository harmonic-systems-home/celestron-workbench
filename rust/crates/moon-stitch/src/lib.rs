//! Joins the stacked tiles of a Moon mosaic into one picture (ADR 0024).
//!
//! 1. Every pair of tiles the session log puts near each other is matched
//!    where they overlap, within reach of the logged shift.
//! 2. Small patches all over each overlap are matched to a part of a pixel.
//! 3. Every tile's place and turn are solved for together.
//! 4. What the patches still disagree by (the air's distortion, frozen into
//!    each stack) is shared between the two tiles, so seams meet.
//! 5. Brightness is blended widely and detail over a narrow seam.
//! 6. The colours are balanced and the picture turned to the sky's view.

pub mod blend;
pub mod finish;
pub mod matching;
pub mod place;
pub mod session;
pub mod solve;
pub mod tile;

use serde::Serialize;

/// What was done and how well the tiles agree; `processing/stitch.json`
/// keeps it, under names moon_finish.py reads.
#[derive(Debug, Default, Serialize)]
pub struct Report {
    pub stitcher: String,
    /// How wide a point is spread (full width at half height), and the finest
    /// detail clear of noise, from halves of each video's frames.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blur_px: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blur_arcsec: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clear_detail_px: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clear_detail_arcsec: Option<f64>,
    pub pairs_matched: usize,
    pub pairs_agree: usize,
    pub tiles_placed_by_images: usize,
    pub sky_tiles: Vec<u32>,
    pub unmatched: Vec<u32>,
    pub covered_left_out: Vec<u32>,
    pub placed_from_log_alone: Vec<u32>,
    /// Matched to each other but not to the rest: placed as a group by the
    /// log, and off by as much as it is.
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub apart_from_the_rest: Vec<u32>,
    pub control_points: usize,
    /// How far matched patches were apart (pixels) with the tiles placed
    /// rigidly: the air, and any error in the stacks.
    pub overlap_off_median_px: f32,
    pub overlap_off_p95_px: f32,
    /// The same once that was shared out: what is left at the seams.
    pub seam_off_median_px: f32,
    pub seam_off_p95_px: f32,
    /// Brightness changes made so neighbours agree, least and most.
    pub tile_gains: [f32; 2],
    pub scale_across: f64,
    pub scale_up_down: f64,
    pub turn_deg: f64,
    pub log_off_median_arcsec: i64,
    pub log_off_worst_arcsec: i64,
    pub tiles_over_60_arcsec: usize,
    pub plan_off_median_arcsec: i64,
    pub plan_off_worst_arcsec: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub colour_gains: Option<[f32; 3]>,
    pub orientation: String,
    /// Which shot of each tile shot more than once was used, and why.
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub shots_chosen: Vec<String>,
}
