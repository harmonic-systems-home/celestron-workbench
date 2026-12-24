#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy>=1.26", "scipy>=1.11", "tifffile>=2024.1", "imagecodecs>=2024.1", "pillow>=10",
#                 "astropy>=6.0", "opencv-python-headless>=4.9"]
# ///
"""Builds a terminator composite: a full Moon showing the relief that the
low Sun near the terminator shows, gathered from many nights' images.

    moon_composite.py <data folder> [--radius 1600]

The pieces are the data folder's Moon Mosaic runs (Moon_<run>.tif, one per
night: the run with the most tiles) and DWARF 3 shots, the DWARF_*.fits or
.jpg in run folders plus any listed in Composite/pieces.json:

    {"base": "2026-11-23_19-03",           # the full-Moon run under it all
     "exclude": ["2026-11-25_20-37"],      # runs or files to leave out
     "pieces": [{"source": "/path/to/stacked.png", "camera": "DWARF 3",
                 "time": "2026-12-15 18:24", "journal": "dwarf:2026-12-16T02:44:34Z"}]}

For each piece:

1. Its time gives, from the ephemeris, how the Moon faced us then (the
   libration, up to about 7° each way), the turn between its north and the
   zenith, and where the Sun stood over every part of it.
2. The limb's circle gives its centre and size, and the bright limb which way
   is up, to a degree or two. The rims of some hundreds of known craters then
   place it to about a pixel (moon_place.py), by itself. A piece with too few
   is matched, crater by crater, to the others. With maptool set up
   (config/maptool.local.toml), each mosaic is last checked against maptool's
   picture of the same view, made from the Moon's measured heights.
3. It is reprojected onto one standard face: the mean libration, lunar north
   up, Mare Crisium to the right, the Moon's radius --radius pixels.
4. Each place on the composite takes the piece whose Sun stood lowest
   there, but not too low (about 8° above the ground, from 1.5° to 35°),
   the sharper camera first; where no piece has a low Sun, the base shows.
   Its brightness is brought to the base's on scales over about 4% of the
   radius, so shadows and crater walls stay and the cameras' gains, the
   exposures and the Sun's angle drop out.

Waxing pieces (shadows toward the eastern limb, the lunar morning) and
waning ones (the evening) make separate composites, each on the base.

Writes, in <data folder>/Composite/, for each lighting:
  Moon composite <lighting>.tif   16-bit linear, unsharpened
  Moon composite <lighting>.jpg   toned and sharpened as moon_finish.py does
  Moon composite <lighting>.json  the pieces: where each lies (outlines in
                                  the JPEG's pixels), its night and camera
  Moon composite <lighting> outlines.png   the outlines drawn, to look at

and each image's coordinates (selenographic: where its disc lies, which way
lunar north points, the sub-Earth and sub-solar points): a mosaic's in its
run's processing/finish.json and in its JPEG (moon_xmp.py), the DWARF images'
in Composite/selenographic.json.

With --companions and config/maptool.local.toml (see
config/maptool.example.toml), each image whose coordinates are written also
gets two companions from
`maptool moon`, in its own pixel grid and lit by its own Sun:

  <stem> render.jpg     grey, cast shadows, times the surface's albedo
  <stem> elevation.jpg  the same lighting over bare terrain, coloured by height
  <stem> moon.json      maptool's notes: the geometry, the colours' heights, credit

beside the image (a pieces.json image from outside the data folder: in
Composite/), listed under "companions" beside its "selenographic"; paths are
relative to the run folder in finish.json, to Composite/ in
selenographic.json. They are made again only when the coordinates change.
Without maptool, or when a render fails, the composite is made anyway and
the image has no "companions". They are off by default since 2026-12-18
(lunar-observer stopped showing them); without --companions, those already
made stay, listed as before. --redo-companions makes them all again (after a
maptool fix that changes the pixels but not the geometry).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import tomllib
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import moon_finish as mf
import moon_place
import moon_xmp

HOME_TZ = dt.timezone(dt.timedelta(hours=-8))  # the site's winter time, for names without a zone
SUN_BEST, SUN_LOW, SUN_HIGH = 8.0, 4.0, 30.0  # degrees above the local horizon; below 4° even flat ground is striped with small shadows
BASE_WEIGHT = 0.02
EDGE_RAMP, FEATHER = 40, 10  # px at R 1600: a piece's claim fades over this from its edge; joins blend over this
MIN_CRATERS = 30  # matched features for a piece to be placed
# How far the craters may move a piece from where the ephemeris and its
# limb put it: further, and the match (or the mosaic's stitch) is wrong.
MAX_TURN, MAX_SCALE = 8.0, 0.25  # degrees; fraction of the size (a partial mosaic's limb fits loosely: 2026-11-19 re-stitched, 24% large)
ISLAND_MIN = 0.003  # of the disc: a mosaic's separate part checked on its own
LEVEL_SCALE = 0.04  # of the radius: brightness matched to the base over this
MOON_KM = 1737.4


# ---- the ephemeris: how the Moon faced us -----------------------------------


def moon_pole_and_meridian(tdb_jd: float):
    """The Moon's north pole (right ascension, declination) and prime
    meridian angle W, degrees: the IAU WGCCRE 2009 model (Archinal et al.
    2011), which follows the mean-Earth frame lunar maps use to well under
    a kilometre."""
    d = tdb_jd - 2451545.0
    t = d / 36525
    e = {i: math.radians(v) for i, v in {
        1: 125.045 - 0.0529921 * d, 2: 250.089 - 0.1059842 * d, 3: 260.008 + 13.0120009 * d,
        4: 176.625 + 13.3407154 * d, 5: 357.529 + 0.9856003 * d, 6: 311.589 + 26.4057084 * d,
        7: 134.963 + 13.0649930 * d, 8: 276.617 + 0.3287146 * d, 9: 34.226 + 1.7484877 * d,
        10: 15.134 - 0.1589763 * d, 11: 119.743 + 0.0036096 * d, 12: 239.961 + 0.1643573 * d,
        13: 25.053 + 12.9590088 * d}.items()}
    s, c = (lambda i: math.sin(e[i])), (lambda i: math.cos(e[i]))
    ra = (269.9949 + 0.0031 * t - 3.8787 * s(1) - 0.1204 * s(2) + 0.0700 * s(3) - 0.0172 * s(4)
          + 0.0072 * s(6) - 0.0052 * s(10) + 0.0043 * s(13))
    dec = (66.5392 + 0.0130 * t + 1.5419 * c(1) + 0.0239 * c(2) - 0.0278 * c(3) + 0.0068 * c(4)
           - 0.0029 * c(6) + 0.0009 * c(7) + 0.0008 * c(10) - 0.0009 * c(13))
    w = (38.3213 + 13.17635815 * d - 1.4e-12 * d * d + 3.5610 * s(1) + 0.1208 * s(2) - 0.0642 * s(3)
         + 0.0158 * s(4) + 0.0252 * s(5) - 0.0066 * s(6) - 0.0047 * s(7) - 0.0046 * s(8) + 0.0028 * s(9)
         + 0.0052 * s(10) + 0.0040 * s(11) + 0.0019 * s(12) - 0.0044 * s(13))
    return ra, dec, w


def unit(v):
    v = np.asarray(v, float)
    return v / np.linalg.norm(v)


def radec(ra: float, dec: float):
    return np.array([math.cos(dec) * math.cos(ra), math.cos(dec) * math.sin(ra), math.sin(dec)])


@dataclass
class Facing:
    """How the Moon faced the site at a moment."""
    observer: np.ndarray  # toward us, in the Moon's frame (x: mean sub-Earth point, z: north)
    sun: np.ndarray  # toward the Sun, the same frame
    north_from_zenith: float  # lunar north, degrees clockwise from up as seen
    bright_limb: float  # degrees clockwise from up as seen
    phase_angle: float
    lit_percent: float
    waxing: bool
    libration: tuple[float, float]  # longitude, latitude of the sub-Earth point
    distance: float  # from the site to the Moon's centre, in Moon radii (about 220)
    sub_solar: tuple[float, float]  # longitude (east positive), latitude of the sub-solar point
    colongitude: float  # the Sun's selenographic colongitude


def facing(t: dt.datetime) -> Facing | None:
    ms = mf._moon_sun(t)
    if not ms:
        return None
    loc, tt, m, sun = ms
    ra0, dec0, w = moon_pole_and_meridian(tt.tdb.jd)
    pole = radec(math.radians(ra0), math.radians(dec0))
    node = unit([-math.sin(math.radians(ra0)), math.cos(math.radians(ra0)), 0])
    xb = node * math.cos(math.radians(w)) + np.cross(pole, node) * math.sin(math.radians(w))
    yb = np.cross(pole, xb)

    def body(v):
        return np.array([v @ xb, v @ yb, v @ pole])

    a, d = m.ra.rad, m.dec.rad
    to_moon = radec(a, d)
    moon_km = to_moon * m.distance.km
    sun_km = radec(sun.ra.rad, sun.dec.rad) * sun.distance.km
    obs, sol = body(-to_moon), body(unit(sun_km - moon_km))
    north, east = np.array([-math.sin(d) * math.cos(a), -math.sin(d) * math.sin(a), math.cos(d)]), \
        np.array([-math.sin(a), math.cos(a), 0])
    pa_axis = math.atan2(pole @ east, pole @ north)
    h = tt.sidereal_time("apparent", longitude=loc.lon).rad - a
    lat = loc.lat.rad
    q = math.atan2(math.sin(h), math.tan(lat) * math.cos(d) - math.sin(d) * math.cos(h))
    bl = mf.bright_limb(t)
    lon_sun = math.degrees(math.atan2(sol[1], sol[0]))
    return Facing(
        observer=obs, sun=sol, north_from_zenith=math.degrees(q - pa_axis) % 360,
        bright_limb=bl["clockwise_from_up"], phase_angle=bl["phase_angle"],
        lit_percent=50 * (1 + math.cos(math.radians(bl["phase_angle"]))),
        waxing=bool(((m.ra.deg - sun.ra.deg) % 360) < 180),
        libration=(math.degrees(math.atan2(obs[1], obs[0])), math.degrees(math.asin(obs[2]))),
        distance=float(m.distance.km) / MOON_KM,
        sub_solar=(lon_sun, math.degrees(math.asin(np.clip(sol[2], -1, 1)))),
        colongitude=(90 - lon_sun) % 360)


def screen_basis(obs: np.ndarray):
    """The sky-plane directions, in the Moon's frame, of lunar north (up)
    and lunar east (right) as seen from obs."""
    up = unit(np.array([0, 0, 1.0]) - obs[2] * obs)
    return np.cross(up, obs), up


def nearness(toward, distance: float):
    """How much larger a place on the Moon looks for being nearer to us than
    the limb, against a view from far away (toward: 1 at the disc's centre, 0
    at 90° from it). The Moon is only some 220 of its radii away, so places
    halfway to the limb sit up to 0.23% of the radius further out than in an
    orthographic view: 3.6 px in our mosaics."""
    return math.sqrt(distance * distance - 1) / (distance - toward)


# ---- the pieces ---------------------------------------------------------------


@dataclass
class Piece:
    id: str
    kind: str  # mosaic or dwarf
    source: Path
    camera: str
    time: dt.datetime
    journal: str | None = None
    run: str | None = None
    lum: np.ndarray | None = None
    covered: np.ndarray | None = None
    face: Facing | None = None
    circle: tuple[float, float, float] | None = None
    north: float = 0.0  # lunar north in the image, degrees clockwise from up
    north_how: str = ""
    canvas: np.ndarray | None = None
    valid: np.ndarray | None = None
    sun_alt: np.ndarray | None = None
    weight: np.ndarray | None = None
    notes: list[str] = field(default_factory=list)
    blend: bool = True  # in the composite (else only measured, for its coordinates)
    size: tuple[int, int] | None = None  # the image's width and height, pixels
    placed: dict | None = None  # how it was placed, and how well


def local_time(s: str) -> dt.datetime:
    return dt.datetime.strptime(s, "%Y-%m-%d %H:%M").replace(tzinfo=HOME_TZ)


def time_in_name(name: str) -> dt.datetime | None:
    m = re.search(r"(20\d\d)-(\d\d)-(\d\d)[-_ ](\d\d)[-.:](\d\d)(?:[-.:](\d\d))?", name)
    if not m:
        return None
    y, mo, d, h, mi, s = (int(g) if g else 0 for g in m.groups())
    return dt.datetime(y, mo, d, h, mi, s, tzinfo=HOME_TZ)


def discover(data: Path) -> tuple[list[Piece], str | None]:
    manifest = data / "Composite" / "pieces.json"
    man = json.loads(manifest.read_text()) if manifest.exists() else {}
    exclude = set(man.get("exclude", []))
    log = json.loads((data / "Run log.json").read_text())["runs"] if (data / "Run log.json").exists() else {}
    runs = []
    for name, e in log.items():
        folder = data / e.get("folder", name)
        if (e.get("kind") != "capture" or not folder.is_dir()
                or "simulated" in (e.get("camera") or "").lower()):
            continue
        src = next((p for p in (folder / f"Moon_{name}.tif", folder / f"Moon_{name}.png") if p.exists()), None)
        if src:
            runs.append((name, folder, src, e))
    # One per night (a night runs noon to noon): the most tiles, then the later.
    nights: dict[str, tuple] = {}
    for r in (r for r in runs if r[0] not in exclude):
        t = dt.datetime.strptime(r[0][:16], "%Y-%m-%d_%H-%M")
        night = (t - dt.timedelta(hours=12)).date().isoformat()
        key = (r[3].get("tiles_captured") or 0, r[0])
        if night not in nights or key > (nights[night][3].get("tiles_captured") or 0, nights[night][0]):
            nights[night] = r
    base = man.get("base")
    if base and base not in {r[0] for r in nights.values()}:
        nights["base"] = next((r for r in runs if r[0] == base), None) or nights.get("base")
    # Every run is measured, for its coordinates; one a night is blended.
    chosen = {r[0] for r in nights.values() if r}
    pieces = []
    for name, folder, src, e in runs:
        run = mf.read_run(folder)
        if not run.get("first_tile"):
            continue
        mid = run["first_tile"] + (run["last_tile"] - run["first_tile"]) / 2
        cam = (e.get("camera") or "").split(" (")[0]
        pieces.append(Piece(name, "mosaic", src, cam, mid, journal=f"moon-mosaic:{name}", run=name,
                            blend=name in chosen))
    seen_dwarf = set()
    for folder in sorted(p for p in data.iterdir() if p.is_dir() and mf.RUN.match(p.name)):
        for d in mf.dwarf_photos(folder):
            if d.stem in seen_dwarf or d.name in exclude:
                continue
            seen_dwarf.add(d.stem)
            fits = d.with_suffix(".fits")
            pieces.append(Piece(d.stem, "dwarf", fits if fits.exists() else d, "DWARF 3", time_in_name(d.stem)))
    for p in man.get("pieces", []):
        src = Path(p["source"]).expanduser()
        if not src.exists() or src.name in exclude:
            print(f"  skipped (missing or excluded): {src}")
            continue
        t = local_time(p["time"]) if p.get("time") else time_in_name(str(src))
        pid = p.get("id") or f"{p.get('camera', 'image')} {t.strftime('%Y-%m-%d %H:%M')}"
        pieces.append(Piece(pid, p.get("kind", "dwarf"), src, p.get("camera", "DWARF 3"), t, journal=p.get("journal")))
    return pieces, base


def load(p: Piece) -> None:
    """Linear brightness (sky at 0) and what the image covers."""
    import tifffile
    from PIL import Image

    s = p.source.suffix.lower()
    alpha = None
    if s == ".tif":
        with tifffile.TiffFile(p.source) as t:
            has_alpha = bool(t.pages[0].extrasamples)
        a = tifffile.imread(p.source).astype(np.float32)
        if a.ndim == 2:
            a = a[..., None]
        if has_alpha:
            a, alpha = a[..., :-1], a[..., -1] / (65535.0 if a.max() > 255 else 255.0)
        lum = a.mean(axis=-1)
    elif s == ".fits":
        from astropy.io import fits

        a = fits.getdata(p.source).astype(np.float32)
        if a.ndim == 3:
            a = a.mean(axis=0)
        lum = a  # DWARF writes the top row first (checked against its JPEG, 2026-12-17)
    else:
        a = np.asarray(Image.open(p.source).convert("RGB"), np.float32) / 255.0
        lum = (a ** 2.2).mean(axis=-1)  # 8-bit images are gamma-encoded; near enough linear
    if alpha is not None:
        covered = alpha > 0.5
    elif s == ".tif" and (cov := p.source.parent / "processing" / "coverage.png").exists() \
            and Image.open(cov).size == lum.shape[::-1]:
        covered = np.asarray(Image.open(cov).convert("L")) > 0  # kept by moon_finish.py when it flattened
    elif s == ".tif":
        covered = uncovered_zeros(lum)
    else:
        covered = np.ones(lum.shape, bool)
    sky = np.percentile(lum[covered], 5)
    lum = np.clip(lum - sky, 0, None)
    # Each on its own scale, the Moon's brightest at about 1: 8-bit and
    # 16-bit images, gains and exposures alike.
    p.lum = lum / max(float(np.percentile(lum[covered & (lum > 0)], 99.5)), 1e-9)
    p.covered = covered
    p.size = (lum.shape[1], lum.shape[0])


def uncovered_zeros(lum):
    """What a flattened mosaic covers: everything but its large areas of
    exact zero, which no tile reached (moon_finish.py writes them as 0)."""
    from scipy import ndimage as nd

    k = max(1, round(max(lum.shape) / 1500))
    zero = (lum[::k, ::k] == 0).astype(np.uint8)
    big = nd.binary_opening(zero, structure=np.ones((9, 9)))
    return ~np.repeat(np.repeat(big, k, 0), k, 1)[:lum.shape[0], :lum.shape[1]]


def orient(p: Piece) -> None:
    """Centre, size and which way lunar north points in the image."""
    # A mosaic measured before keeps its size (the turn and the crop to
    # zenith up don't change it): a partial one's limb fits loosely.
    known = None
    if p.kind == "mosaic" and (fj := p.source.parent / "processing" / "finish.json").exists():
        known = (json.loads(fj.read_text()).get("selenographic") or {}).get("r")
    p.circle = mf.limb_circle(p.lum, p.covered, known) or mf.limb_circle(p.lum, p.covered)
    if not p.circle:
        raise ValueError(f"{p.id}: no limb found")
    p.north = p.face.north_from_zenith
    p.north_how = "zenith up"
    if p.face.phase_angle > 25:
        seen = mf.lit_direction(p.lum, p.covered)
        if seen:
            off = (seen["clockwise_from_up"] - p.face.bright_limb + 180) % 360 - 180
            p.north += off
            p.north_how = f"zenith up, corrected {off:+.1f}° by the bright limb"


def by_rims(p: Piece) -> bool:
    """Turns, scales and moves the piece to where the rims of the known
    craters say (moon_place.py): by itself, with no map and no other piece.
    True if each crater's own place was fitted; a piece with too few for
    that is turned and moved by them all together, and keeps the limb's size."""
    f = moon_place.fit(p.lum, p.covered, p.circle, p.north, p.face.observer, p.face.sun, p.face.distance)
    if not f:
        print(f"{p.id}: not placed by the craters' rims")
        return False
    r = p.circle[2]
    if abs(f["circle"][2] / r - 1) > 0.02 or f.get("left_px", 0) > 2.5:
        print(f"{p.id}: the craters' rims disagree (size ×{f['circle'][2] / r:.4f}, {f.get('left_px')} px left over); left as it was")
        return False
    p.circle = f["circle"]
    p.north += f["turn"]
    if f["how"] == "each crater":
        p.placed = {"by": "craters", "craters": f["craters"], "left_px": f["left_px"], "error": f["error"]}
        p.north_how = (f"the rims of {f['craters']} known craters (typically {f['left_px']:.1f} px left over, "
                       f"of a 1600 px radius)")
    else:
        p.placed = {"by": "craters together", "craters": f["craters"], "halves_differ_deg": f["halves_differ"]}
        p.north_how = f"the rims of {f['craters']} known craters taken together, at the limb's size"
    print(f"{p.id}: placed by {p.north_how}; turned {f['turn']:+.2f}°")
    return f["how"] == "each crater"


