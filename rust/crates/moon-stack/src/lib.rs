//! Stacks one tile's video of the Moon into one picture.
//!
//! Written from the textbook methods (lucky imaging, cross-correlation,
//! Lucas-Kanade registration), not from any other stacker's source:
//!
//! 1. every frame is reduced to a half-size, band-passed luminance;
//! 2. frames are aligned as a whole to the sharpest, then to the mean of the
//!    sharpest, whose geometry is free of any one frame's distortion;
//! 3. on a grid of points, each frame's remaining local shift (the air's
//!    distortion) is solved for, held towards zero where the picture says
//!    little (sky, or along a straight limb);
//! 4. round each point the sharpest frames there are averaged in colour,
//!    blending smoothly from point to point.

pub mod align;
pub mod detail;
pub mod plane;
pub mod ser;
pub mod stack;
pub mod tiff_out;

pub use ser::Ser;
pub use stack::{Options, Stacked, stack};
