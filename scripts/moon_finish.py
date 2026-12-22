#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy>=1.26", "tifffile>=2024.1", "imagecodecs>=2024.1", "pillow>=10",
#                 "matplotlib>=3.8", "astropy>=6.0", "scipy>=1.11"]
# ///
"""Finishes Moon Mosaic run folders: the layout, a JPEG, a report and the run log.

    moon_finish.py <run folder or data folder>... [--no-log]

A data folder means every run folder in it (named by local time, as
2026-11-25_20-41). For each run:

1. A run with no tiles is renamed "<name> (no capture)" and left at that.
2. The capture (tile SERs, session.ndjson, log.txt, run-record.json, the app's preview*.png) moves
   into captures/; processing/ keeps the stitch's work files. At the top:
   Moon_<name>.tif (from moon_process.py), Moon_<name>.jpg and report.pdf.
3. report.pdf: what was captured (version, camera, exposure, the Moon's
   phase and height, the plan and which tiles came), how the stitch went
   (processing/stitch.json and placement.csv), and the run log's
   conditions and issues for the run.
4. The run log, "Run log.json" in the data folder, gets this run's facts.
   What a person adds there (conditions, issues and the version that fixed
   them) is kept; "Run log.md" and "Run log.pdf" are made from it.

The site comes from config/site.local.toml (git-ignored) and is used only to
work out the Moon's height; it is never written out.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
RUN = re.compile(r"^(\d{4}-\d\d-\d\d_\d\d-\d\d(?:-\d\d)?)(-simulated)?( \(no capture\))?$")
CAPTURE_FILES = ("session.ndjson", "log.txt", "run-record.json")
NO_CAPTURE = " (no capture)"


def utc(s: str) -> dt.datetime:
    """A time from the app's records (UTC, with or without a Z)."""
    s = s.rstrip("Z")
    return dt.datetime.fromisoformat(s).replace(tzinfo=dt.timezone.utc)


def local(t: dt.datetime | None, fmt: str = "%Y-%m-%d %H:%M") -> str:
    return t.astimezone().strftime(fmt) if t else "?"


# ---- reading a run ----------------------------------------------------------


