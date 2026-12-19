# ADR 0024: Our own stitcher for the Moon mosaics

**Status:** Accepted. Follows [ADR 0023](0023-moon-stacker.md), for the same reasons: a free app others can install, and the finished mosaic at the telescope.

## Decision

`rust/crates/moon-stitch` joins a session's stacked tiles into the raw mosaic, in place of Hugin. It is written from textbook methods and uses only permissively licensed crates.

1. Pairs of tiles the session log puts near each other are matched over their whole overlap, within 200 px of the logged shift. False matches are dropped, the worst first.
2. Tiles the matches join keep their shape even when they form several groups; each group sits where the log, corrected by the largest group, puts it. Tiles of sky alone are left out.
3. Patches all over each overlap are matched to a part of a pixel, and every tile's place and turn solved for together.
4. What the patches still differ by (the air's distortion, frozen into each stack) is shared half and half between the two tiles, so that seams meet.
5. Each tile gets one brightness factor. Brightness is blended widely, detail over a narrow seam.
6. Colours are balanced and the picture is put in the sky's view by quarter turns.

`moon-process.sh` uses it by default since 2026-12-19, after the operator compared the pictures; `--stitcher hugin` still runs Hugin, and `--reference` uses it. `moon_finish.py` does the rest as before.

## Evidence (2026-12-19)

Both stitchers were given the same Rust stacks, and their mosaics scored against maptool's renders (`moon_quality.py`; agreement is at 5.6–4.6 px).

| Run | Off by (median px), Hugin | Rust | Agreement, Hugin | Rust |
|---|---|---|---|---|
| 12-15 20:04 | 1.03 | 1.05 | 0.61 | 0.63 |
| 12-15 20:07 | 0.70 | 0.71 | 0.54 | 0.52 |
| 12-16 20:09 | 0.91 | 0.88 | 0.67 | 0.66 |
| 12-16 20:22 | 0.92 | 0.90 | 0.77 | 0.78 |
| 12-16 20:30 | 0.82 | 0.83 | 0.76 | 0.76 |
| 12-17 17:09 | 0.98 | 0.89 | 0.26 | 0.27 |
| 12-17 17:14 | 0.88 | 0.89 | 0.46 | 0.48 |
| 12-17 17:22 | 0.81 | 0.84 | 0.47 | 0.49 |

- The two are level. These figures are dominated by the stacks and the render, so they can't show a small difference in stitching.
- **Seams:** patches in the overlaps lie 0.17–0.51 px apart (median) with rigid tiles, 0.07–0.16 px after sharing. The latter is measured on the patches the sharing was fitted to.
- **Synthetic session:** 100% of detailed blocks match the truth (worst 0.94), against 95–96% (worst 0.80) for Hugin on the same stacks.
- **Speed:** 1–2 s for a December mosaic; up to 9 s for 63 tiles.
- **November runs**, with their old stacks, as a harder test: on 2026-11-23 19:17 79 of 80 matched pairs agree and 43 tiles are placed by them. Hugin's route placed 17 of them on quick stacks of the same capture.

## Costs and open points

- **Brightness across a mosaic can drift**, since one factor per tile is chained from tile to tile. On 2026-12-18 the two mosaics, six minutes apart, differ by up to 14% at the right-hand limb (26% with Hugin). The factors for the 23:25 run span ×0.92–1.20. Vignetting isn't corrected, and is the likely cause but not shown to be.
- **Badly covered sessions still come out badly.** 2026-11-20 (5 tiles placed by matches) is a jumble, and 2026-11-19 has a gap through the middle. `moon_process.py --reference` can place such tiles from another picture, and needs Hugin. The operator wants that in the Rust stitcher too, as a desktop tool for post-processing: the reference could be a map rendered for the capture's time. It is no part of the field workflow or the app.
- Still to port: finishing (zenith up, glow trim, levels, JPEG), the report, and figures from the capture itself for the field.
