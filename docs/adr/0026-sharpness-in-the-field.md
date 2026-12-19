# ADR 0026: A sharpness figure from the capture itself

**Status:** Accepted. Follows [ADR 0023](0023-moon-stacker.md).

## Context

At the telescope the operator wants to know whether to capture again. `moon_quality.py` says how sharp a mosaic is, but needs the map software, which is for design time only.

## Decision

The stacker averages each tile's chosen frames in two halves, dealt out in turn. The picture is their sum. Over sunlit places, away from the limb, it compares the halves at ten sizes of detail (`moon-stack/src/detail.rs`). What both halves show is the Moon, with the air's blur; what one shows alone is noise. The sums go in a small JSON file beside the stacked tile, and the stitcher adds them up into two figures:

- **Sharpness:** how wide a point of light is spread, in arcseconds. It is read from how fast the shared detail weakens towards the fine. Lower is sharper.
- **Detail clear of noise:** the size at which the halves agree by half.

## Evidence (2026-12-19)

The spread, in pixels, against the same thing measured from maptool's renders:

| Run | Against the map | From the capture | Detail clear of noise |
|---|---|---|---|
| 12-15 20:04 | 4.8 | 4.7 | 2.9″ |
| 12-15 20:07 | 5.0 | 4.9 | 3.1″ |
| 12-16 20:09 | 4.5 | 4.6 | 2.1″ |
| 12-16 20:22 | 4.1 | 4.3 | 2.0″ |
| 12-16 20:30 | 4.2 | 4.3 | 2.0″ |
| 12-17 17:09 | 5.4 | 4.9 | 2.5″ |
| 12-17 17:14 | 4.9 | 4.7 | 2.2″ |
| 12-17 17:22 | 4.8 | 4.7 | 2.3″ |
| 12-18 23:19 | no render | 5.2 | 2.9″ |
| 12-18 23:25 | no render | 5.2 | 3.0″ |

The correlation is 0.96. One pixel is 0.6″. These stacks averaged a quarter of the saved frames; `moon-process.sh` averages a quarter of the recorded ones, which on three runs tried gave a spread 0.1 px wider and 0.1–0.2″ finer detail clear of noise.

## Limits

- **One constant was set from these same eight runs:** how the Moon's own detail weakens with size. It centres the figures; the correlation doesn't depend on it. New nights are the real test.
- The figure understates differences: the worst run by the map (5.4) reads 4.9.
- It compares captures of one night best. Another phase shows other detail, which the constant ignores.
- **The halves' agreement isn't accuracy.** On 12-17 17:09 they agree by 0.81 at 4.6–5.6 px, where the map agrees by 0.27. Both halves share the air's blur, the alignment's mistakes and the sensor's fixed pattern. That is why the two figures are shown apart.
- The stitcher gives no figure unless every tile of Moon has its file, so Hugin, PSS and older stacks have none.