def map_offset(p: Piece, tool: tuple[str, str]) -> dict | None:
    """How far the piece's turn, size and centre are off, against maptool's
    picture of the same view (the Moon's measured heights under the photo's
    Sun): patches of that picture are found in the photo, and one turn, scale
    and shift about the disc's centre is fitted to where they lie. None if
    too few are found, or they don't agree. Unlike the rims, this allows for
    the ground's height, which moves a place toward or away from the centre."""
    import cv2

    cx, cy, r = p.circle
    k = min(1.0, 1600 / r)  # work with the Moon about 1600 px in radius
    img = cv2.resize(p.lum.astype(np.float32), None, fx=k, fy=k, interpolation=cv2.INTER_AREA) if k < 1 else p.lum.astype(np.float32)
    h, w = img.shape
    cov = cv2.resize(p.covered.astype(np.uint8), (w, h), interpolation=cv2.INTER_NEAREST) > 0
    g = {**selenographic(p), "cx": cx * k, "cy": cy * k, "r": r * k, "north_deg": (-p.north + 180) % 360 - 180}
    with tempfile.TemporaryDirectory() as tmp:
        geo = Path(tmp) / "geo.json"
        geo.write_text(json.dumps(g))
        try:
            done = subprocess.run([tool[0], "moon", "--geo", str(geo), "--size", f"{w}x{h}", "--out-dir", tmp, "--stem", "map",
                                   "--cache-dir", tool[1], "--quiet"], capture_output=True, text=True, timeout=MAPTOOL_TIMEOUT)
        except (OSError, subprocess.TimeoutExpired):
            return None
        render = cv2.imread(str(Path(tmp) / "map render.jpg"), cv2.IMREAD_GRAYSCALE)
        if done.returncode != 0 or render is None:
            return None

    def detail(a):
        a = cv2.GaussianBlur(np.sqrt(np.clip(a.astype(np.float32), 0, None)), (0, 0), 1.5)
        return a - cv2.GaussianBlur(a, (0, 0), 12)

    img = img * (255 / max(float(np.percentile(img[cov], 99.5)), 1e-6))
    a, b = detail(img), detail(render)
    half, reach, found = 64, 16, []
    for y in range(half + reach, h - half - reach, 48):
        for x in range(half + reach, w - half - reach, 48):
            area = np.s_[y - half - reach:y + half + reach, x - half - reach:x + half + reach]
            u, v = (x + 0.5 - cx * k) / (r * k), (y + 0.5 - cy * k) / (r * k)
            if u * u + v * v > 0.93 or not cov[area].all():
                continue
            patch = b[y - half:y + half, x - half:x + half]
            if (render[y - half:y + half, x - half:x + half] < 3).mean() > 0.5 or patch.std() < 0.15:
                continue
            c = cv2.matchTemplate(a[area], patch, cv2.TM_CCOEFF_NORMED)
            _, best, _, (i, j) = cv2.minMaxLoc(c)
            if best < 0.6 or not (0 < i < 2 * reach and 0 < j < 2 * reach):
                continue

            def vertex(lo, mid, hi):
                d = lo - 2 * mid + hi
                return 0.5 * (lo - hi) / d if d < 0 else 0.0

            q = nearness(math.sqrt(1 - u * u - v * v), p.face.distance)  # the render is orthographic
            found.append((u * q, v * q, u + (i - reach + vertex(c[j, i - 1], c[j, i], c[j, i + 1])) / (r * k),
                          v + (j - reach + vertex(c[j - 1, i], c[j, i], c[j + 1, i])) / (r * k)))
    if len(found) < 100:
        return None
    f = np.array(found)
    one, nil = np.ones(len(f)), np.zeros(len(f))
    # seen = scale and turn (a, b) about the centre, then a shift
    A = np.vstack([np.stack([f[:, 0], -f[:, 1], one, nil], 1), np.stack([f[:, 1], f[:, 0], nil, one], 1)])
    Y = np.concatenate([f[:, 2], f[:, 3]])
    wt = np.ones(len(f))
    for _ in range(20):  # few patches found in the wrong place mustn't count
        ww = np.sqrt(np.concatenate([wt, wt]))
        m = np.linalg.lstsq(A * ww[:, None], Y * ww, rcond=None)[0]
        left = np.hypot(*(Y - A @ m).reshape(2, -1)) * 1600
        wt = 1 / np.maximum(1, left)
    return {"turn": math.degrees(math.atan2(m[1], m[0])), "scale": math.hypot(m[0], m[1]),
            "shift": (float(m[2] * r), float(m[3] * r)), "places": len(f), "left": float(np.median(left)),
            "before": float(np.median(np.hypot(f[:, 2] - f[:, 0], f[:, 3] - f[:, 1]))) * 1600}