def read_run(folder: Path) -> dict:
    """The facts of a run from its capture files."""
    raw = folder / "captures" if (folder / "captures").is_dir() else folder
    run: dict = {"folder": folder.name, "simulated": "-simulated" in folder.name}
    plan, tiles = None, {}
    # With the camera's scale and turn put right, if moon_process.py had to.
    log = next((p for p in (folder / "processing" / "session.ndjson", raw / "session.ndjson") if p.exists()), None)
    if log:
        for line in open(log):
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if r.get("type") == "plan":
                plan, tiles = r, {}
            elif r.get("type") == "tile":
                if r["id"] in tiles and r.get("state") == "done":
                    run.setdefault("_redone", set()).add(r["id"])
                tiles[r["id"]] = r
    done = [t for t in tiles.values() if t.get("state") == "done"]
    run["tiles_captured"] = len(done)
    run["sers"] = len(list(raw.glob("tile-*.ser")))
    run["stacked_on_laptop"] = stacked_tiles(folder)
    if plan:
        run["tiles_planned"] = len(plan["tiles"])
        run["camera"] = plan.get("camera")
        run["arcsec_per_pixel"] = plan["calibration"]["arcsecPerPixel"]
        run["frame"] = [plan["frameWidth"], plan["frameHeight"]]
        run["overlap"] = plan.get("overlap")
        run["_plan"] = plan
        run["_tiles"] = tiles
    if done:
        run["first_tile"] = min(utc(t["start"]) for t in done)
        run["last_tile"] = max(utc(t["end"]) for t in done if t.get("end"))
        frames = sorted(t.get("frames", 0) for t in done)
        run["frames_per_tile"] = frames[len(frames) // 2]
        # The app saves only the sharpest share (since 2026-12-02): the
        # camera's rate is of the frames recorded, not of those kept.
        shot = sorted(t.get("captured") or t.get("frames", 0) for t in done)
        run["frames_recorded"] = shot[len(shot) // 2]
        secs = sorted((utc(t["end"]) - utc(t["start"])).total_seconds() for t in done if t.get("end"))
        if secs:
            run["seconds_per_tile"] = secs[len(secs) // 2]
            run["fps"] = run["frames_recorded"] / max(run["seconds_per_tile"], 1e-3)
        run["failed"] = sorted(i for i, t in tiles.items() if t.get("state") == "failed")
        # The connection it came from: the newest setup folder before it.
        first = run["first_tile"].astimezone().strftime("%Y-%m-%d_%H-%M")
        setups = sorted(p.name for p in folder.parent.glob("setup-*") if p.name[6:22] <= first)
        if setups:
            st = dt.datetime.strptime(setups[-1][6:22], "%Y-%m-%d_%H-%M").astimezone()
            run["connected"] = st
            # Where the focus was left, as the app logged it (since 2026-12-21).
            setup_log = folder.parent / setups[-1] / "log.txt"
            if setup_log.exists():
                said = re.findall(r"Focus: sharpness (\d+) .*?best (\d+): (\d+)% of best",
                                  setup_log.read_text(errors="replace"))
                if said:
                    now, best, share = map(int, said[-1])
                    run["focus"] = {"sharpness": now, "best": best, "share_of_best_pct": share}
    rec = {}
    if (raw / "run-record.json").exists():
        rec = json.loads((raw / "run-record.json").read_text())
        run["camera_record"] = rec.get("camera")
        run["mount"] = rec.get("mount")
        run["simulated"] = run["simulated"] or bool(rec.get("simulated"))
    run["version"], run["version_estimated"] = version(rec, raw)
    with_exp = [t for t in done if t.get("exposureUs")]
    if with_exp:  # the tile records say, since 2026-11-26
        run["exposure_ms"], run["gain"] = with_exp[0]["exposureUs"] / 1000, with_exp[0]["gain"]
    elif done:
        run.update(exposure_from_logs(folder.parent, run["first_tile"]))
    if (raw / "log.txt").exists():
        log = (raw / "log.txt").read_text(errors="replace").splitlines()
        run["_log"] = log
        times = [l[:8] for l in log if re.match(r"\d\d:\d\d:\d\d  ", l)]
        day = folder.name[:10]
        if times:
            run["log_start"], run["log_end"] = f"{day} {times[0][:5]}", f"{day} {times[-1][:5]}"
        warn = [l for l in log if re.search(r"warn|fail|error|couldn|can't|stopped|lost|missed", l, re.I)]
        run["_warnings"] = warn
    return run


def exposure_from_logs(data: Path, first: dt.datetime) -> dict:
    """The last Auto-set before the first tile, from the app's launch logs
    (a run's own log can start after it)."""
    day = first.astimezone()
    best = None
    for f in sorted((data / "logs").glob(f"{day:%Y-%m-%d}_*.txt")):
        for line in f.read_text(errors="replace").splitlines():
            m = re.match(r"(\d\d:\d\d:\d\d)  Auto-set: ([\d.]+) ms at gain (\d+)", line)
            if m and m[1] <= f"{day:%H:%M:%S}":
                best = {"exposure_ms": float(m[2]), "gain": int(m[3])}
    return best or {}


def version(rec: dict, raw: Path) -> tuple[str, bool]:
    """The commit the app was built from: the run record says since
    2026-11-26; before that, the newest app commit before its build date."""
    if rec.get("version"):
        return rec["version"], False
    when = rec.get("build")
    estimated = False
    if not when:
        # No record: the commit before the log's first line, a guess.
        stamp = raw.parent.name if raw.name == "captures" else raw.name
        m = RUN.match(stamp)
        if not m:
            return "?", True
        when = dt.datetime.strptime(m[1][:16], "%Y-%m-%d_%H-%M").astimezone().isoformat()
        estimated = True
    out = subprocess.run(
        ["git", "-C", str(REPO), "log", "-1", f"--before={when}", "--format=%h", "--",
         "macos/MoonMosaic"], capture_output=True, text=True).stdout.strip()
    return out or "?", estimated


def commit_line(h: str) -> str:
    h = h.removesuffix("-modified")
    return subprocess.run(
        ["git", "-C", str(REPO), "log", "-1", "--format=%h %ad %s", "--date=format-local:%Y-%m-%d %H:%M", h],
        capture_output=True, text=True).stdout.strip()


def _moon_sun(t: dt.datetime):
    """The site, the time, and the Moon and Sun from there at t (astropy),
    or None without a site."""
    site = REPO / "config" / "site.local.toml"
    if not site.exists():
        return None
    s = tomllib.loads(site.read_text())
    import warnings

    from astropy import units as u
    from astropy.coordinates import EarthLocation, get_body, get_sun
    from astropy.time import Time
    from astropy.utils import iers

    iers.conf.auto_download = False
    # The bundled Earth-rotation table's predictions run out a month or so
    # after astropy's release, and astropy then refuses (2026-12-15: no
    # report). A second of UT1 moves the Moon a fraction of an arcsecond;
    # the report gives degrees.
    iers.conf.auto_max_age = None
    warnings.filterwarnings("ignore")
    loc = EarthLocation(lat=s["latitude"] * u.deg, lon=s["longitude"] * u.deg)
    tt = Time(t)
    return loc, tt, get_body("moon", tt, loc), get_sun(tt)


def bright_limb(t: dt.datetime) -> dict | None:
    """Where the Moon's bright limb points at t, as seen with altitude up:
    degrees clockwise from up, and the phase angle (0 full, 180 new). The
    bright limb's position angle from north, less the parallactic angle
    (the turn between north and up)."""
    ms = _moon_sun(t)
    if not ms:
        return None
    loc, tt, m, sun = ms
    a, d, sa, sd = m.ra.rad, m.dec.rad, sun.ra.rad, sun.dec.rad
    chi = math.atan2(math.cos(sd) * math.sin(sa - a),
                     math.sin(sd) * math.cos(d) - math.cos(sd) * math.sin(d) * math.cos(sa - a))
    h = tt.sidereal_time("apparent", longitude=loc.lon).rad - a
    lat = loc.lat.rad
    q = math.atan2(math.sin(h), math.tan(lat) * math.cos(d) - math.sin(d) * math.cos(h))
    elong = sun.separation(m).rad
    phase = math.atan2(sun.distance.au * math.sin(elong), m.distance.au - sun.distance.au * math.cos(elong))
    return {"clockwise_from_up": math.degrees(q - chi) % 360, "phase_angle": math.degrees(phase)}


def moon(t: dt.datetime) -> dict | None:
    """The Moon's height, phase and lit share at the site at t."""
    ms = _moon_sun(t)
    if not ms:
        return None
    from astropy.coordinates import AltAz

    loc, tt, m, sun = ms
    aa = m.transform_to(AltAz(obstime=tt, location=loc))
    alt = aa.alt.deg
    elong = sun.separation(m).rad
    phase_angle = math.atan2(sun.distance.au * math.sin(elong), m.distance.au - sun.distance.au * math.cos(elong))
    lit = (1 + math.cos(phase_angle)) / 2
    # Waxing while the Moon is east of the Sun.
    waxing = ((m.ra.deg - sun.ra.deg) % 360) < 180
    if lit > 0.97:
        name = "full"
    elif lit < 0.03:
        name = "new"
    elif abs(lit - 0.5) < 0.04:
        name = "first quarter" if waxing else "last quarter"
    else:
        name = ("waxing " if waxing else "waning ") + ("gibbous" if lit > 0.5 else "crescent")
    age = ((t - dt.datetime(2000, 1, 6, 18, 14, tzinfo=dt.timezone.utc)).total_seconds() / 86400) % 29.530589
    return {"altitude_deg": round(alt, 1), "azimuth_deg": round(aa.az.deg, 1), "lit_percent": round(lit * 100),
            "phase": name, "age_days": round(age, 1), "diameter_deg": round(2 * math.degrees(math.asin(1737.4 / m.distance.km)), 4)}


# ---- the folder ---------------------------------------------------------------


def base_name(folder: Path) -> str:
    return folder.name.removesuffix(NO_CAPTURE)


def stacked_tiles(folder: Path) -> int:
    """Tiles stacked on the laptop (field/stacked, maybe under captures/)."""
    return max(len(list((d / "field" / "stacked").glob("tile-*.tif"))) for d in (folder, folder / "captures"))


def tidy(folder: Path) -> Path:
    """Captures into captures/; a run with no tiles renamed. Returns the folder."""
    top_sers = list(folder.glob("tile-*.ser"))
    cap = folder / "captures"
    # Or only the laptop's stacks: the app can delete videos once stacked
    # (2026-12-22).
    has_tiles = top_sers or (cap.is_dir() and any(cap.glob("tile-*.ser"))) or stacked_tiles(folder)
    if not has_tiles:
        if not folder.name.endswith(NO_CAPTURE):
            new = folder.with_name(folder.name + NO_CAPTURE)
            if not new.exists():
                folder.rename(new)
                print(f"{folder.name}: no tiles; renamed \"{new.name}\".")
                return new
        return folder
    moving = top_sers + [folder / f for f in CAPTURE_FILES if (folder / f).exists()] \
        + sorted(folder.glob("preview*.png"))  # the app's end-of-capture preview
    if moving:
        cap.mkdir(exist_ok=True)
        for f in moving:
            dest = cap / f.name
            if dest.exists() and dest.stat().st_size == f.stat().st_size and f.suffix == ".ser":
                f.unlink()  # copied in again from the laptop
            else:
                f.replace(dest)
        print(f"{folder.name}: {len(moving)} capture files moved into captures/.")
    old = folder / "mosaic.tif"
    final = folder / f"Moon_{base_name(folder)}.tif"
    if old.exists() and not final.exists():
        old.rename(final)
    return folder


# The JPEG's tone curve: y = log(1 + k·x) / log(1 + k) on the Moon's range,
# black at the sky, white at the brightest 0.05% of the Moon. The stitch
# leaves the brightest crater at about 60% of full scale and the maria near
# 15%, so the plain JPEG looked dim; k = 3 lifts the maria about 1.8× and
# keeps the highlights, close to what Apple Photos' Brilliance 0.96,
# Brightness 0.30, Contrast −0.15 did by hand to the 2026-12-15 crescent.
TONE_K = 3.0
JPEG_QUALITY = 95


# moon_composite.py's maptool companions, "<stem> render.jpg" and
# "<stem> elevation.jpg", sit beside the photos; globs for photos skip them.
COMPANION_SUFFIXES = (" render", " elevation")


def dwarf_photos(folder: Path) -> list[Path]:
    """The DWARF 3 JPEGs in a run folder, not their companions."""
    return sorted(p for p in folder.glob("DWARF_*.jpg") if not p.stem.endswith(COMPANION_SUFFIXES))


def note_finish(folder: Path, **kw) -> None:
    """processing/finish.json: what the finishing steps did to the image,
    for the report. A value of None removes its key."""
    p = folder / "processing" / "finish.json"
    d = json.loads(p.read_text()) if p.exists() else {}
    d.update(kw)
    d = {k: v for k, v in d.items() if v is not None}
    p.parent.mkdir(exist_ok=True)
    p.write_text(json.dumps(d, indent=1) + "\n")


def trim_glow(rgb):
    """The sky past the limb made black, in place: the stitch keeps a band of
    each tile's real sky round the Moon, and where the Moon's glow in it is
    brighter than the sky's level the band showed, ending in a hard edge
    (2026-12-18_23-25: 1 to 2% of the Moon's brightness, 40 px wide). The limb's own
    soft edge stays: full to 4 px past the fitted limb (at a 1640 px radius),
    none from 12 px. Nothing is done, and it says so, when there is no limb
    to fit or when Moon lies past it, which means a tile is misplaced.
    Returns what was done."""
    import numpy as np

    lum = rgb.mean(axis=-1)
    circle = limb_circle(lum, np.ones(lum.shape, bool))
    if circle is None:
        return {"why_not": "no limb found"}
    cx, cy, r = circle
    ys, xs = np.ogrid[:lum.shape[0], :lum.shape[1]]
    past = (np.hypot(xs - cx, ys - cy) - r) * 1640 / r
    stray = (past > 12) & (lum > 0.04 * np.percentile(lum, 99.5))
    if stray.sum() > 50:
        return {"why_not": f"{int(stray.sum())} px of Moon past the fitted limb"}
    rgb *= np.clip((12 - past) / 8, 0, 1)[..., None]
    return {"radius_px": round(r), "full_to_px": 4, "none_from_px": 12}


def flatten_tiff(src: Path) -> None:
    """The mosaic TIFF without its alpha, on a black sky: the sky's level
    (the darkest tenth of the covered pixels, the band of real sky the stitch
    keeps round the Moon) is taken off every pixel, and what no tile covered
    is 0. Apple Photos and Preview showed the transparent area grey
    (2026-12-15); filled with the sky's level instead, the area showed grey
    with a black ring round the Moon (2026-12-16: the stitch's edge feather
    and sharpening dip below the sky's level there). Still 16 bits and
    linear apart from that offset, for editing by hand. A TIFF flattened the
    old way (onto the sky's level) has that level taken off now."""
    import numpy as np
    import tifffile

    fin_path = src.parent / "processing" / "finish.json"
    fin = json.loads(fin_path.read_text()) if fin_path.exists() else {}
    with tifffile.TiffFile(src) as t:
        has_alpha = bool(t.pages[0].extrasamples)
    a = tifffile.imread(src)
    top = 65535.0 if a.dtype == np.uint16 else 255.0
    kind = np.uint16 if top > 255 else np.uint8
    if not has_alpha:
        # Flattened before 2026-12-16: the uncovered area holds the sky's level.
        old = fin.get("flattened_sky")
        if not old or fin.get("sky_subtracted"):
            return
        sky = np.array(old, np.float32)
        rgb = a.astype(np.float32)
        out = (rgb - (sky if rgb.ndim == 3 else sky.mean())).clip(0, top).round().astype(kind)
    else:
        if a.ndim != 3 or a.shape[-1] not in (2, 4):
            return
        a = a.astype(np.float32)
        rgb, alpha = a[..., :-1], a[..., -1:] / top
        covered = alpha[..., 0] > 0.99
        lum = rgb.mean(axis=-1)
        if covered.any():
            dark = covered & (lum <= np.percentile(lum[covered], 10))
            sky = np.median(rgb[dark], axis=0)
        else:
            sky = np.zeros(rgb.shape[-1])
        flat = ((rgb - sky) * alpha).clip(0, top)
        glow = trim_glow(flat)
        if "why_not" in glow:
            print(f"{src.parent.name}: glow past the limb left as it was ({glow['why_not']}).")
        note_finish(src.parent, limb_glow=glow)
        out = flat.round().astype(kind)
        # What the tiles covered, kept beside it: on the black sky an
        # uncovered area and the sky are both 0, and the composite needs to
        # tell the limb from the edge of the coverage.
        from PIL import Image

        Image.fromarray(alpha[..., 0] > 0.5).save(src.parent / "processing" / "coverage.png", optimize=True)
        if out.shape[-1] == 1:
            out = out[..., 0]
    grey = out.ndim == 2
    tifffile.imwrite(src, out, photometric="minisblack" if grey else "rgb", compression="lzw")
    note_finish(src.parent, flattened_sky=[round(float(v)) for v in np.atleast_1d(sky)],
                sky_subtracted=True, bits=16 if top > 255 else 8)
    print(f"{src.parent.name}: {src.name} flattened onto a black sky (its level taken off).")


def lit_direction(lum, covered) -> dict | None:
    """Where the bright limb points in an image, degrees clockwise from up.
    The lit half of the limb always spans 180°, cusp to cusp, whatever the
    phase, and the bright limb's direction is its middle. So: the limb's
    circle from the lit area's sharp edge (the terminator's is soft), then
    the brightness just inside it all the way round, and the middle of the
    lit arc. The cusps are faint but the same on both sides; the maria's
    darkness, which pulls a fit of the whole lit shape, doesn't reach the
    limb's brightness much. None when the lit arc measures under 100° or
    over 200° (near full or new), or the cusps aren't covered."""
    import numpy as np
    from scipy import ndimage as nd

    circle = limb_circle(lum, covered)
    if not circle:
        return None
    k = max(1, round(max(lum.shape) / 1500))
    a = nd.gaussian_filter(lum[::k, ::k].astype(np.float32), 1.0)
    cov = nd.binary_erosion(covered[::k, ::k], iterations=4)
    cx, cy, r = (v / k for v in circle)
    # The brightness just inside the limb, every 0.1°, clockwise from up.
    th = np.radians(np.arange(3600) / 10)
    ring = np.mean([nd.map_coordinates(a, [cy - f * r * np.cos(th), cx + f * r * np.sin(th)], order=1)
                    for f in (0.975, 0.98, 0.985, 0.99)], axis=0)
    inside = nd.map_coordinates(cov.astype(np.float32), [cy - 0.98 * r * np.cos(th), cx + 0.98 * r * np.sin(th)], order=0)
    ring = nd.uniform_filter1d(ring, 15, mode="wrap")
    on = ring > 0.1 * np.percentile(ring, 95)
    if on.all() or not on.any():
        return None
    # The longest run lit, round the circle.
    start = int(np.argmin(on))  # an unlit place to start from
    r_on = np.roll(on, -start)
    runs, run0 = [], None
    for i, v in enumerate(np.append(r_on, False)):
        if v and run0 is None:
            run0 = i
        elif not v and run0 is not None:
            runs.append((run0, i))
            run0 = None
    s0, s1 = max(runs, key=lambda q: q[1] - q[0])
    span = (s1 - s0) / 10
    ends = [(start + s0) % 3600, (start + s1 - 1) % 3600]
    # A crescent's cusps fade (a low Sun there), so its arc measures short;
    # it is still symmetric about the bright limb.
    if not all(inside[e] for e in ends) or not 100 <= span <= 200:
        return None
    mid = ((start + (s0 + s1 - 1) / 2) % 3600) / 10
    return {"clockwise_from_up": mid, "lit_arc_deg": round(span, 1), "radius_px": round(r * k)}


def limb_circle(lum, covered, radius: float | None = None) -> tuple[float, float, float] | None:
    """The Moon's limb as a circle (centre x, y and radius, in pixels): a fit
    to the lit area's sharpest edge, which is the limb (the terminator's
    edge is soft), with outliers left out. Given a radius measured before
    (a partial mosaic's short arcs of limb fit loosely), only circles
    within 4% of it are tried."""
    import numpy as np
    from scipy import ndimage as nd

    k = max(1, round(max(lum.shape) / 1500))
    a = nd.gaussian_filter(lum[::k, ::k].astype(np.float32), 1.0)
    cov = nd.binary_erosion(covered[::k, ::k], iterations=4)
    lit = cov & (a > 0.25 * np.percentile(a[cov], 99.5))
    lit = nd.binary_opening(lit, iterations=2)
    lab, n = nd.label(lit)
    if not n:
        return None
    lit = nd.binary_fill_holes(lab == np.bincount(lab.ravel())[1:].argmax() + 1)
    edge = lit & ~nd.binary_erosion(lit) & nd.binary_erosion(cov, iterations=3)
    g = np.hypot(nd.sobel(a, 0), nd.sobel(a, 1))
    ys, xs = np.nonzero(edge)
    if len(xs) < 50:
        return None
    sharp = g[ys, xs] > np.percentile(g[ys, xs], 50)
    xs, ys = xs[sharp].astype(float), ys[sharp].astype(float)
    rng, best = np.random.default_rng(0), None
    for _ in range(2000):
        i = rng.choice(len(xs), 3, replace=False)
        try:
            cx, cy, c = np.linalg.solve(np.c_[2 * xs[i], 2 * ys[i], np.ones(3)], xs[i] ** 2 + ys[i] ** 2)
        except np.linalg.LinAlgError:
            continue
        r = math.sqrt(max(c + cx * cx + cy * cy, 0))
        if radius and abs(r * k / radius - 1) > 0.04:
            continue
        inl = np.abs(np.hypot(xs - cx, ys - cy) - r) < 1.5
        if best is None or inl.sum() > best.sum():
            best = inl
    if best is None:
        return None
    cx, cy, c = np.linalg.lstsq(np.c_[2 * xs[best], 2 * ys[best], np.ones(best.sum())],
                                xs[best] ** 2 + ys[best] ** 2, rcond=None)[0]
    return cx * k, cy * k, math.sqrt(c + cx * cx + cy * cy) * k


def turn_to_zenith(src: Path, run: dict) -> None:
    """Turns the mosaic so the zenith is up, as the Moon looked in the sky.
    moon_process.py turns it by whole quarter turns from what Orient Camera
    measured; that leaves the remainder (6° to 10° in December 2026), and
    Orient Camera measures against the mount's axes, which lean with the
    tripod. The Moon itself says which way is up: its bright limb points
    where the ephemeris says at the middle of the capture. A Moon near full,
    whose bright limb has no clear direction, is turned by its craters
    instead, once moon_composite.py has matched them (the "selenographic"
    block in finish.json). Once per stitch: a TIFF fresh from the stitch
    still has its alpha; a flattened one is turned only if it never was."""
    import numpy as np
    import tifffile
    from scipy import ndimage as nd

    fin_path = src.parent / "processing" / "finish.json"
    fin = json.loads(fin_path.read_text()) if fin_path.exists() else {}
    with tifffile.TiffFile(src) as t:
        has_alpha = bool(t.pages[0].extrasamples)
    if has_alpha and "selenographic" in fin:
        # A fresh stitch: the coordinates measured on the last one are stale.
        fin.pop("selenographic")
        fin_path.write_text(json.dumps(fin, indent=1) + "\n")
    sel = fin.get("selenographic") or {}
    by_craters = "zenith_up_north_deg" in sel and fin.get("zenith_turn", {}).get("why_not")
    if ("zenith_turn" in fin and not has_alpha and not by_craters) or not run.get("first_tile") \
            or run.get("simulated"):
        return
    mid = run["first_tile"] + (run["last_tile"] - run["first_tile"]) / 2
    sky = bright_limb(mid)
    if not sky:
        return
    img = tifffile.imread(src)
    if img.ndim == 2:
        img = img[..., None]
    top = 65535.0 if img.dtype == np.uint16 else 255.0
    colour = img[..., :-1] if has_alpha else img
    lum = colour.mean(axis=-1)
    covered = img[..., -1] > top / 2 if has_alpha else np.ones(lum.shape, bool)
    seen = lit_direction(lum, covered) if sky["phase_angle"] > 25 else None
    record = {"expected_deg": round(sky["clockwise_from_up"], 1), "phase_angle": round(sky["phase_angle"], 1),
              "at": local(mid, "%Y-%m-%d %H:%M:%S")}
    if seen:
        turn = (sky["clockwise_from_up"] - seen["clockwise_from_up"] + 180) % 360 - 180
        record.update(measured_deg=round(seen["clockwise_from_up"], 1), lit_arc_deg=seen["lit_arc_deg"])
        how = f"bright limb {seen['clockwise_from_up']:.1f}° → {sky['clockwise_from_up']:.1f}°"
    elif "zenith_up_north_deg" in sel:
        # Both counterclockwise from up: lunar north as the craters found it,
        # and where the ephemeris puts it with the zenith up.
        turn = (sel["north_deg"] - sel["zenith_up_north_deg"] + 180) % 360 - 180
        record.update(by="craters (moon_composite.py)", lunar_north_deg=sel["north_deg"],
                      zenith_up_north_deg=sel["zenith_up_north_deg"])
        how = f"lunar north {sel['north_deg']:+.1f}° → {sel['zenith_up_north_deg']:+.1f}° by its craters"
    else:
        note_finish(src.parent, zenith_turn={**record, "turned_deg": 0,
                                             "why_not": "no clear lit arc, cusp to cusp"})
        print(f"{src.parent.name}: left as stitched (couldn't find the bright limb's direction).")
        return
    record.update(turned_deg=round(turn, 1))
    if abs(turn) >= 0.3:
        # scipy turns counterclockwise as displayed for a positive angle.
        planes = [nd.rotate(img[..., c].astype(np.float32), -turn, reshape=True,
                            order=1 if has_alpha and c == img.shape[-1] - 1 else 3, mode="constant", cval=0)
                  for c in range(img.shape[-1])]
        out = np.stack(planes, axis=-1)
        reach = nd.rotate(np.ones(lum.shape, np.float32), -turn, reshape=True, order=1) > 0.5
        if has_alpha:
            reach &= out[..., -1] > 0
        rows, cols = np.nonzero(reach.any(axis=1))[0], np.nonzero(reach.any(axis=0))[0]
        out = out[rows[0]:rows[-1] + 1, cols[0]:cols[-1] + 1]
        cov_path = src.parent / "processing" / "coverage.png"
        if not has_alpha and cov_path.exists():  # what the tiles cover turns with it
            from PIL import Image

            cov = np.asarray(Image.open(cov_path).convert("L")) > 0
            if cov.shape == lum.shape:
                cov = nd.rotate(cov.astype(np.float32), -turn, reshape=True, order=1) > 0.5
                Image.fromarray(cov[rows[0]:rows[-1] + 1, cols[0]:cols[-1] + 1]).save(cov_path, optimize=True)
        out = out.clip(0, top).round().astype(img.dtype)
        grey = out.shape[-1] - (1 if has_alpha else 0) == 1
        extras = ["unassalpha"] if has_alpha else None
        tifffile.imwrite(src, out if out.shape[-1] > 1 else out[..., 0],
                         photometric="minisblack" if grey else "rgb", extrasamples=extras, compression="lzw")
        note_finish(src.parent, selenographic=None)  # measured on the picture before it was turned
    note_finish(src.parent, zenith_turn=record)
    print(f"{src.parent.name}: turned {abs(turn):.1f}° {'clockwise' if turn > 0 else 'counterclockwise'} "
          f"to put the zenith up ({how}).")


RUST_FINISHER = REPO / "rust" / "target" / "release" / "cwb-moon-finish"


def rust_finish(src: Path, run: dict) -> None:
    """A fresh stitch turned, put on a black sky and made into a JPEG by this
    project's own finisher (rust/crates/moon-finish, ADR 0025). It is told
    where the bright limb should point; a TIFF without alpha is finished
    already, and left to the steps here."""
    import tifffile

    with tifffile.TiffFile(src) as t:
        if not t.pages[0].extrasamples:
            return
    work = src.parent / "processing"
    work.mkdir(exist_ok=True)
    cmd = [RUST_FINISHER, src, "--record", work / "finish.json", "--coverage", work / "coverage.png"]
    sky = None
    if run.get("first_tile") and not run.get("simulated"):
        mid = run["first_tile"] + (run["last_tile"] - run["first_tile"]) / 2
        sky = bright_limb(mid)
    if sky:
        cmd += ["--bright-limb", f"{sky['clockwise_from_up']:.3f}", "--phase-angle", f"{sky['phase_angle']:.3f}"]
    subprocess.run([str(c) for c in cmd], check=True)
    if sky:
        turn = json.loads((work / "finish.json").read_text())["zenith_turn"]
        note_finish(src.parent, zenith_turn={**turn, "at": local(mid, "%Y-%m-%d %H:%M:%S")})


SHARPEN_SIGMA = 1.5
SHARPEN_NOISE = 0.008  # of the Moon's typical brightness: 2026-12-17's comparison
SHARPEN_MAX = 8.0


def flat_noise(img, lit) -> float:
    """The noise in the Moon's smoothest lit places (the quietest 5%): a
    robust spread of the fine residual there."""
    import numpy as np
    from scipy import ndimage as nd

    hp = img - nd.uniform_filter(img, 5)
    loc = nd.uniform_filter(np.abs(hp), 21)
    q = lit & (loc <= np.percentile(loc[lit], 5))
    return float(1.4826 * np.median(np.abs(hp[q] - np.median(hp[q]))))


def sharpen(lum):
    """An unsharp mask (Gaussian σ 1.5 px) as strong as the stack's noise
    allows: the amount that brings the noise in the smoothest lit places to
    0.8% of the Moon's typical brightness, at most ×8. On 2026-12-16's
    stacks that was ×6; ×10 (1.2%) made the maria grainy and rang at the
    limb. Returns the image and what was done."""
    import numpy as np
    from scipy import ndimage as nd

    lit = lum > 0.3 * np.percentile(lum, 99)
    level = float(np.median(lum[lit]))
    blur = nd.gaussian_filter(lum, SHARPEN_SIGMA)
    before = flat_noise(lum, lit)
    lo, hi = 0.0, SHARPEN_MAX
    if flat_noise(lum + hi * (lum - blur), lit) <= SHARPEN_NOISE * level:
        lo = hi
    else:
        for _ in range(20):
            k = (lo + hi) / 2
            lo, hi = (k, hi) if flat_noise(lum + k * (lum - blur), lit) <= SHARPEN_NOISE * level else (lo, k)
    out = lum + lo * (lum - blur)
    return out, {"sigma_px": SHARPEN_SIGMA, "amount": round(lo, 2),
                 "noise_before_pct": round(100 * before / level, 2),
                 "noise_after_pct": round(100 * flat_noise(out, lit) / level, 2)}


def coordinates(src: Path, run: dict) -> None:
    """Where the Moon lies in a fresh mosaic, from the rims of known craters
    (moon_place.py): "selenographic" in finish.json. A Moon near full, which
    its bright limb couldn't turn, is turned by them and measured again."""
    fin_path = src.parent / "processing" / "finish.json"

    def record() -> dict:
        return json.loads(fin_path.read_text()) if fin_path.exists() else {}

    if "selenographic" in record() or run.get("simulated"):
        return
    import moon_composite as mc

    for _ in range(2):
        d = mc.place_run(src, run)
        if not d:
            print(f"{src.parent.name}: no coordinates (its craters couldn't be placed).")
            return
        note_finish(src.parent, selenographic=d)
        if not record().get("zenith_turn", {}).get("why_not"):
            return
        turn_to_zenith(src, run)
        if "selenographic" in record():
            return  # it was up already


def capture_details(folder: Path, run: dict, equipment: dict) -> dict:
    """How the mosaic was captured, for its JPEG and finish.json's "capture":
    only what is known. Where tiles can differ, [lowest, highest]."""
    sj = folder / "processing" / "stitch.json"
    stitch = json.loads(sj.read_text()) if sj.exists() else {}
    done = [t for t in run.get("_tiles", {}).values() if t.get("state") == "done"]

    def span(values) -> list | None:
        return [min(values), max(values)] if values and None not in values else None

    def same(v) -> list | None:
        return None if v is None else [v, v]

    scope = equipment.get("telescope", {})
    exposure = span([t.get("exposureUs") for t in done])
    stacked = stitch.get("frames_stacked") or []
    d = {
        "camera": run.get("camera"), "telescope": scope.get("name"), "aperture_mm": scope.get("aperture_mm"),
        "focal_length_mm": scope.get("focal_length_mm"),
        "exposure_ms": [x / 1000 for x in exposure] if exposure else same(run.get("exposure_ms")),
        "gain": span([t.get("gain") for t in done]) or same(run.get("gain")),
        "tiles": stitch.get("tiles_stacked"),
        # Before 2026-12-02 the app saved every frame it recorded.
        "frames_recorded": span([t.get("captured", t.get("frames")) for t in done]),
        "frames_saved": span([t.get("frames") for t in done]),
        # Only when the stacker's own count is there for every tile.
        "frames_stacked": span([s["used"] for s in stacked]) if stacked and len(stacked) == stitch.get("tiles_stacked") else None,
        "stacker": stitch.get("stacker"), "stitcher": stitch.get("stitcher", "Hugin") if stitch else None,
    }
    return {k: v for k, v in d.items() if v is not None}


def say_capture(folder: Path, run: dict, equipment: dict, jpeg: Path | None) -> None:
    if run.get("simulated") or not run.get("_tiles"):
        return
    import moon_xmp

    d = capture_details(folder, run, equipment)
    note_finish(folder, capture=d)
    if jpeg:
        try:
            moon_xmp.embed(jpeg, capture=d)
            moon_xmp.embed_exif(jpeg, d)
        except ValueError as e:
            print(f"Capture details not put in the JPEG: {e}")


def put_in_jpeg(jpeg: Path, fin: dict) -> None:
    if d := fin.get("selenographic"):
        import moon_composite as mc

        if "format" in d:
            mc.embed(jpeg, d)


def make_jpeg(folder: Path, run: dict | None = None, finisher: str = "python") -> Path | None:
    """Moon_<name>.jpg beside the TIFF (or the hand-made PNG): greyscale,
    stretched by TONE_K, quality 95. No Orientation tag (2026-11-18: one
    made viewers turn it). The colour camera adds only noise in colour, so
    it is luminance alone."""
    src = folder / f"Moon_{base_name(folder)}.tif"
    if not src.exists():
        pngs = sorted(folder.glob("Moon_*.png"), key=lambda p: p.stat().st_mtime)
        if not pngs:
            return None
        src = pngs[-1]
    out = src.with_suffix(".jpg")
    if src.suffix == ".tif":
        if finisher == "rust":
            rust_finish(src, run or {})
        turn_to_zenith(src, run or {})
        flatten_tiff(src)
        coordinates(src, run or {})
    fin_path = folder / "processing" / "finish.json"
    fin = json.loads(fin_path.read_text()) if fin_path.exists() else {}
    current = fin.get("jpeg", {}).get("sharpen") or src.suffix != ".tif"
    if out.exists() and out.stat().st_mtime >= src.stat().st_mtime and current:
        put_in_jpeg(out, fin)
        return out
    import numpy as np
    from PIL import Image

    if src.suffix == ".tif":
        import tifffile

        a = tifffile.imread(src).astype(np.float32)
        if a.ndim == 2:
            a = a[..., None]
        lum = a[..., 0] if a.shape[-1] == 1 else a[..., :3] @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    else:
        lum = np.asarray(Image.open(src).convert("L"), np.float32)
    black = np.percentile(lum, 5)
    lit = lum[lum > black + 0.1 * (lum.max() - black)]
    white = np.percentile(lit, 99.95) if lit.size else lum.max()
    sharpened = None
    if src.suffix == ".tif":  # a hand-made PNG is already finished
        lum, sharpened = sharpen(lum)
    x = np.clip((lum - black) / max(white - black, 1.0), 0, None)
    y = np.log1p(TONE_K * x) / np.log1p(TONE_K)
    Image.fromarray((y.clip(0, 1) * 255 + 0.5).astype(np.uint8), "L").save(out, quality=JPEG_QUALITY)
    top = 65535.0 if lum.max() > 255 else 255.0
    note_finish(folder, jpeg={"black": round(float(black)), "white": round(float(white)), "full_scale": int(top),
                              "tone_k": TONE_K, "quality": JPEG_QUALITY, "greyscale": True,
                              "sharpen": sharpened})
    put_in_jpeg(out, fin)
    print(f"{folder.name}: wrote {out.name}.")
    return out


# ---- the report -----------------------------------------------------------
# The layout of the 2026-11-17 report (processing/scripts/build_report.py
# there): sections of label / value lines, a small picture and the plan on top.

XL, XV = 0.07, 0.34
BLUE = "#1a3c6e"


def report(folder: Path, run: dict, entry: dict, issues: dict, equipment: dict, jpeg: Path | None) -> None:
    """report.pdf: the session, the Moon, the camera, the mosaic, the stitch,
    the image's exposure, and the run log's conditions and issues."""
    out = folder / "report.pdf"
    marker = folder / "processing" / "report-by-moon-finish"
    if out.exists() and not marker.exists():
        return  # made by hand (2026-11-17); left alone
    import textwrap

    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    from matplotlib.backends.backend_pdf import PdfPages

    stitch = {}
    sj = folder / "processing" / "stitch.json"
    if sj.exists():
        stitch = json.loads(sj.read_text())
    fin = {}
    fj = folder / "processing" / "finish.json"
    if fj.exists():
        fin = json.loads(fj.read_text())
    offs = {}
    pc = folder / "processing" / "placement.csv"
    if pc.exists():
        for line in pc.read_text().splitlines()[1:]:
            f = line.split(",")
            offs[int(f[0])] = float(f[5])
    m0, m1 = entry.get("moon_start"), entry.get("moon_end")
    observer = subprocess.run(["git", "-C", str(REPO), "config", "user.name"],
                              capture_output=True, text=True).stdout.strip()
    site = REPO / "config" / "site.local.toml"
    site_name = tomllib.loads(site.read_text()).get("name", "") if site.exists() else ""

    def section(fig, y, title, lines):
        fig.text(XL, y, title, fontsize=12, weight="bold", color=BLUE)
        y -= 0.021
        for a, b in lines:
            for i, wl in enumerate(textwrap.wrap(str(b), 62) or [""]):
                if a and i == 0:
                    fig.text(XL + 0.02, y, a, fontsize=9.3, color="#555")
                fig.text(XV, y, wl, fontsize=9.3, color="#000")
                y -= 0.0172
        return y - 0.009

    def notes(fig, y, title, items):
        fig.text(XL, y, title, fontsize=12, weight="bold", color=BLUE)
        y -= 0.024
        for n in items:
            for i, wl in enumerate(textwrap.wrap(n, 100)):
                fig.text(XL + 0.02, y, ("• " if i == 0 else "   ") + wl, fontsize=9, color="#444")
                y -= 0.0165
            y -= 0.007
            if y < 0.07:
                break
        return y

    def footer(fig):
        proc = subprocess.run(["git", "-C", str(REPO), "log", "-1", "--format=%h", "--", "scripts/moon_process.py"],
                              capture_output=True, text=True).stdout.strip()
        fig.text(XL, 0.028, f"Moon Mosaic {run['version'].split()[0]}{' (estimated)' if run['version_estimated'] else ''}"
                 f" · processing scripts {proc} · report made {dt.date.today()}", fontsize=7.5, color="#999")

    def dur(a, b):
        if not (a and b):
            return "not recorded"
        s = int((b - a).total_seconds())
        return f"{s // 3600}h {s % 3600 // 60}m" if s >= 3600 else f"{s // 60}m {s % 60}s"

    first, last = run.get("first_tile"), run.get("last_tile")
    cam = run.get("camera") or "?"
    plan = run.get("_plan")
    with PdfPages(out) as pdf:
        fig = plt.figure(figsize=(8.5, 11))
        fig.text(XL, 0.955, "Moon Mosaic — Session Report", fontsize=20, weight="bold")
        sub = [m0["phase"].title() if m0 else "", f"{local(first)} local" if first else run["folder"], observer]
        if run.get("simulated"):
            sub.insert(0, "SIMULATED")
        fig.text(XL, 0.930, "  ·  ".join(x for x in sub if x), fontsize=11, color="#333")
        if jpeg:
            from PIL import Image

            im = Image.open(jpeg)
            im.thumbnail((1200, 1200))
            ax = fig.add_axes([0.07, 0.69, 0.27, 0.21])
            # Greyscale, not matplotlib's green-yellow default; and
            # interpolation "none" puts the sharpened JPEG's own pixels in
            # the PDF (otherwise resampled to the figure's 100 dpi, soft).
            ax.imshow(im, cmap="gray", vmin=0, vmax=255, interpolation="none")
            ax.axis("off")
            ax.set_title("final mosaic", fontsize=8.5, color="#555")
        dwarf = dwarf_photos(folder)
        if dwarf:
            ax = fig.add_axes([0.365, 0.69, 0.27, 0.21])
            ax.imshow(moon_crop(dwarf[0]), interpolation="none")
            ax.axis("off")
            ax.set_title(f"DWARF 3 for comparison ({dwarf[0].stem[17:].replace('-', ':')})", fontsize=8.5, color="#555")
        if plan:
            ax = fig.add_axes([0.66, 0.69, 0.27, 0.21])
            draw_plan(ax, plan, run, offs, fin)
            ax.set_title("the plan  (red: not captured)", fontsize=7.5, color="#555")
            if offs:
                plan_dot_key(fig.add_axes([0.70, 0.672, 0.19, 0.008]))
        y = 0.655
        y = section(fig, y, "Session & Site", [
            ("Local start", local(first, "%Y-%m-%d %H:%M:%S") if first else run.get("log_start", "?")),
            ("UTC start", first.strftime("%Y-%m-%dT%H:%M:%SZ") if first else "?"),
            ("Site", site_name or "not set"),
            ("Connected to first tile", dur(run.get("connected"), first)),
            ("Capture", dur(first, last) + (f"  ·  {len(run['_redone'])} tiles redone" if run.get("_redone") else "")),
            ("Conditions", entry.get("conditions") or "not recorded"),
        ])
        if m0:
            y = section(fig, y, "Target", [
                ("Phase / illumination", f"{m0['phase'].title()}  ·  {m0['lit_percent']}%  (age {m0['age_days']} d)"),
                ("Altitude / azimuth", f"{m0['altitude_deg']}°  /  {m0['azimuth_deg']}°"
                 + (f"   →  {m1['altitude_deg']}° at the end" if m1 else "")),
                ("Angular diameter", f"{m0['diameter_deg']}°" + (f"  (radius {plan['moonRadiusPixels']:.0f} px)" if plan else "")),
            ])
        exp = (f"{run['exposure_ms']:g} ms  /  {run['gain']}" if "exposure_ms" in run else "not recorded")
        y = section(fig, y, "Camera & Capture", [
            ("Camera", f"{cam}" + (f"  ·  {run['frame'][0]}×{run['frame'][1]}" if run.get("frame") else "")),
            ("Filter", equipment.get(cam, {}).get("filter", "not recorded")),
            ("Shutter / gain", exp),
            ("Frame rate", f"{run['fps']:.1f} fps  ·  {run['seconds_per_tile']:.0f} s/tile  ·  "
             + (f"{run['frames_recorded']} frames/tile, best {run['frames_per_tile']} kept"
                if run["frames_recorded"] > run["frames_per_tile"] else f"{run['frames_per_tile']} frames/tile")
             if run.get("fps") else "?"),
            *([("Focus", f"{run['focus']['share_of_best_pct']}% of the best sharpness seen when Focused was pressed "
                          f"({run['focus']['sharpness']} of {run['focus']['best']})")] if run.get("focus") else []),
            ("Moon Mosaic", (commit_line(run["version"]) or run["version"]) + (" (estimated)" if run["version_estimated"] else "")),
        ])
        y = section(fig, y, "Telescope & Optics", optics_lines(equipment, cam, run, plan))
        if plan:
            y = section(fig, y, "Mosaic", [
                ("Tiles", f"{plan and len(plan['tiles'])} planned · {run['tiles_captured']} captured"
                 + (f" · {len(run['failed'])} failed ({', '.join(map(str, run['failed']))})" if run.get("failed") else "")),
                ("Overlap", f"{plan['overlap']:.0%}"),
                ("Outcome", entry.get("outcome") or "—"),
            ])
        footer(fig)
        pdf.savefig(fig)
        plt.close(fig)

        fig = plt.figure(figsize=(8.5, 11))
        fig.text(XL, 0.955, "Moon Mosaic — Session Report  (continued)", fontsize=14, weight="bold")
        y = 0.90
        if stitch:
            pl = [("Pipeline", f"1. Stack each tile: {stitch.get('stacker')}"
                   + (f" (quick stack for {len(stitch['quick_stacked'])} with too little to align on)" if stitch.get("quick_stacked") else "")),
                  ("", "2. Place tiles from the images (every overlapping pair)"),
                  ("", "3. Stitch with Hugin (seeded from the log; nearest-feature seams)" if stitch.get("stitcher", "Hugin") == "Hugin"
                   else f"3. Stitch with {stitch['stitcher']} (tiles fitted to each other all over their overlaps)"),
                  ("", "4. Balance colour; turn to the sky's view, altitude up, by quarter turns")]
            if "pairs_matched" in stitch:
                pl.append(("Matches", f"{stitch['pairs_matched']} pairs, {stitch['pairs_agree']} agree; "
                           f"{stitch['tiles_placed_by_images']} tiles placed by them"))
            if "scale_across" in stitch:
                pl.append(("Images vs log", f"×{stitch['scale_across']:.3f} across, ×{stitch['scale_up_down']:.3f} up and down, "
                           f"turned {stitch['turn_deg']:+.2f}°"))
                pl.append(("Log's tile positions", f"off by median {stitch['log_off_median_arcsec']}″, worst "
                           f"{stitch['log_off_worst_arcsec']}″  ·  {stitch['tiles_over_60_arcsec']} over 60″"))
            if stitch.get("control_points"):
                pl.append(("Control points", str(stitch["control_points"])))
            if "overlap_off_median_px" in stitch:
                pl.append(("Overlaps", f"{stitch['overlap_off_median_px']:.2f} px apart (95% within {stitch['overlap_off_p95_px']:.1f}); "
                           f"{stitch['seam_off_median_px']:.2f} px ({stitch['seam_off_p95_px']:.1f}) once shared between tiles"))
            if stitch.get("blur_arcsec"):
                pl.append(("Sharpness", f"a point spreads to {stitch['blur_arcsec']:.1f}″ ({stitch['blur_px']:.1f} px); "
                           f"detail clear of noise to {stitch['clear_detail_arcsec']:.1f}″"))
            if stitch.get("colour_gains"):
                pl.append(("Colour balance", "red ×{:.2f} · green ×{:.2f} · blue ×{:.2f}".format(*stitch["colour_gains"])))
            if stitch.get("orientation"):
                pl.append(("Orientation", stitch["orientation"]))
            y = section(fig, y, "Processing", pl)
        else:
            y = section(fig, y, "Processing", [("Stitch", "not stitched")])
        if fin.get("jpeg") or fin.get("flattened_sky"):
            y = section(fig, y, "Finishing (TIFF and JPEG)", finishing_lines(fin))
        q = exposure_quality(folder)
        if q:
            y = section(fig, y, "Image & Exposure Quality", q)
        if plan and run.get("first_tile"):
            ax = fig.add_axes([XL + 0.02, y - 0.17, 0.5, 0.15])
            done = sorted((t for t in run["_tiles"].values() if t.get("state") == "done"), key=lambda t: t["start"])
            t0 = utc(done[0]["start"])
            ax.plot([(utc(t["start"]) - t0).total_seconds() / 60 for t in done], range(1, len(done) + 1), "o-", ms=2.5, lw=1)
            ax.set_xlabel("minutes from the first tile", fontsize=8)
            ax.set_ylabel("tiles", fontsize=8)
            ax.tick_params(labelsize=7)
            ax.grid(alpha=0.3)
            y -= 0.22
        items = []
        for i in entry.get("issues", []):
            iss = issue(i, issues)
            items.append(f"{iss['title']}  [{status_text(iss)}]")
        if entry.get("notes"):
            items.append(entry["notes"])
        notes(fig, y, "Notes & Known Issues", items or ["None recorded yet: add them to the run log (Run log.json)."])
        footer(fig)
        pdf.savefig(fig)
        plt.close(fig)
    marker.parent.mkdir(exist_ok=True)
    marker.write_text("report.pdf is remade by moon_finish.py\n")
    print(f"{folder.name}: wrote report.pdf.")


def optics_lines(equipment: dict, cam: str, run: dict, plan: dict | None) -> list[tuple[str, str]]:
    """The telescope (from Run log.json's equipment: Moon Mosaic doesn't
    record it) and what Orient Camera measured. The measured scale against
    the camera's pixels gives the working focal length, so a Barlow or
    reducer shows even though nobody logs one."""
    scope = equipment.get("telescope", {})
    lines = []
    if scope:
        lines.append(("Telescope", scope.get("name", "?")))
        if scope.get("aperture_mm"):
            lines.append(("Aperture / focal length", f"{scope['aperture_mm']} mm  /  {scope['focal_length_mm']} mm  ({scope.get('focal_ratio', '')})"))
        if scope.get("mount"):
            lines.append(("Mount", scope["mount"]))
    else:
        lines.append(("Telescope", "not recorded: add \"telescope\" to equipment in Run log.json"))
    if not plan:
        return lines
    c = plan["calibration"]
    s = c["arcsecPerPixel"]
    lines.append(("Image scale", f"{s:.4f} arcsec/px  (Orient Camera)"))
    px = equipment.get(cam, {}).get("pixel_um")
    if px:
        efl = px * 206.265 / s
        native = scope.get("focal_length_mm")
        if native:
            r = efl / native
            what = ("native: no Barlow or reducer" if abs(r - 1) < 0.08
                    else f"×{r:.2f} the native: a {'Barlow' if r > 1 else 'reducer'}?")
            lines.append(("Working focal length", f"{efl:.0f} mm  ({what}; from {px:g} µm pixels)"))
        else:
            lines.append(("Working focal length", f"{efl:.0f} mm  (from {px:g} µm pixels)"))
    if run.get("frame"):
        w, h = run["frame"][:2]
        lines.append(("Field of view", f"{w * s / 60:.1f}′ × {h * s / 60:.1f}′ per frame"))
    lines.append(("Field rotation", f"{c['rotationDeg']:.2f}°  ·  "
                  f"{'mirrored (a star diagonal)' if c['a'] * c['d'] - c['b'] * c['c'] > 0 else 'not mirrored (straight through)'}"))
    return lines


def finishing_lines(fin: dict) -> list[tuple[str, str]]:
    """The report's account of flattening the TIFF and toning the JPEG."""
    import math

    lines = []
    if fin.get("flattened_sky"):
        level = ' / '.join(map(str, fin['flattened_sky']))
        lines.append(("TIFF", f"{fin.get('bits', 16)} bits, linear (no tone change); "
                      + (f"the sky's level ({level}) taken off, so the sky is black and what no tile covered is 0"
                         if fin.get("sky_subtracted") else
                         f"what no tile covered filled with the sky's own level ({level}), not transparent")))
    z = fin.get("zenith_turn")
    if z and z.get("turned_deg"):
        d = z["turned_deg"]
        way = f"turned {abs(d):.1f}° {'clockwise' if d > 0 else 'counterclockwise'}"
        if "measured_deg" in z:
            lines.append(("Zenith up", f"{way}: the bright limb pointed {z['measured_deg']:.1f}° clockwise from up, "
                          f"the ephemeris says {z['expected_deg']:.1f}° at {z['at'][11:16]}"))
        else:
            lines.append(("Zenith up", f"{way}: matched crater by crater to other Moon images, lunar north pointed "
                          f"{z['lunar_north_deg']:+.1f}° from up, the ephemeris says {z['zenith_up_north_deg']:+.1f}° "
                          f"at {z['at'][11:16]} (counterclockwise positive)"))
    elif z:
        lines.append(("Zenith up", f"left as stitched ({z.get('why_not', 'within 0.3°')})"))
    j = fin.get("jpeg")
    if j:
        top, k = j["full_scale"], j["tone_k"]
        lift = math.log1p(k * 0.15) / math.log1p(k) / 0.15
        lines += [
            ("JPEG", f"greyscale (luminance), 8 bits, quality {j['quality']}, toned from the 16-bit TIFF"),
            ("Black point", f"{j['black']} of {top} ({j['black'] / top:.1%}): the sky"),
            ("White point", f"{j['white']} of {top} ({j['white'] / top:.0%}): the brightest 0.05% of the Moon"),
            ("Tone curve", f"y = ln(1 + {k:g}x) / ln(1 + {k:g}); mid-greys at 15% raised ×{lift:.1f}, highlights kept"),
            ("", "Close to Apple Photos' Brilliance 0.96, Brightness 0.30, Contrast −0.15, Black & White"),
        ]
        sh = j.get("sharpen")
        if sh:
            lines.append(("Sharpening", f"unsharp mask, Gaussian σ {sh['sigma_px']:g} px, ×{sh['amount']:g}: noise in the "
                          f"smoothest lit places {sh['noise_before_pct']:.2f}% → {sh['noise_after_pct']:.2f}% of the Moon's "
                          f"brightness (JPEG only; the TIFF is unsharpened)"))
    return lines


def moon_crop(path: Path):
    """A comparison photo cut down to the Moon, square."""
    import numpy as np
    from PIL import Image

    im = Image.open(path).convert("RGB")
    a = np.asarray(im).mean(-1)
    ys, xs = np.nonzero(a > 0.25 * np.percentile(a, 99.9))
    if len(xs) < 100:
        return im
    cx, cy = (xs.min() + xs.max()) / 2, (ys.min() + ys.max()) / 2
    half = max(xs.max() - xs.min(), ys.max() - ys.min()) * 0.56
    return im.crop((int(cx - half), int(cy - half), int(cx + half), int(cy + half)))


DOT_SCALE = 120  # arcsec: the plan's dot colours run from 0 to this


def plan_view(plan: dict, fin: dict):
    """How a plan position (camera pixels from the Moon's centre, y down)
    lands on the final mosaic: the quarter turns and flips of moon_process.py's
    to_sky_view (from the plan's calibration), then moon_finish's turn to put
    the zenith up (finish.json's zenith_turn, clockwise). Without a
    calibration, as planned."""
    import numpy as np

    cal = plan.get("calibration")
    snap = np.eye(2)
    if cal:
        m = np.array([[cal["a"], cal["b"]], [cal["c"], cal["d"]]], float)
        t = np.diag([1.0, -1.0]) @ -np.linalg.inv(m)
        swap = abs(t[0, 1]) > abs(t[0, 0])
        q = np.round(np.sign(t[:, ::-1] if swap else t))
        snap = np.array([[0, q[0, 0]], [q[1, 1], 0]]) if swap else np.diag([q[0, 0], q[1, 1]])
    a = math.radians((fin.get("zenith_turn") or {}).get("turned_deg", 0))
    # Clockwise as displayed, with rows counting down.
    turn = np.array([[math.cos(a), -math.sin(a)], [math.sin(a), math.cos(a)]])
    return turn @ snap


def draw_plan(ax, plan: dict, run: dict, offs: dict, fin: dict | None = None) -> None:
    """The plan's tiles as they lie on the final mosaic (see plan_view)."""
    from matplotlib.patches import Circle, Polygon
    import matplotlib.pyplot as plt
    import numpy as np

    v = plan_view(plan, fin or {})
    w, h = plan["frameWidth"], plan["frameHeight"]
    ax.set_facecolor("black")
    ax.add_patch(Circle((0, 0), plan["moonRadiusPixels"], fc="0.35", ec="0.6", lw=0.8))
    cmap = plt.get_cmap("viridis")
    corners = np.array([[-w / 2, -h / 2], [w / 2, -h / 2], [w / 2, h / 2], [-w / 2, h / 2]])
    for t in plan["tiles"]:
        c = np.array([t["center"]["x"], t["center"]["y"]])
        got = run["_tiles"].get(t["id"], {}).get("state") == "done"
        ax.add_patch(Polygon((c + corners) @ v.T, closed=True, fill=False,
                             ec="#f0a030" if got else "red", lw=0.6 if got else 1.4))
        o = offs.get(t["id"])
        if got and o is not None:
            ax.add_patch(Circle(tuple(v @ c), min(w, h) * 0.12, fc=cmap(min(o / DOT_SCALE, 1)), ec="none"))
    r = plan["moonRadiusPixels"] + max(w, h)
    ax.set_xlim(-r, r)
    ax.set_ylim(r, -r)
    ax.set_aspect("equal")
    ax.set_xticks([])
    ax.set_yticks([])


def plan_dot_key(ax) -> None:
    """The plan's dots: how far the stitch put each tile from where the
    mount's log said it pointed."""
    import matplotlib.pyplot as plt
    import numpy as np

    ax.imshow(np.linspace(0, 1, 256)[None, :], aspect="auto", cmap=plt.get_cmap("viridis"),
              extent=(0, DOT_SCALE, 0, 1))
    ax.set_yticks([])
    ax.set_xticks([0, DOT_SCALE / 2, DOT_SCALE])
    ax.set_xticklabels(["0″", f"{DOT_SCALE // 2}″", f"{DOT_SCALE}″+"], fontsize=6, color="#555")
    ax.tick_params(length=2, pad=1)
    for side in ax.spines.values():
        side.set_linewidth(0.4)
    ax.set_title("dot: the stitch's place for the tile vs the mount's aim", fontsize=6, color="#555", pad=2)


def exposure_quality(folder: Path) -> list[tuple[str, str]]:
    """The stacked tiles' brightest and clipped share, and the mosaic's size."""
    import numpy as np
    import tifffile

    rows = []
    tif = folder / f"Moon_{base_name(folder)}.tif"
    if tif.exists():
        with tifffile.TiffFile(tif) as t:
            shp = t.pages[0].shape
        rows.append(("Mosaic", f"{shp[1]}×{shp[0]} px"))
    # The raw video, not the stacks (PSS stretches them): the middle frame
    # of up to 12 tiles, from the SER (178-byte header, then the frames).
    raw = folder / "captures" if (folder / "captures").is_dir() else folder
    sers = sorted(raw.glob("tile-*.ser"))
    if sers:
        peak, clip, n = 0.0, 0, 0
        for f in sers[:: max(1, len(sers) // 12)]:
            with open(f, "rb") as fh:
                hd = fh.read(178)
                w, h, depth, count = (int.from_bytes(hd[k:k + 4], "little") for k in (26, 30, 34, 38))
                size = w * h * (1 if depth <= 8 else 2)
                fh.seek(178 + size * (count // 2))
                a = np.frombuffer(fh.read(size), np.uint8 if depth <= 8 else np.uint16)
            top = 255 if depth <= 8 else (1 << depth) - 1
            v = a.astype(np.float32) / top
            if v.size == 0:
                continue
            peak = max(peak, float(np.percentile(v, 99.99)))
            clip += int((v >= 0.99).sum())
            n += v.size
        if n:
            pct = 100 * clip / n
            rows.append(("Peak / clipped", f"{peak * top:.0f} of {top} (99.99th percentile, raw frames)  ·  {pct:.3f}% clipped"))
            rows.append(("Recommendation",
                         "Highlights clip: lower the exposure or gain." if pct > 0.05 else
                         "Headroom left: a little more exposure would lift the terminator's shadows." if peak < 0.8 else
                         "Exposure is about right: bright, with almost nothing clipped."))
    return rows


def issue(i, issues: dict) -> dict:
    """A run's issue: an id into the shared list, or written in place."""
    if isinstance(i, str):
        return {"title": i, **issues.get(i, {})}
    return {"title": i.get("title") or i.get("issue", "?"), **i}


def status_text(iss: dict) -> str:
    if iss.get("status") == "fixed":
        return f"fixed in {iss.get('fixed_in') or '?'}"
    if iss.get("status") == "partly":
        return f"partly fixed ({iss.get('fixed_in') or '?'}); {iss.get('notes', '')}".rstrip("; ")
    return "open"


# ---- the run log ----------------------------------------------------------


def update_log(data: Path, run: dict, folder: Path) -> tuple[dict, dict]:
    """Puts the run's facts in "Run log.json", keeping what a person wrote."""
    path = data / "Run log.json"
    log = json.loads(path.read_text()) if path.exists() else {"issues": {}, "runs": {}}
    key = base_name(folder)
    e = log["runs"].setdefault(key, {})
    e["folder"] = folder.name
    e["kind"] = ("simulated" if run.get("simulated") else "capture") \
        if run.get("sers") or run.get("stacked_on_laptop") else "no capture"
    if not e.get("version") or e.get("version") == "?":  # a person's correction is kept
        e["version"] = run["version"]
        e["version_estimated"] = run["version_estimated"]
    run["version"], run["version_estimated"] = e["version"], e.get("version_estimated", False)
    for k in ("camera", "tiles_planned", "tiles_captured", "exposure_ms", "gain", "frames_per_tile", "frames_recorded"):
        if run.get(k) is not None:
            e[k] = run[k]
    if run.get("first_tile"):
        e["started"], e["ended"] = local(run["first_tile"]), local(run["last_tile"])
        if not run.get("simulated"):
            e["moon_start"], e["moon_end"] = moon(run["first_tile"]), moon(run["last_tile"])
    elif run.get("log_start"):
        e["started"], e["ended"] = run["log_start"], run["log_end"]
    sj = folder / "processing" / "stitch.json"
    if sj.exists():
        e["stitch"] = json.loads(sj.read_text())
    for k in ("conditions", "outcome"):
        e.setdefault(k, "")
    e.setdefault("issues", [])
    path.write_text(json.dumps(log, indent=1, ensure_ascii=False) + "\n")
    return e, log["issues"]


def render_log(data: Path) -> None:
    """Run log.md and Run log.pdf from Run log.json."""
    path = data / "Run log.json"
    if not path.exists():
        return
    log = json.loads(path.read_text())
    issues, runs = log["issues"], log["runs"]
    md = ["# Moon Mosaic run log", "",
          f"Made {dt.datetime.now().strftime('%Y-%m-%d %H:%M')} from Run log.json by scripts/moon_finish.py.", ""]
    open_: dict[str, list] = {}
    for k in sorted(runs):
        for i in runs[k].get("issues", []):
            v = issue(i, issues)
            if v.get("status") != "fixed":
                open_.setdefault(v["title"], [v, []])[1].append(k)
    if open_:
        md += ["## Open issues", ""]
        for t, (v, seen) in open_.items():
            md.append(f"- **{t}** ({status_text(v)}). Seen in {', '.join(seen)}.")
        md.append("")
    if log.get("equipment"):
        md += ["## Equipment", ""] + [f"- **{k}:** " + ", ".join(f"{a} {b}" for a, b in v.items())
                                      for k, v in log["equipment"].items()] + [""]
    md += ["## Runs", "", "| Run | Version | Camera | Moon | Tiles | Outcome |", "|---|---|---|---|---|---|"]
    for k in sorted(runs):
        r = runs[k]
        m = r.get("moon_start")
        moon_s = f"{m['lit_percent']}% {m['phase']}, {m['altitude_deg']:.0f}° up" if m else ""
        tiles = f"{r.get('tiles_captured', 0)}/{r['tiles_planned']}" if r.get("tiles_planned") else "—"
        cam = (r.get("camera") or "").replace("ZWO ", "")
        md.append(f"| {k}{' (sim)' if r.get('kind') == 'simulated' else ''} | {r.get('version', '?')}"
                  f"{'*' if r.get('version_estimated') else ''} | {cam} | {moon_s} | {tiles} | {r.get('outcome') or r.get('kind', '')} |")
    md += ["", "\\* version estimated from the time (the run kept no record of its build).", ""]
    for k in sorted(runs):
        r = runs[k]
        md += [f"## {k}", ""]
        line = [f"**{r.get('kind', '')}**"]
        if r.get("started"):
            line.append(f"{r['started']} – {r.get('ended', '')[11:]}")
        md.append(", ".join(line) + ".")
        md.append("")
        cl = commit_line(r.get("version", "")) if r.get("version", "?") != "?" else ""
        md.append(f"- **Moon Mosaic:** {cl or r.get('version', '?')}{' (estimated)' if r.get('version_estimated') else ''}")
        if r.get("camera"):
            exp = f", {r['exposure_ms']:g} ms at gain {r['gain']}" if "exposure_ms" in r else ""
            md.append(f"- **Camera:** {r['camera']}{exp}")
        if r.get("tiles_planned"):
            md.append(f"- **Tiles:** {r.get('tiles_captured', 0)} of {r['tiles_planned']}")
        m0, m1 = r.get("moon_start"), r.get("moon_end")
        if m0:
            md.append(f"- **Moon:** {m0['phase']}, {m0['lit_percent']}% lit, {m0['altitude_deg']:.0f}° up"
                      + (f" to {m1['altitude_deg']:.0f}°" if m1 else ""))
        md.append(f"- **Conditions:** {r.get('conditions') or 'not recorded'}")
        s = r.get("stitch")
        if s and "log_off_median_arcsec" in s:
            md.append(f"- **Stitch:** images vs log ×{s['scale_across']:.3f} across, ×{s['scale_up_down']:.3f} up and down, "
                      f"{s['turn_deg']:+.2f}°; log off by median {s['log_off_median_arcsec']}″, worst {s['log_off_worst_arcsec']}″")
        if r.get("outcome"):
            md.append(f"- **Outcome:** {r['outcome']}")
        if r.get("issues"):
            md.append("- **Issues:**")
            for i in r["issues"]:
                v = issue(i, issues)
                ev = f" ({v['evidence']})" if v.get("evidence") else ""
                md.append(f"    - {v['title']}{ev} — *{status_text(v)}*")
        if r.get("version_note"):
            md.append(f"- **Version note:** {r['version_note']}")
        if r.get("notes"):
            md.append(f"- **Notes:** {r['notes']}")
        md.append("")
    (data / "Run log.md").write_text("\n".join(md))
    css = data / ".run-log.css"
    css.write_text("body{font-family:-apple-system,Helvetica,sans-serif;font-size:10pt;line-height:1.35}"
                   "table{border-collapse:collapse;font-size:8.5pt}td,th{border:1px solid #bbb;padding:2px 5px}"
                   "h2{border-bottom:1px solid #ccc;margin-top:1.4em}@page{size:letter;margin:1.6cm}")
    r = subprocess.run(["pandoc", str(data / "Run log.md"), "-t", "html", "-s", "--embed-resources",
                        "--css", str(css), "--metadata", "pagetitle=Moon Mosaic run log"],
                       capture_output=True, text=True)
    css.unlink()
    if r.returncode:
        print(f"Run log.pdf not made: {r.stderr.strip()[-300:]}")
        return
    # Printed by Chrome, headless (it has the fonts; WeasyPrint's Pango
    # isn't reachable from a uv Python).
    chrome = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
    if not chrome.exists():
        print("Run log.pdf not made: Google Chrome isn't installed (Run log.md is).")
        return
    import tempfile

    with tempfile.TemporaryDirectory() as tmp:
        page = Path(tmp) / "run-log.html"
        page.write_text(r.stdout)
        p = subprocess.run([str(chrome), "--headless=new", "--disable-gpu", "--no-pdf-header-footer",
                            f"--user-data-dir={tmp}/profile", f"--print-to-pdf={data / 'Run log.pdf'}",
                            page.as_uri()], capture_output=True, text=True, timeout=120)
    if p.returncode:
        print(f"Run log.pdf not made: {p.stderr.strip()[-300:]}")


# ---- main -------------------------------------------------------------------


def finish(folder: Path, write_log: bool, finisher: str = "python") -> None:
    folder = tidy(folder)
    run = read_run(folder)
    data = folder.parent
    entry, issues = (update_log(data, run, folder) if write_log else ({}, {}))
    if not run.get("sers"):
        return
    jpeg = make_jpeg(folder, run, finisher)
    path = data / "Run log.json"
    equipment = json.loads(path.read_text()).get("equipment", {}) if path.exists() else {}
    if not write_log and path.exists():
        e = json.loads(path.read_text())
        entry, issues = e["runs"].get(base_name(folder), {}), e.get("issues", {})
        run.setdefault("_moon", None)
    say_capture(folder, run, equipment, jpeg)
    report(folder, run, entry, issues, equipment, jpeg)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("paths", nargs="+", type=Path)
    ap.add_argument("--no-log", action="store_true", help="leave the run log alone")
    ap.add_argument("--finisher", choices=["python", "rust"], default="python",
                    help="who turns, flattens and sharpens a fresh stitch: this script (default), or cwb-moon-finish")
    args = ap.parse_args()
    if args.finisher == "rust" and not os.access(RUST_FINISHER, os.X_OK):
        sys.exit("The Rust finisher isn't built: cargo build --release -p cwb-moon-finish, in rust/.")
    datas = set()
    for p in args.paths:
        p = p.expanduser().resolve()
        is_run = RUN.match(p.name) or (p / "session.ndjson").exists() or (p / "captures").is_dir()
        runs = [p] if is_run else sorted(c for c in p.iterdir() if c.is_dir() and RUN.match(c.name))
        if not runs:
            sys.exit(f"No run folders in {p}.")
        for f in runs:
            # The run log is for runs named by their time (not a test's copy).
            log_it = not args.no_log and bool(RUN.match(f.name))
            finish(f, log_it, args.finisher)
            if log_it:
                datas.add(f.parent)
    if not args.no_log:
        for d in datas:
            render_log(d)


if __name__ == "__main__":
    main()
