# ADR 0027: Placing a mosaic on the Moon by its craters

**Status:** Accepted. Follows [ADR 0025](0025-moon-finisher.md).

## Decision

Every mosaic gets its lunar coordinates by itself, with no map and no other picture (`scripts/moon_place.py`):

1. The ephemeris gives the libration, the Sun's place and the Moon's distance.
2. The limb's circle gives the centre and size, and the bright limb the turn, to a degree or two.
3. The rims of up to 745 named craters (`moon_craters.json`, from the IAU Gazetteer) are drawn where that puts them, in perspective. One turn and shift puts them all on the picture's sharpest edges. Then each crater finds its own best place, and one turn, size and shift is fitted to those.

With too few craters for a fit of each, the first step of 3 stands if two halves of the craters agree on the turn. Otherwise there are no coordinates, rather than wrong ones. `moon_composite.py` still matches such a picture to others, and still refines mosaics on a map render where the map tool is installed. Neither is needed.

The result goes into `processing/finish.json` and into the JPEG as XMP. The fields are a contract, kept in lunar-observer's `docs/moon-coordinates.md`.

The libration, distance and zenith are calculated from the real site, so these records and JPEGs are private. lunar-observer recalculates them when it publishes.

## Evidence

Against the map's placement, on 16 complete mosaics of 40% to 99% lit, at a radius of 1600 px:

| | Centre | Size | Turn |
|---|---|---|---|
| Limb and bright limb | up to 5.3 px | within 0.22% | up to 1.5° off |
| Craters | up to 1.8 px | within 0.05% | within 0.03° |

It takes about 3 seconds a mosaic; the map took about 40.

**Crescents**, on map renders blurred and given noise, with the first guess 1.5° off:

| Lit | Mosaic (radius 1600 px) | Small picture (320 px) |
|---|---|---|
| 1% to 3.5% | not placed | not placed |
| 5% | all together, 0.1° | not placed |
| 8% to 10% | each crater, 1.5 px, 0.02° | not placed |
| 13% to 17% | each crater, 2 px, 0.01° | all together, 3 to 4 px, 0.1° |

Real DWARF pictures (320 px) at 14% and 21% lit were placed, and agree with the chain of crater matches to 0.03°. No real crescent mosaic exists yet; a low crescent's blur will be worse than the renders'.

## Why

- A circle fits the limb well enough. The Moon is round to about 0.1%, and the air flattens it by 0.1% at 30° altitude. An ellipse fitted to part of a limb would be looser.
- One reference picture has one lighting and libration. A table of places can be drawn for any night.

## Limits

- 2026-11-19 21:23 is two groups of tiles, stitched 0.6° askew of each other, and its limb comes out up to 28% small. Its craters alone don't place it. `moon_composite.py` tries where the map confirmed it before, then each match to another picture, until the map confirms one, and leaves out the misplaced group. A group is checked against a full mosaic where one shows it; a DWARF picture is too coarse to show it a few pixels out.
- The Rust port waits for the processing in the app, which will need the libration from its ephemeris.