def by_map(p: Piece, tool: tuple[str, str] | None) -> bool:
    """Turns, scales and moves the piece to lie on the Moon's measured heights."""
    m = map_offset(p, tool) if tool else None
    if not m:
        print(f"{p.id}: not checked against the map")
        return False
    if abs(m["turn"]) > 1.5 or abs(m["scale"] - 1) > 0.02 or m["left"] > 2.5:
        print(f"{p.id}: the map disagrees (turn {m['turn']:+.2f}°, ×{m['scale']:.4f}, {m['left']:.1f} px left over); left as it was")
        return False
    cx, cy, r = p.circle
    p.circle = (cx + m["shift"][0], cy + m["shift"][1], r * m["scale"])
    p.north += m["turn"]
    how = (f"set on the Moon's measured heights at {m['places']} places: turned {m['turn']:+.2f}°, size ×{m['scale']:.4f}, "
           f"moved {math.hypot(*m['shift']):.1f} px; typically {m['left']:.1f} px left over (of a 1600 px radius)")
    p.north_how += "; then " + how
    p.placed = {**(p.placed or {}), "map": {"places": m["places"], "left_px": round(m["left"], 2)}}
    print(f"{p.id}: {how} (was {m['before']:.1f})")
    return True


def project(p: Piece, R: int, size: int, need_sun: bool = True) -> None:
    """The piece on the standard face: lunar north up, east right, mean
    libration. Also where it holds good data and the Sun's height there."""
    import cv2

    cx, cy, r = p.circle
    img, cov = p.lum, p.covered.astype(np.uint8)
    f = r / R
    if f > 1.3:  # shrink first, so the resampling doesn't alias
        img = cv2.resize(img, None, fx=1 / f, fy=1 / f, interpolation=cv2.INTER_AREA)
        cov = cv2.resize(cov, None, fx=1 / f, fy=1 / f, interpolation=cv2.INTER_NEAREST)
        cx, cy, r = cx / f, cy / f, r / f
    c = (size - 1) / 2
    yy, xx = np.mgrid[0:size, 0:size].astype(np.float32)
    x, y = (xx - c) / R, -(yy - c) / R
    rho2 = x * x + y * y
    disc = rho2 < 1
    z = np.sqrt(np.clip(1 - rho2, 0, None))
    v = (z, x, y)  # the standard face: the mean sub-Earth point toward us
    obs = p.face.observer
    right, up = screen_basis(obs)
    toward = v[0] * obs[0] + v[1] * obs[1] + v[2] * obs[2]
    sx = v[0] * right[0] + v[1] * right[1] + v[2] * right[2]
    sy = v[0] * up[0] + v[1] * up[1] + v[2] * up[2]
    q = nearness(toward, p.face.distance)
    sx, sy = sx * q, sy * q
    phi = math.radians(p.north)
    mx = (cx + r * (sx * math.cos(phi) + sy * math.sin(phi))).astype(np.float32)
    my = (cy + r * (sx * math.sin(phi) - sy * math.cos(phi))).astype(np.float32)
    p.canvas = cv2.remap(img.astype(np.float32), mx, my, cv2.INTER_CUBIC, borderMode=cv2.BORDER_CONSTANT, borderValue=0)
    p.canvas = np.clip(p.canvas, 0, None)
    inside = cv2.remap(cov, mx, my, cv2.INTER_NEAREST, borderMode=cv2.BORDER_CONSTANT, borderValue=0) > 0
    p.valid = disc & (toward > 0.08) & inside
    # Where every 4th face pixel comes from in the piece's own image, to
    # carry a mask on the face back to it.
    k = f if f > 1.3 else 1.0
    p.src_map = (mx[::4, ::4] * k, my[::4, ::4] * k, f)
    if need_sun:
        s = p.face.sun
        p.sun_alt = np.degrees(np.arcsin(np.clip(v[0] * s[0] + v[1] * s[1] + v[2] * s[2], -1, 1))).astype(np.float32)
        p.foreshortening = np.sqrt(np.clip(toward, 0, 1)).astype(np.float32)
        p.toward = toward.astype(np.float32)
        p.res = min(1.0, r * f / R)
        p.real = real_detail(p)


