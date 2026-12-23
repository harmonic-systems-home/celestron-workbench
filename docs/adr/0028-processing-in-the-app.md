# ADR 0028: Stacking and stitching in the app, beside the capture

**Status:** Proposed. Follows [ADR 0026](0026-sharpness-in-the-field.md).

## Decision

Moon Mosaic stacks each tile as soon as its video is on disk, and stitches and finishes the mosaic once the capture ends (`FieldProcessor`). The scope is free to move from the end of the capture; the stacking carries on, connected or not.

- **Separate programs.** The app runs the Rust stacker, stitcher and finisher, built into it, one at a time. One that crashes can't take the capture down with it.
- **The camera first.** They run at utility priority. Background priority is no use: macOS all but stops it.
- **Memory.** A capture holds up to about 2.7 GB of video and the stacker 2.8 GB. With less than 16 GB, stacking waits for the capture to end. It also waits while the Mac is hot.
- **The videos are only read,** unless the operator lets them go (amendment 1). Results go into `field/` in the run's folder, with `processing.txt` giving each tile's time. The desktop's processing is unchanged and doesn't use them.
- **No lunar coordinates yet:** the crater placement is still Python (ADR 0027).

## Evidence

One tile (365 frames of 1920×1080) on the field laptop, an M4 MacBook Air with 16 GB: 8.5 s alone, 8.6 s beside a stand-in for the camera (90 frames a second, 1 of 3,600 late). A capture brings a tile about every 16 s. Five tiles in a row stayed at 8.5 to 9.5 s.

The stand-in can't show USB trouble: compare `captured` in `session.ndjson` with a capture before this (about 912 frames in 10 s).

## Amendment 1 (2026-12-22): videos may go once stacked

A stacked tile is about 5 MB; its video about 700 MB. A whole Moon with the ASI662MC at 10 s a tile needs about 55 GB of video, more than the laptop has beside a second run. Settings → "Videos after stacking":

- **Keep all**: as before.
- **Delete when space runs short**: before each tile, and after each stack, stacked videos are deleted, oldest first, until four tiles' worth and 1 GB are free; only from runs started with a Delete choice.
- **Delete when short, kept runs too**: the same, and then from Keep all runs.
- **Delete once stacked**.

Each run is marked with the choice in force when it starts (`field/videos.txt`); runs without the mark are never touched. A video goes only when its stack (`.tif` and `.json`) is on disk and newer than the video, and it isn't waiting to be stacked; a failed stack keeps it. Each deletion is noted in that run's `processing.txt`. The disk check at Start then counts only the reserve and the stacks, against the free space plus what may go.

What is lost: stacking again with a better stacker, and frame-level studies. The mosaic can still be stitched and finished again at home from `field/stacked/`; `moon_finish.py` treats such a run as a capture.

## Amendment 2 (2026-12-22): every shot of a tile is kept

A tile shot again used to reuse its video's name: the new video replaced the first, and the field processing dropped the first one's stack. On 2026-12-22 the redo of a tile at the limb caught only sky, and the good first shot was lost, leaving a notch in the mosaic (gaps earlier in the year had the same cause).

- **A name for each shot:** `tile-49-r06-c05.ser`, then `tile-49-r06-c05-2.ser`, and so on (`MosaicSession.videoName`); a name is taken while its video or its stack exists.
- **Every stack is kept.** Shooting a tile again no longer stops or drops the stacking of an earlier shot. A tile is left out of the stitch only when no shot of it could be stacked.
- **The stitcher chooses** (`session::choose`): the latest shot, unless an earlier one has clearly more Moon (under 90% of its alignment places, from the stack's `.json`), or the later one has no stack. `stitch.json` lists the choices (`shots_chosen`). `moon_process.py` does the same at home, and stacks from the laptop's stack where the video was deleted.
- **The preview** keeps showing the earlier shot when the new one is less than half as sharp.
- **Every mosaic of a run is kept** too: the stitch after a redo writes `Moon_<run>-2.tif` (and `.jpg`, `stitch-2.json`, `placement-2.csv`, `finish-2.json`, `coverage-2.png`), never over the one before. The app shows the newest.
