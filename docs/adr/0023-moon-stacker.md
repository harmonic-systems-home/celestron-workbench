# ADR 0023: Our own stacker for the Moon mosaics

**Status:** Accepted. Extends [ADR 0019](0019-moon-mosaic-app.md), whose desktop processing it would replace step by step.

## Context

The mosaics are stacked by Planetary System Stacker (PSS) and stitched by Hugin. Both are GPL command-line tools that are awkward to install (a Python environment built from source; an unsigned Intel-only bundle), so neither can go in a Mac App Store app, and neither runs on the field laptop. The operator wants a free app others can install, and the finished mosaic, with figures for its sharpness and accuracy, while still at the telescope and able to try again.

## Decision

`rust/crates/moon-stack` stacks one tile's SER video into a 16-bit TIFF. It is written from textbook methods, not from PSS's source, and uses only permissively licensed crates.

1. Each frame becomes a half-size, band-passed luminance.
2. Frames are aligned whole, to the sharpest, then to the mean of the sharpest.
3. On a grid (every 32 px), each frame's remaining local shift is solved for (Lucas-Kanade), held towards zero where there is little to see.
4. Round each grid point the sharpest frames *there* are averaged, in colour, blending from point to point.

The tile keeps the frame's full size; PSS trims it. `moon-process.sh` uses it by default since 2026-12-19, after the operator compared the pictures; `--stacker pss` still runs PSS.

`scripts/moon_quality.py` scores a mosaic against maptool's render of the same view: position, contrast and agreement at each size of detail. It is for design time only. The app won't carry the map software, so what it shows in the field must come from the capture itself (how well tiles agree where they overlap; how well two stacks of alternate frames agree), checked here against the map first.

## Evidence (2026-12-19, on the December 2026 runs)

- **Odd against even frames**, four tiles: the Rust stacks hold PSS's detail at every size (within a few percent, or more) with a better signal-to-noise ratio at 4 px and coarser.
- **Against the map**, whole mosaics: see the table. Agreement is at 4.6–5.6 px, where the stackers differ most.
- **Local shifts matter.** Aligning whole frames only lost 10–40% of the detail at 5.5–8 px. The air moved places about 1.5 px rms apart on these nights. (A test on 2026-11-17's tiles had found almost no gain.)
- **Sharpness varies as much within a frame as between frames**, in patches about 100 px across (November runs, which kept every frame). The app keeps the sharpest 40% of whole frames; that discards 7–43% of each place's own best tenth, but costs only 0.5–2% in sharpness energy, since others nearly as good remain.
- **The share averaged** hardly matters between 10% and 25% of the recorded frames; 5% was worse on the short videos of 2026-12-15.

| Run | Off by (median px), PSS | Rust | Agreement, PSS | Rust |
|---|---|---|---|---|
| 12-15 20:04 | 1.14 | 1.03 | 0.57 | 0.61 |
| 12-15 20:07 | 1.06 | 0.70 | 0.48 | 0.54 |
| 12-16 20:09 | 1.07 | 0.91 | 0.65 | 0.67 |
| 12-16 20:22 | 0.94 | 0.92 | 0.76 | 0.77 |
| 12-16 20:30 | 1.13 | 0.82 | 0.74 | 0.76 |
| 12-17 17:09 | 1.13 | 0.98 | 0.27 | 0.26 |
| 12-17 17:14 | 0.91 | 0.88 | 0.45 | 0.46 |
| 12-17 17:22 | 1.11 | 0.81 | 0.48 | 0.47 |

(The 17:14 row was scored again after `moon_quality.py` learned to allow for a whole turn: that mosaic is 1.4° off the render.) One pixel is about 1.1 km, or 0.6″. The two 2026-12-18 runs have no render; by eye the mosaics match. In the sharpened JPEG of 12-16 20:22 the contrast at 7–9 px goes from 0.36 to 0.97 and the agreement from 0.88 to 0.90, so sharpening brings detail back without making it up; at 9–24 px it overshoots by about 10%.

## Costs and open points

- Untrimmed tiles give enblend limb slivers it refuses or crashes on; `moon_process.py` now leaves out the most covered one in either case. The stitcher of [ADR 0024](0024-moon-stitcher.md) has its own blender.
- The render has errors of its own, so position figures are upper limits.
- Still to port: finishing and the report.