def real_detail(p: Piece):
    """Where the piece holds real detail: not the stitch's smooth fill
    across a missing tile (enblend's, which the alpha calls covered) and
    not black clipped away (the DWARF's stretched 8-bit stacks lose the
    terminator's dim edge). The fine texture, measured at the source's own
    scale, against the piece's typical texture under a higher Sun."""
    import cv2
    from scipy import ndimage as nd

    k = 0.25  # at a quarter of the face's size: the masks needn't be finer
    img = cv2.resize(p.canvas, None, fx=k, fy=k, interpolation=cv2.INTER_AREA)
    alt = cv2.resize(p.sun_alt, None, fx=k, fy=k, interpolation=cv2.INTER_AREA)
    ok = cv2.resize(p.valid.astype(np.uint8), None, fx=k, fy=k, interpolation=cv2.INTER_NEAREST) > 0
    fine = max(0.7, 0.4 / p.res)
    hp = img - nd.gaussian_filter(img, fine)
    tex = np.sqrt(nd.gaussian_filter(hp * hp, 3 * fine))
    level = nd.gaussian_filter(img, 3 * fine)
    ref = ok & (alt > SUN_BEST)
    if ref.sum() < 100:
        ref = ok
    rel = tex / np.maximum(level, 1e-6 * float(img.max()))  # noise and texture grow with brightness
    good = ok & (rel > 0.15 * np.median(rel[ref])) & (level > 0.01 * np.percentile(img[ref], 90))
    good = nd.binary_opening(nd.binary_closing(good, iterations=2), iterations=3)
    return cv2.resize(good.astype(np.uint8), (p.canvas.shape[1], p.canvas.shape[0]),
                      interpolation=cv2.INTER_NEAREST) > 0


def feature_view(img, valid, scale=0.5):
    """A brightness-levelled 8-bit view for matching craters across lighting."""
    import cv2
    from scipy import ndimage as nd

    small = cv2.resize(img, None, fx=scale, fy=scale, interpolation=cv2.INTER_AREA)
    v = cv2.resize(valid.astype(np.uint8), None, fx=scale, fy=scale, interpolation=cv2.INTER_NEAREST) > 0
    lvl = nd.gaussian_filter(small, 12) + 1e-3 * small.max()
    x = np.where(v, small / lvl, 0)
    x = np.clip(x / np.percentile(x[v], 99.5), 0, 1) if v.any() else x
    return (x * 255).astype(np.uint8), v


