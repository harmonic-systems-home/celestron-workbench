# ADR 0028: Stacking and stitching in the app, beside the capture

**Status:** Proposed. Follows [ADR 0026](0026-sharpness-in-the-field.md).

## Decision

Moon Mosaic stacks each tile as soon as its video is on disk, and stitches and finishes the mosaic once the capture ends (`FieldProcessor`). The scope is free to move from the end of the capture; the stacking carries on, connected or not.

- **Separate programs.** The app runs the Rust stacker, stitcher and finisher, built into it, one at a time. One that crashes can't take the capture down with it.
- **The camera first.** They run at utility priority. Background priority is no use: macOS all but stops it.
- **Memory.** A capture holds up to about 2.7 GB of video and the stacker 2.8 GB. With less than 16 GB, stacking waits for the capture to end. It also waits while the Mac is hot.
- **The videos are only read.** Results go into `field/` in the run's folder, with `processing.txt` giving each tile's time. The desktop's processing is unchanged and doesn't use them.
- **No lunar coordinates yet:** the crater placement is still Python (ADR 0027).

## Evidence

One tile (365 frames of 1920×1080) on the field laptop, an M4 MacBook Air with 16 GB: 8.5 s alone, 8.6 s beside a stand-in for the camera (90 frames a second, 1 of 3,600 late). A capture brings a tile about every 16 s. Five tiles in a row stayed at 8.5 to 9.5 s.

The stand-in can't show USB trouble: compare `captured` in `session.ndjson` with a capture before this (about 912 frames in 10 s).
