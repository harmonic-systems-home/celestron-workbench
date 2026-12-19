# ADR 0025: Finishing the Moon mosaics in Rust

**Status:** Accepted. Follows [ADR 0024](0024-moon-stitcher.md).

## Decision

`rust/crates/moon-finish` takes the raw mosaic to the finished TIFF and JPEG, by the same steps as `moon_finish.py`:

1. Fit the limb's circle and find the lit arc's middle, and turn the picture so it points where the ephemeris says with the zenith up. The caller gives that direction and the phase angle; the crate has no ephemeris and never sees the site. The app already works both out.
2. Take off the sky's level, make what no tile covered black, and trim the glow past the limb.
3. Sharpen the luminance as far as its noise allows, stretch its tones, and write the JPEG.

It resamples with a Lanczos filter held to its neighbours' range, where the script uses a cubic spline. `moon-process.sh` uses it by default since 2026-12-19; `--finisher python` still runs the script's own steps, as does `moon_finish.py` run by itself. The report and the run log stay in `moon_finish.py`: they are for the desktop.

## Evidence (2026-12-19, ten December mosaics)

From the same stitches, Rust against Python: the bright limb's direction within 0.1°, the limb's radius within 1 px, the sky's level within 1 of 65535, the sharpening amount within 0.15. The JPEGs' correlation is 0.995 or more once lined up to a whole pixel, and exactly 1 for the one that isn't turned. It takes 1–5 s a mosaic.

## Open points

- The bright limb can't be measured in every mosaic. 2026-12-17 17:14 is left as stitched by both, 1.1° off.
- A Moon near full is left as stitched. On the desktop `moon_composite.py` then turns it by its craters, from the map, which the app won't have.
- Still to do: a sharpness figure from the capture itself, and all of this in the app.