def match(a: Piece, b: Piece, size: int) -> dict | None:
    """Piece a against piece b on the face, by matched craters: how far a
    is turned (degrees clockwise), scaled and shifted (canvas pixels) from b
    about the face's centre, and how many craters agree."""
    import cv2

    scale = 0.5
    fa, va = feature_view(a.canvas, a.valid, scale)
    fb, vb = feature_view(b.canvas, b.valid, scale)
    sift = cv2.SIFT_create(8000)
    ka, da = sift.detectAndCompute(fa, (va * 255).astype(np.uint8))
    kb, db = sift.detectAndCompute(fb, (vb * 255).astype(np.uint8))
    if da is None or db is None or len(ka) < 10 or len(kb) < 10:
        return None
    pairs = cv2.BFMatcher().knnMatch(da, db, k=2)
    good = [x for x, y in (q for q in pairs if len(q) == 2) if x.distance < 0.75 * y.distance]
    if len(good) < 12:
        return None
    src = np.float32([ka[g.queryIdx].pt for g in good]) / scale
    dst = np.float32([kb[g.trainIdx].pt for g in good]) / scale
    M, inl = cv2.estimateAffinePartial2D(src, dst, method=cv2.RANSAC, ransacReprojThreshold=4)
    if M is None:
        return None
    c = (size - 1) / 2
    moved = M @ np.array([c, c, 1.0]) - c
    return {"turn": -math.degrees(math.atan2(M[1, 0], M[0, 0])), "scale": math.hypot(M[0, 0], M[1, 0]),
            "shift": (float(moved[0]), float(moved[1])), "craters": int(inl.sum())}


def correct(p: Piece, m: dict, R: int) -> None:
    """Adjusts a piece's turn, size and centre in its own image so that its
    projection lands where the match says. A feature a shows at canvas
    point P belongs at M(P): about the centre, a turn, a scale and a shift."""
    cx, cy, r = p.circle
    # Lunar north set δ too far clockwise shows the face turned δ the other
    # way, so the match's turn (clockwise) is added.
    p.north += m["turn"]
    r /= m["scale"]
    # The shift, in the face's units (x right, y up), then in the image.
    dx, dy = m["shift"][0] / R, -m["shift"][1] / R
    phi = math.radians(p.north)
    ex, ey = math.cos(phi), math.sin(phi)  # lunar east in the image
    nx, ny = math.sin(phi), -math.cos(phi)  # lunar north in the image
    p.circle = (cx - r * (dx * ex + dy * nx), cy - r * (dx * ey + dy * ny), r)


# ---- weighting and blending ---------------------------------------------------


def sun_weight(alt):
    w = np.exp(-np.log(np.clip(alt, 1e-3, None) / SUN_BEST) ** 2 / (2 * 0.55 ** 2))
    return np.where((alt > SUN_LOW) & (alt < SUN_HIGH), w, 0.0)


def lommel_seeliger(p: Piece):
    """How brightly the Sun lights each place for a piece, apart from the
    ground's own albedo: μ0 / (μ0 + μ), μ0 and μ the cosines of the Sun's
    and our angle from the vertical. The Sun's height is held to at least
    the lowest used, so the ratio stays finite."""
    mu0 = np.sin(np.radians(np.clip(p.sun_alt, SUN_LOW, 90)))
    mu = np.clip(p.toward, 0.05, 1)
    return (mu0 / (mu0 + mu)).astype(np.float32)


def masked_blur(img, mask, sigma):
    from scipy import ndimage as nd

    m = mask.astype(np.float32)
    return nd.gaussian_filter(img * m, sigma) / np.maximum(nd.gaussian_filter(m, sigma), 1e-6)


def fill_base(base: Piece, fills: list[Piece], R: int) -> None:
    """Where the base has no picture (a tile never shot), another run of the
    same night (pieces.json "base_fill"): the same Sun, so only its
    brightness is matched, to the base's around the gap, and it is
    feathered in over a few pixels."""
    from scipy import ndimage as nd

    for q in fills:
        good = q.valid & q.real
        gap = ~base.valid & good
        if gap.sum() < 100:
            continue
        both = base.valid & base.real & good
        sigma = 0.1 * R
        gain = masked_blur(base.canvas, both, sigma) / np.maximum(masked_blur(q.canvas, both, sigma), 1e-6)
        w = np.clip(nd.gaussian_filter(gap.astype(np.float32), 4) * 2, 0, 1) * good
        w = np.where(gap, 1.0, np.where(base.valid, w, 0.0))
        base.canvas = base.canvas * (1 - w) + q.canvas * np.clip(gain, 0.5, 2) * w
        base.valid = base.valid | gap
        base.real = base.real | gap
        share = float(gap.sum() / max(1, (q.toward > 0.08).sum()))
        print(f"{base.id}: where it has no picture, {q.id} fills in ({share:.2%} of the disc)")


def build(lighting: str, base: Piece, pieces: list[Piece], R: int, size: int, out: Path) -> dict:
    import cv2
    import tifffile
    from PIL import Image
    from scipy import ndimage as nd

    allp = [base] + pieces
    sigma = LEVEL_SCALE * R
    base_level = masked_blur(base.canvas, base.valid, sigma)
    scores = []
    for i, p in enumerate(allp):
        if i == 0:
            w = np.where(base.valid, BASE_WEIGHT, 0.0)
        else:
            w = sun_weight(p.sun_alt) * p.foreshortening * p.res
            good = nd.binary_erosion(p.valid & p.real, iterations=6)
            usable = good & (p.sun_alt > SUN_LOW) & (p.sun_alt < SUN_HIGH)
            # Fade each piece's claim towards the edge of what it can give
            # (its coverage, the Sun's 4°), so the hand-over to the next
            # night happens inside both and the feather has both to blend:
            # cut at the edge, the join showed as a hard line.
            ramp = np.clip(nd.distance_transform_edt(usable) / EDGE_RAMP, 0, 1)
            w = nd.gaussian_filter(np.where(usable, w, 0), 10) * usable * ramp
        scores.append(w.astype(np.float32))
    scores = np.stack(scores)
    assign = scores.argmax(axis=0)
    disc = base.valid | scores[1:].max(axis=0).astype(bool) if len(allp) > 1 else base.valid
    assign[~disc] = -1
    acc = np.zeros((size, size), np.float32)
    wsum = np.zeros((size, size), np.float32)
    rsum = np.zeros((size, size), np.float32)
    for i, p in enumerate(allp):
        m = (assign == i).astype(np.float32)
        if not m.any():
            continue
        m = nd.gaussian_filter(m, FEATHER) * (scores[i] > 0)
        if i == 0:
            img = base.canvas
        else:
            # The low Sun's light first, as the base's Sun would light the
            # same ground (Lommel-Seeliger), then what's left of the gain.
            img = p.canvas * np.clip(lommel_seeliger(base) / lommel_seeliger(p), 0, 40)
            gain = base_level / np.maximum(masked_blur(img, p.valid & p.real & (p.sun_alt > SUN_LOW), sigma),
                                           1e-4 * float(base.canvas.max()))
            img = img * np.clip(gain, 0, 20)
        acc += m * img
        wsum += m
        rsum += m * (1.0 if i == 0 else p.res)
    comp = np.where(wsum > 1e-3, acc / np.maximum(wsum, 1e-6), 0)
    top = float(np.percentile(comp[disc], 99.95))
    lin = np.clip(comp / max(top, 1e-6) * 0.92, 0, 1)
    name = f"Moon composite {lighting}"
    tifffile.imwrite(out / f"{name}.tif", (lin * 65535).round().astype(np.uint16), compression="lzw")
    # Sharpened as moon_finish.py measures it, but only as much as each
    # place's source was sharp: a DWARF piece, enlarged about 5×, would
    # only ring.
    _, sh = mf.sharpen(lin.astype(np.float32))
    res = np.clip(rsum / np.maximum(wsum, 1e-6), 0, 1) ** 2
    blur = nd.gaussian_filter(lin, mf.SHARPEN_SIGMA).astype(np.float32)
    sharp = lin + sh["amount"] * res * (lin - blur)
    sh["scaled_by"] = "each source's resolution, squared (none for the DWARF's)"
    x = np.clip(sharp / 0.92, 0, None)
    y = np.log1p(mf.TONE_K * x) / np.log1p(mf.TONE_K)
    jpg = (y.clip(0, 1) * 255 + 0.5).astype(np.uint8)
    Image.fromarray(jpg, "L").save(out / f"{name}.jpg", quality=mf.JPEG_QUALITY)

    # The pieces' outlines, in the JPEG's pixels.
    disc_area = float(disc.sum())
    entries, colours = [], {}
    over = cv2.cvtColor(jpg, cv2.COLOR_GRAY2BGR)
    palette = [(66, 135, 245), (245, 179, 66), (85, 200, 120), (220, 90, 200), (90, 220, 230),
               (240, 110, 90), (170, 140, 250), (200, 200, 80), (120, 180, 255), (255, 140, 180)]
    for i, p in enumerate(allp):
        m = (assign == i).astype(np.uint8)
        share = m.sum() / disc_area
        if share < 0.001:
            continue
        cs, _ = cv2.findContours(m, cv2.RETR_CCOMP, cv2.CHAIN_APPROX_SIMPLE)
        rings = []
        for c in cs:
            if cv2.contourArea(c) < 0.0005 * disc_area:
                continue
            c = cv2.approxPolyDP(c, 1.5, True)
            rings.append([[int(pt[0][0]), int(pt[0][1])] for pt in c])
        if not rings:
            continue
        col = colours.setdefault(p.id, palette[len(colours) % len(palette)])
        for ring in rings:
            cv2.polylines(over, [np.array(ring, np.int32)], True, col, max(2, size // 1200))
        alt = p.sun_alt[assign == i] if p.sun_alt is not None else None
        when = p.time.astimezone(HOME_TZ)
        entries.append({
            "id": p.id, "role": "base" if i == 0 else "terminator",
            "kind": p.kind, "camera": p.camera,
            "night": (when - dt.timedelta(hours=12)).date().isoformat(),
            "local_time": when.strftime("%Y-%m-%d %H:%M"),
            "utc": p.time.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "journal": p.journal, "run": p.run, "source": p.source.name,
            "lit_percent": round(p.face.lit_percent), "waxing": bool(p.face.waxing),
            "colongitude_deg": round(p.face.colongitude, 2),
            "sub_solar_lat": round(p.face.sub_solar[1], 3), "sub_solar_lon": round(p.face.sub_solar[0], 3),
            "libration_deg": {"longitude": round(p.face.libration[0], 2), "latitude": round(p.face.libration[1], 2)},
            "sun_altitude_deg": None if alt is None or not alt.size else
            {"min": round(float(alt.min()), 1), "median": round(float(np.median(alt)), 1), "max": round(float(alt.max()), 1)},
            "moon_radius_px_in_source": round(p.circle[2]),
            "share_of_disc": round(share, 4),
            "orientation": p.north_how,
            "outline": rings,
        })
        ys, xs = np.nonzero(m)
        k = len(ys) // 2
        order = np.argsort(ys * size + xs)
        ly, lx = ys[order[k]], xs[order[k]]
        cv2.putText(over, p.id, (int(lx) - 60, int(ly)), cv2.FONT_HERSHEY_SIMPLEX, size / 2400, col, max(1, size // 1600))
    cv2.imwrite(str(out / f"{name} outlines.png"), cv2.resize(over, None, fx=0.5, fy=0.5, interpolation=cv2.INTER_AREA))
    doc = {
        "lighting": lighting,
        "made": dt.datetime.now(HOME_TZ).strftime("%Y-%m-%d %H:%M"),
        "image": f"{name}.jpg", "width": size, "height": size,
        "disc": {"cx": (size - 1) / 2, "cy": (size - 1) / 2, "r": R},
        "projection": ("orthographic at the mean libration (the face seen when the libration is 0, 0): "
                       "lunar north up, lunar east (Mare Crisium) right"),
        "outlines": ("each piece's outline as rings of [x, y] in the image's pixels, origin top left; "
                     "fill with the even-odd rule (a ring inside another is a hole)"),
        "how": {"sun_altitude_best_deg": SUN_BEST, "sun_altitude_range_deg": [SUN_LOW, SUN_HIGH],
                "brightness": f"matched to the base over {LEVEL_SCALE:.0%} of the radius",
                "jpeg": {"tone_k": mf.TONE_K, "sharpen": sh}},
        "pieces": entries,
    }
    (out / f"{name}.json").write_text(json.dumps(doc, indent=1) + "\n")
    return doc


def plausible(m: dict | None) -> bool:
    return bool(m and m["craters"] >= MIN_CRATERS and abs(m["turn"]) <= MAX_TURN
                and abs(m["scale"] - 1) <= MAX_SCALE)


def settle(p: Piece, q: Piece, m: dict, R: int, size: int) -> dict | None:
    """Moves p to where its craters match q's, again until it stays; the
    last match, or None if it never settled."""
    # As near as q can tell: a DWARF frame, enlarged about 5×, to a few pixels.
    tol = max(3.0, 2.5 * R / q.circle[2])
    for _ in range(6):  # a loose limb fit (a partial mosaic) takes a few more
        correct(p, m, R)
        project(p, R, size)
        m = match(p, q, size)
        if not m or (abs(m["turn"]) < 0.05 and math.hypot(*m["shift"]) < 0.5 and abs(m["scale"] - 1) < 2e-4):
            return m
    if m and (abs(m["turn"]) > 0.3 * tol / 3 or math.hypot(*m["shift"]) > tol):
        print(f"  {p.id} against {q.id}: still {m['turn']:+.2f}°, ×{m['scale']:.4f}, {math.hypot(*m['shift']):.1f} px off")
        return None
    return m


def described(q: Piece, m: dict) -> str:
    return (f"matched to {q.id} ({m['craters']} craters): turned {-m['turn']:+.2f}°, "
            f"size ×{1 / m['scale']:.3f}, moved {math.hypot(*m['shift']):.0f} px")


def islands(p: Piece, R: int) -> list[np.ndarray]:
    """A mosaic's separate parts on the face (at a quarter of its size),
    largest first: groups of tiles the stitch could join only across a gap,
    so placed by the mount's aim, not by overlap. Thin joins (a blend's
    edge) don't join them."""
    from scipy import ndimage as nd

    m = (p.valid & p.real)[::4, ::4]
    core = nd.binary_erosion(m, iterations=6)
    lab, n = nd.label(core)
    if n < 2:
        return []
    areas = nd.sum(core, lab, range(1, n + 1)) * 16
    keep = [i + 1 for i in np.argsort(-areas) if areas[i] > ISLAND_MIN * math.pi * R * R]
    if len(keep) < 2:
        return []
    seeds = np.isin(lab, keep)
    _, (iy, ix) = nd.distance_transform_edt(~seeds, return_indices=True)
    grown = np.where(m, lab[iy, ix], 0)
    return [grown == i for i in keep]


def full_size(small: np.ndarray, size: int) -> np.ndarray:
    return np.repeat(np.repeat(small, 4, 0), 4, 1)[:size, :size]


def in_source(p: Piece, small: np.ndarray) -> np.ndarray:
    """A mask on the face (a quarter of its size) carried back to the
    piece's own image."""
    import cv2
    from scipy import ndimage as nd

    mx, my, f = p.src_map
    h, w = p.lum.shape
    g = int(4 * max(f, 1.0)) + 1  # the samples' spacing in the image, about
    ys, xs = np.nonzero(small)
    sx, sy = mx[ys, xs], my[ys, xs]
    ok = (sx >= 0) & (sx < w) & (sy >= 0) & (sy < h)
    grid = np.zeros((h // g + 1, w // g + 1), np.uint8)
    grid[(sy[ok] // g).astype(int), (sx[ok] // g).astype(int)] = 1
    grid = nd.binary_dilation(nd.binary_closing(grid, iterations=2), iterations=1).astype(np.uint8)
    return cv2.resize(grid, (grid.shape[1] * g, grid.shape[0] * g), interpolation=cv2.INTER_NEAREST)[:h, :w] > 0


def check_parts(p: Piece, placed: list[Piece], R: int, size: int, near) -> None:
    """Checks each separate part of a placed mosaic against the other
    pieces. A part whose craters lie elsewhere (the stitch misplaced it),
    or one nothing confirms other than the largest, is left out: the
    misplaced groups of tiles seen so far were askew inside too, so no
    single move would place them."""
    import types

    parts = islands(p, R)
    if not parts:
        return
    others = near(p, [q for q in placed if q is not p])[:5]
    cut = np.zeros(p.lum.shape, bool)
    for n, small in enumerate(parts):
        view = types.SimpleNamespace(canvas=p.canvas, valid=full_size(small, size) & p.valid)
        # The finest picture that shows it: a DWARF frame of the same night
        # matches more craters than another night's mosaic, but is too coarse
        # to show a part a few pixels out.
        found = [(m, q) for q in others if plausible(m := match(view, q, size))]
        best = max(found, key=lambda f: (f[1].kind == "mosaic", f[0]["craters"]), default=None)
        share = small.sum() * 16 / (math.pi * R * R)
        # Where the whole put it, as near as the other image can tell: a
        # DWARF frame, enlarged about 5×, places it to a few pixels.
        tol = max(3.0, 2.5 * R / best[1].circle[2]) if best else 3.0
        if best and abs(best[0]["turn"]) < math.degrees(tol / (0.3 * R)) + 0.2 and math.hypot(*best[0]["shift"]) < tol:
            continue
        if n == 0 and not best:
            continue  # the largest part, which the whole's match rests on
        if best:
            m, q = best
            why = (f"the stitch misplaced (its craters lie {math.hypot(*m['shift']):.0f} px and "
                   f"{abs(m['turn']):.1f}° from {q.id}'s)")
        else:
            why = "no other image confirms"
        p.notes.append(f"a part ({share:.1%} of the disc) {why}: left out")
        cut |= in_source(p, small)
    if cut.any():
        p.covered = p.covered & ~cut
        project(p, R, size)


def measured_before(p: Piece) -> dict | None:
    """The mosaic's coordinates from an earlier run, if the map confirmed
    them and the picture is the same size (a fresh stitch drops them)."""
    if p.kind != "mosaic" or not (fj := p.source.parent / "processing" / "finish.json").exists():
        return None
    d = json.loads(fj.read_text()).get("selenographic") or {}
    return d if str(d.get("method", "")).endswith("+map") and (d["width"], d["height"]) == p.size else None


def settle_best(p: Piece, before: dict | None, starts: list, placed: list[Piece], R: int, size: int, near, tool) -> bool:
    """Places a piece by matching. A mosaic stitched askew can match one
    picture by one of its parts and another by another, so where it lay
    before, and then each match, is tried until the map confirms one; with
    none confirmed, the first that settled stands. True if any did."""
    KEPT = ("circle", "north", "north_how", "placed", "covered")
    first = {k: getattr(p, k) for k in KEPT}
    fallback = None
    for start in ([before] if before else []) + starts:
        for k, v in first.items():
            setattr(p, k, v)
        p.notes = []
        if start is before:
            p.circle, p.north = (before["cx"], before["cy"], before["r"]), -before["north_deg"]
            p.north_how = "where an earlier run placed it"
            p.placed = {k: v for k, v in (before.get("placed") or {}).items() if k != "map"}
            project(p, R, size)
        else:
            craters, m, q = start
            project(p, R, size)
            p.north_how = described(q, m)
            p.placed = {"by": "another picture", "craters": craters}
            if settle(p, q, m, R, size) is None:
                continue
        if p.kind != "mosaic":
            return True
        check_parts(p, placed, R, size, near)
        if by_map(p, tool):
            project(p, R, size)
            return True
        if fallback is None and start is not before:
            fallback = {k: getattr(p, k) for k in KEPT}, p.notes
    if fallback is None:
        return False
    for k, v in fallback[0].items():
        setattr(p, k, v)
    p.notes = fallback[1]
    project(p, R, size)
    return True


def place(ok: list[Piece], R: int, size: int, tool: tuple[str, str] | None = None) -> list[Piece]:
    """Lines every piece up with the others; returns those placed."""
    # Each is placed by itself, by the rims of known craters. One with too
    # few (a thin crescent, a small picture) or a loose limb (a partial
    # mosaic) is matched, crater by crater, to pieces already placed: the
    # nearest to it in the Sun's colongitude (alike in lighting) are tried,
    # and the best match wins. One nothing matches stands where its few
    # craters put it, or is left out; so is one the matching would move
    # implausibly far from where the ephemeris put it.
    placed = [p for p in ok if by_rims(p)]
    if not placed:
        sys.exit("No piece could be placed by its craters: nothing to line the others up with.")
    for p in placed:
        if p.kind == "mosaic":
            by_map(p, tool)
        project(p, R, size)
    alone, waiting = list(placed), [p for p in ok if p not in placed]
    for p in waiting:
        project(p, R, size)
    implausible = {}

    def colong_gap(a, b):
        return abs((a.face.colongitude - b.face.colongitude + 180) % 360 - 180)

    def near(p, qs):
        return sorted(qs, key=lambda q: colong_gap(p, q))

    progress = True
    while waiting and progress:
        progress = False
        for p in sorted(waiting, key=lambda p: min(colong_gap(p, q) for q in placed)):
            starts = []  # (craters, match, piece), the best first
            for q in near(p, placed)[:4]:
                m = match(p, q, size)
                if m and m["craters"] >= MIN_CRATERS and not plausible(m):
                    implausible[p.id] = described(q, m)
                elif plausible(m):
                    starts.append((m["craters"], m, q))
            starts.sort(key=lambda c: -c[0])
            before = measured_before(p)
            if not starts and not before:
                continue
            waiting.remove(p)
            if not settle_best(p, before, starts, placed, R, size, near, tool):
                print(f"{p.id}: left out (matching to {starts[0][2].id} didn't settle)" if starts
                      else f"{p.id}: left out (its earlier placement isn't confirmed)")
                continue
            print(f"{p.id}: {p.north_how}")
            placed.append(p)
            progress = True
    for p in alone:
        if p.kind == "mosaic":
            check_parts(p, placed, R, size, near)
    for p in waiting:
        if p.placed:
            placed.append(p)
            continue
        why = f"the craters would move it implausibly: {implausible[p.id]}" if p.id in implausible \
            else "no piece's craters matched it"
        print(f"{p.id}: left out ({why})")
    return placed


def selenographic(p: Piece) -> dict:
    """Where the Moon lies in the piece's own image, for a lat/lon grid:
    the disc's centre and radius (pixels, origin top left), lunar north's
    angle from up (counterclockwise positive), the sub-Earth point, and how
    far away we were (distance_radii: see nearness()). The fields are a
    contract with lunar-observer: docs/moon-coordinates.md there."""
    cx, cy, r = p.circle
    lon, lat = p.face.libration
    d = {"format": 1, **({"width": p.size[0], "height": p.size[1]} if p.size else {}),
         "cx": round(cx, 1), "cy": round(cy, 1), "r": round(r, 1),
         "north_deg": round((-p.north + 180) % 360 - 180, 2),
         # Where lunar north would point with the zenith up (the ephemeris):
         # north_deg minus this is how far the image is turned from zenith up.
         "zenith_up_north_deg": round((-p.face.north_from_zenith + 180) % 360 - 180, 2),
         "sub_earth_lat": round(lat, 4), "sub_earth_lon": round(lon, 4), "distance_radii": round(p.face.distance, 3),
         "sub_solar_lat": round(p.face.sub_solar[1], 3), "sub_solar_lon": round(p.face.sub_solar[0], 3),
         "mirrored": False,
         "utc": p.time.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
         "method": {"craters": "craters", "craters together": "craters-together", "another picture": "matched"}.get(
             (p.placed or {}).get("by"), "limb") + ("+map" if (p.placed or {}).get("map") else ""),
         "placed": p.placed,
         "source": ("the ephemeris (IAU 2009 rotation, seen from the site) and the limb's circle, "
                    "then, by moon_composite.py: " + p.north_how)}
    if p.notes:
        d["note"] = "this holds for the mosaic's main part, not for " + "; ".join(p.notes)
    return d


MAPTOOL_CONFIG = mf.REPO / "config" / "maptool.local.toml"
MAPTOOL_TIMEOUT = 1200  # seconds; a 7000 px mosaic takes about 90
# The geometry maptool renders from; a companion is made again when any differs.
GEO_KEYS = ("cx", "cy", "r", "north_deg", "sub_earth_lat", "sub_earth_lon", "sub_solar_lat", "sub_solar_lon")


def maptool() -> tuple[str, str] | None:
    """The maptool executable and its data folder from config/maptool.local.toml,
    or None (with a warning) when they aren't set up."""
    if not MAPTOOL_CONFIG.exists():
        print(f"maptool: none (no {MAPTOOL_CONFIG.relative_to(mf.REPO)}; see config/maptool.example.toml)")
        return None
    try:
        c = tomllib.loads(MAPTOOL_CONFIG.read_text())
        exe, data = Path(c["executable"]).expanduser(), Path(c["data_dir"]).expanduser()
    except (tomllib.TOMLDecodeError, KeyError, TypeError) as e:
        print(f"Companions: skipped ({MAPTOOL_CONFIG.name}: {e!r})")
        return None
    if not os.access(exe, os.X_OK) or not data.is_dir():
        print(f"Companions: skipped (maptool or its data folder missing: {exe}, {data})")
        return None
    return str(exe), str(data)


def companions(p: Piece, d: dict, data: Path, out: Path, tool: tuple[str, str] | None,
               redo: bool = False) -> dict | None:
    """The image's render and elevation companions, made by maptool unless
    the ones there already have this geometry; their paths, or None. A
    missing maptool or a failed render warns and gives None."""
    folder = p.source.parent if p.source.resolve().is_relative_to(data) else out
    stem = p.source.stem
    files = {"render": folder / f"{stem} render.jpg", "elevation": folder / f"{stem} elevation.jpg",
             "info": folder / f"{stem} moon.json"}
    try:
        old = json.loads(files["info"].read_text())
        current = (all(f.exists() for f in files.values()) and list(old.get("size", [])) == list(p.size)
                   and all(abs(float(old["geometry"][k]) - float(d[k])) < 1e-6 for k in GEO_KEYS)
                   and bool(old["geometry"].get("mirrored")) == bool(d.get("mirrored")))
    except (OSError, ValueError, KeyError, TypeError):
        current = False
    if redo or not current:
        if not tool or not p.size:
            return None
        exe, cache = tool
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(d, f)
        try:
            r = subprocess.run([exe, "moon", "--geo", f.name, "--size", f"{p.size[0]}x{p.size[1]}",
                                "--out-dir", str(folder), "--stem", stem, "--cache-dir", cache, "--quiet"],
                               capture_output=True, text=True, timeout=MAPTOOL_TIMEOUT)
        except (OSError, subprocess.TimeoutExpired) as e:
            print(f"{p.id}: companions not made ({e})")
            return None
        finally:
            os.unlink(f.name)
        if r.returncode != 0 or not all(f.exists() for f in files.values()):
            tail = (r.stderr or r.stdout).strip().splitlines()[-1:] or [f"exit {r.returncode}"]
            print(f"{p.id}: companions not made (maptool: {tail[0]})")
            return None
        print(f"{p.id}: companions made in {folder.name}/")
    base = p.source.parent if p.kind == "mosaic" else out
    return {k: os.path.relpath(v, base) for k, v in files.items()}


def embed(jpeg: Path, d: dict) -> None:
    """The coordinates put in the picture's JPEG too, if it is the same size."""
    from PIL import Image

    if not jpeg.exists():
        return
    if Image.open(jpeg).size != (d["width"], d["height"]):
        print(f"{jpeg.name}: not the size of its TIFF; coordinates not put in it")
        return
    try:
        moon_xmp.embed(jpeg, d)
    except ValueError as e:
        print(f"Coordinates not put in the JPEG: {e}")


def place_run(src: Path, run: dict) -> dict | None:
    """One mosaic's coordinates by itself, as moon_finish.py wants them when
    it is first made: None if its craters can't place it."""
    if not run.get("first_tile"):
        return None
    mid = run["first_tile"] + (run["last_tile"] - run["first_tile"]) / 2
    p = Piece(src.parent.name, "mosaic", src, "", mid)
    p.face = facing(mid)
    if not p.face:
        return None
    load(p)
    try:
        orient(p)
    except ValueError as e:
        print(e)
        return None
    by_rims(p)
    return selenographic(p) if p.placed else None


def write_selenographic(pieces: list[Piece], data: Path, out: Path, with_companions: bool = True,
                        redo: bool = False) -> None:
    """Each mosaic's in its run's processing/finish.json; the DWARF
    images' in Composite/selenographic.json, by journal key (else file
    name), in the pixels of the image named. Each with its companions,
    when they could be made."""
    tool = maptool() if with_companions else None
    sj = out / "selenographic.json"
    before = json.loads(sj.read_text()).get("images", {}) if sj.exists() else {}
    dwarf = {}
    for p in pieces:
        d = selenographic(p)
        key = p.journal or f"file:{p.source.name}"
        if with_companions:
            c = companions(p, d, data, out, tool, redo)
        elif p.kind == "mosaic":
            fj = p.source.parent / "processing" / "finish.json"
            c = json.loads(fj.read_text()).get("companions") if fj.exists() else None
        else:
            c = before.get(key, {}).get("companions")
        if p.kind == "mosaic":
            mf.note_finish(p.source.parent, selenographic=d, companions=c)
            embed(p.source.with_suffix(".jpg"), d)
        else:
            dwarf[key] = {"image": p.source.name, **d, **({"companions": c} if c else {})}
    sj.write_text(json.dumps(
        {"made": dt.datetime.now(HOME_TZ).strftime("%Y-%m-%d %H:%M"), "images": dwarf}, indent=1) + "\n")
    print(f"Coordinates: {sum(p.kind == 'mosaic' for p in pieces)} runs' finish.json, "
          f"{len(dwarf)} DWARF images in {out / 'selenographic.json'}")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("data", type=Path)
    ap.add_argument("--radius", type=int, default=1600, help="the Moon's radius on the composite, pixels")
    ap.add_argument("--companions", action="store_true", help="make the maptool render and elevation images")
    ap.add_argument("--redo-companions", action="store_true", help="make every image's companions again (implies --companions)")
    args = ap.parse_args()
    data = args.data.expanduser().resolve()
    R = args.radius
    size = 2 * R + 2 * int(0.03 * R)
    pieces, base_name = discover(data)
    ok = []
    for p in pieces:
        if not p.time:
            print(f"{p.id}: no time; left out")
            continue
        p.face = facing(p.time)
        if not p.face:
            sys.exit("No site (config/site.local.toml): the ephemeris needs it.")
        try:
            load(p)
            orient(p)
        except Exception as e:  # noqa: BLE001 - one bad piece shouldn't stop the rest
            print(f"{p.id}: left out ({e})")
            continue
        project(p, R, size)
        ok.append(p)
        lib = p.face.libration
        print(f"{p.id}: {p.camera}, {p.face.lit_percent:.0f}% lit, {'waxing' if p.face.waxing else 'waning'}, "
              f"libration {lib[0]:+.1f}° {lib[1]:+.1f}°, r {p.circle[2]:.0f} px, north {p.north:.1f}° ({p.north_how})")
    placed = place(ok, R, size, maptool())
    for p in placed:
        for n in p.notes:
            print(f"{p.id}: {n}")
    ok = placed
    base = next((p for p in ok if p.run == base_name), None) or max(ok, key=lambda p: p.face.lit_percent)
    manifest = data / "Composite" / "pieces.json"
    fill_names = json.loads(manifest.read_text()).get("base_fill", []) if manifest.exists() else []
    fill_base(base, [p for p in ok if p.run in fill_names and p is not base], R)
    out = data / "Composite"
    out.mkdir(exist_ok=True)
    write_selenographic(ok, data, out, args.companions or args.redo_companions, args.redo_companions)
    for lighting, waxing in (("waxing", True), ("waning", False)):
        group = [p for p in ok if p is not base and p.blend and p.face.waxing == waxing]
        if not group:
            continue
        doc = build(lighting, base, group, R, size, out)
        used = [e for e in doc["pieces"]]
        print(f"\n{lighting}: {len(used)} pieces show — " + ", ".join(f"{e['id']} {e['share_of_disc']:.0%}" for e in used))
    print(f"Wrote {out}")


if __name__ == "__main__":
    main()
