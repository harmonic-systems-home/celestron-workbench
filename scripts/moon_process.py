#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy>=1.26", "tifffile>=2024.1", "imagecodecs>=2024.1", "scipy>=1.11",
#                 "opencv-python-headless>=4.9", "pillow>=10", "astropy>=6.0"]
# ///
"""Turns a Moon mosaic session into one image (ADR 0019, step 6).

    moon_process.py <session folder> [--stacker rust|pss|quick] [--stitcher rust|hugin]
                    [--pss PATH] [--hugin DIR] [--reference IMAGE ...]

1. Stack each captured tile's SER with this project's stacker (rust/crates/
   moon-stack, ADR 0023): the sharpest quarter of the recorded frames round
   each point, the air's distortion followed. --stacker pss uses Planetary
   System Stacker in Surface mode; quick, a simple stack here.
   With --reference (any picture of the Moon that night: a DWARF 3 shot,
   another mosaic), each tile is first found in the picture by its craters,
   and that place stands in for the log's: for runs whose log was far off
   (before tracking, 2026-11-19 and -20) or whose tiles barely overlap.
   --leave-out drops tiles by id that still land wrong.
2. Stitch with this project's stitcher (rust/crates/moon-stitch, ADR 0024).
   --stitcher hugin, or --reference, uses Hugin's command-line tools: each tile seeded where the session
   log says it was (encoders and calibration, in the camera's own pixels);
   cpfind finds control points only between tiles that overlap there, and
   autooptimiser refines positions only. The mosaic is in the camera's
   orientation and scale, centred on the Moon.
3. Balance a colour camera's channels (its raw green runs strong), so the
   lit Moon comes out grey.
4. Turn it to the sky's view, altitude up: the calibration's camera turn and
   mirroring (a star diagonal) undone, to the nearest quarter turn.
5. Write <session>/Moon_<session name>.tif, 16 bits per channel, and the
   numbers above to processing/stitch.json. Work files go in
   <session>/processing/; stacked tiles there are reused on a second run.
6. Run moon_finish.py on the session: the capture moved into captures/, a
   JPEG beside the TIFF, report.pdf, and the run log brought up to date.

The capture (the tile SERs, session.ndjson, log.txt, run-record.json) is
read from <session>/captures/, or from <session> itself as the app writes it.

Reads session.ndjson (written by the app): the last plan line, and for each
tile the last line about it.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np

# The numbers this run prints, for the report (processing/stitch.json).
REPORT: dict = {}
import tifffile

HUGIN_DEFAULT = "/Applications/Hugin/tools_mac"
PSS_DEFAULT = "~/venvs/pss/bin/PlanetarySystemStacker"
# This project's own stacker (rust/crates/moon-stack), built by moon-process.sh.
RUST_STACKER = Path(__file__).resolve().parent.parent / "rust/target/release/cwb-moon-stack"
RUST_STITCHER = RUST_STACKER.with_name("cwb-moon-stitch")  # rust/crates/moon-stitch


# Session log ----------------------------------------------------------------


def load_session(folder: Path) -> tuple[dict, list[dict]]:
    """The last plan and every finished shot of each tile since (a tile shot
    again has a video of its own since 2026-12-22; choose_shots picks one).
    Before that a shot again reused the name: the last of those counts."""
    plan = None
    shots: dict[int, list[dict]] = {}
    with open(folder / "session.ndjson") as f:
        for line in f:
            if not line.strip():
                continue
            r = json.loads(line)
            if r.get("type") == "plan":
                plan = r
                shots = {}
            elif r.get("type") == "tile" and r.get("state") == "done":
                same = [o for o in shots.get(r["id"], []) if o.get("file") != r.get("file")]
                shots[r["id"]] = same + [r]
    if plan is None:
        sys.exit(f"No plan in {folder / 'session.ndjson'}.")
    planned = {t["id"]: t for t in plan["tiles"]}
    tiles = []
    for tid, r in ((t, r) for t, rs in sorted(shots.items()) for r in rs):
        center = r.get("measured") or planned[tid]["center"]
        p = planned[tid]["center"]
        tiles.append({
            "id": tid, "file": r["file"], "center": (center["x"], center["y"]),
            "logged": (center["x"], center["y"]), "planned": (p["x"], p["y"]),
            "start": r.get("start", ""),
            # The app saves only the sharpest frames (since 2026-12-02):
            # the share of the saved ones that is the recorded's quarter.
            "share": min(1.0, 0.25 * (r.get("captured") or r.get("frames") or 1) / max(1, r.get("frames") or 1)),
        })
    return plan, tiles


def recalibrate(log: Path, out: Path, scale: float, turn: float) -> None:
    """The session log as it would be had Orient Camera measured this scale
    (arcsec a pixel) and turn (degrees): the places, which the app works out
    from the mount through the calibration, move with it. The log itself is
    the capture's record and stays as it is."""
    lines = []
    move = None
    for line in log.read_text().splitlines():
        if not line.strip():
            continue
        r = json.loads(line)
        if r.get("type") == "plan":
            c = r["calibration"]
            old = np.array([[c["a"], c["b"]], [c["c"], c["d"]]])
            t = math.radians(turn - c["rotationDeg"])
            k = c["arcsecPerPixel"] / scale
            for way in (t, -t):
                move = k * np.array([[math.cos(way), -math.sin(way)], [math.sin(way), math.cos(way)]])
                new = move @ old
                # Which way the angle runs depends on the mirroring; the
                # app's CameraCalibration.rotationDeg is atan2(b, -a).
                got = math.degrees(math.atan2(new[0, 1], -new[0, 0]))
                if abs((got - turn + 180) % 360 - 180) < 1e-3:
                    break
            else:
                sys.exit("Couldn't apply --camera to this calibration.")
            c.update(a=new[0, 0], b=new[0, 1], c=new[1, 0], d=new[1, 1], arcsecPerPixel=scale, rotationDeg=turn)
            r["moonRadiusPixels"] *= k
            for tile in r["tiles"]:
                tile["center"] = moved(move, tile["center"])
        elif r.get("type") == "tile" and r.get("measured") and move is not None:
            r["measured"] = moved(move, r["measured"])
        lines.append(json.dumps(r))
    out.write_text("\n".join(lines) + "\n")


def moved(m: np.ndarray, p: dict) -> dict:
    x, y = m @ (p["x"], p["y"])
    return {"x": float(x), "y": float(y)}


# SER and stacking -------------------------------------------------------------


def read_ser(path: Path) -> tuple[np.ndarray, int]:
    """All frames (n, height, width) and the SER colour ID."""
    with open(path, "rb") as f:
        header = f.read(178)
        color_id, little, width, height, depth, count = np.frombuffer(
            header[18:42], dtype="<i4"
        )
        dtype = np.uint8 if depth <= 8 else ("<u2" if little else ">u2")
        frames = np.fromfile(f, dtype=dtype, count=count * width * height)
    return frames.reshape(count, height, width), int(color_id)


def luminance(raw: np.ndarray, color_id: int) -> np.ndarray:
    """Float image; a Bayer frame smoothed with a 3×3 kernel, which mixes each
    pixel's colours into a luminance at full resolution."""
    img = raw.astype(np.float32)
    if color_id < 8:
        return img
    k = np.array([1, 2, 1], dtype=np.float32) / 4
    p = np.pad(img, 1, mode="edge")
    rows = k[0] * p[:-2] + k[1] * p[1:-1] + k[2] * p[2:]
    return k[0] * rows[:, :-2] + k[1] * rows[:, 1:-1] + k[2] * rows[:, 2:]


def sharpness(img: np.ndarray) -> float:
    """Mean squared gradient over the lit part, as the app's focus measure."""
    gx = img[1:-1, 2:] - img[1:-1, :-2]
    gy = img[2:, 1:-1] - img[:-2, 1:-1]
    lit = img[1:-1, 1:-1] > 0.1 * img.max()
    return float(((gx**2 + gy**2)[lit]).mean()) if lit.any() else 0.0


def shift_between(a: np.ndarray, b: np.ndarray) -> tuple[float, float]:
    """(dy, dx): where a's content lies in b, by phase correlation with a Hann
    window, to a fraction of a pixel. The finest detail (sensor noise, which
    phase correlation would otherwise weigh as much as the craters) is
    damped first."""
    h, w = a.shape
    win = np.outer(np.hanning(h), np.hanning(w)).astype(np.float32)
    fa = np.fft.rfft2((a - a.mean()) * win)
    fb = np.fft.rfft2((b - b.mean()) * win)
    cross = fb * np.conj(fa)
    ky = np.fft.fftfreq(h)[:, None]
    kx = np.fft.rfftfreq(w)[None, :]
    smooth = np.exp(-2 * (np.pi * 2.0) ** 2 * (ky**2 + kx**2))  # a 2-pixel Gaussian
    corr = np.fft.irfft2(cross / (np.abs(cross) + 1e-9) * smooth, s=a.shape)
    y, x = np.unravel_index(np.argmax(corr), corr.shape)

    def refine(c_minus: float, c0: float, c_plus: float) -> float:
        d = c_minus - 2 * c0 + c_plus
        return 0.5 * (c_minus - c_plus) / d if d < 0 else 0.0

    dy = y + refine(corr[y - 1, x], corr[y, x], corr[(y + 1) % h, x])
    dx = x + refine(corr[y, x - 1], corr[y, x], corr[y, (x + 1) % w])
    if dy > h / 2:
        dy -= h
    if dx > w / 2:
        dx -= w
    return float(dy), float(dx)


def shifted(img: np.ndarray, dy: float, dx: float) -> np.ndarray:
    """img moved by (dy, dx), by the Fourier shift theorem, with the edges
    padded by reflection so nothing wraps round. Same size as img."""
    m = int(math.ceil(max(abs(dy), abs(dx)))) + 2
    p = np.pad(img, m, mode="reflect")
    h, w = p.shape
    ky = np.fft.fftfreq(h)[:, None]
    kx = np.fft.rfftfreq(w)[None, :]
    f = np.fft.rfft2(p) * np.exp(-2j * np.pi * (ky * dy + kx * dx))
    return np.fft.irfft2(f, s=p.shape)[m:-m, m:-m].astype(np.float32)


def lit_fraction(img: np.ndarray, top: float) -> float:
    """How much of the frame is Moon: 4×-binned (to quiet the noise) pixels
    above 6% of full scale."""
    h, w = (img.shape[0] // 4) * 4, (img.shape[1] // 4) * 4
    binned = img[:h, :w].reshape(h // 4, 4, w // 4, 4).mean(axis=(1, 3))
    return float((binned > 0.06 * top).mean())


def quick_stack(ser: Path, share: float = 0.25) -> np.ndarray:
    """The sharpest `share` of the frames (at least 5; the recorded
    video's quarter when the app saved only the sharpest), aligned to the one
    nearest the video's middle (so the tile stays where the log put it) and
    averaged; a frame whose shift is out of line with the rest (a mismatch)
    is left out. A tile with almost no Moon in it (nothing to align on) is
    averaged as it is. The frame's size, 16-bit."""
    raw, color_id = read_ser(ser)
    top = 255.0 if raw.dtype == np.uint8 else 65535.0
    frames = [luminance(f, color_id) for f in raw]
    scores = np.array([sharpness(f) for f in frames])
    keep = min(len(frames), max(5, round(share * len(frames))))
    best = sorted(np.argsort(scores)[::-1][:keep])
    ref = min(best, key=lambda i: abs(i - (len(frames) - 1) / 2))
    if lit_fraction(frames[ref], top) < 0.02:
        shifts = {i: np.zeros(2) for i in best}
    else:
        shifts = {i: np.array(shift_between(frames[ref], frames[i])) for i in best}
    middle = np.median(np.array(list(shifts.values())), axis=0)
    limit = max(3.0, 0.02 * min(frames[ref].shape))
    kept = [i for i in best if np.hypot(*(shifts[i] - middle)) <= limit] or [ref]
    total = np.zeros_like(frames[ref])
    for i in kept:
        total += shifted(frames[i], *(-shifts[i]))
    mean = total / len(kept)
    return np.clip(mean / top * 65535, 0, 65535).astype(np.uint16)


def pss_stack(pss: str, ser: Path, out: Path, share: float = 0.25) -> bool:
    """Planetary System Stacker in Surface mode; it writes <stem>_pss.tiff,
    or nothing (and still exits 0) when it finds too little to align on."""
    result = ser.with_name(ser.stem + "_pss.tiff")
    subprocess.run(
        [pss, "-m", "Surface", "--out_format", "tiff", "-s", str(max(1, min(100, round(share * 100)))), str(ser)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.STDOUT,
    )
    if not result.exists():
        return False
    shutil.move(result, out)
    return True


def rust_stack(ser: Path, out: Path, share: float = 0.25) -> bool:
    """This project's own stacker: the frame's full size, no border."""
    r = subprocess.run([RUST_STACKER, ser, out, "--share", f"{share:.4f}", "--detail", out.with_suffix(".json")], capture_output=True, text=True)
    if r.returncode:
        print(f"\n  {ser.name}: {r.stderr.strip()}")
        out.unlink(missing_ok=True)
    return r.returncode == 0


def choose_shots(stacked: list[tuple[dict, Path]]) -> list[tuple[dict, Path]]:
    """One shot of each tile, as the Rust stitcher chooses (session.rs
    choose): the latest, unless an earlier one has clearly more Moon (the
    stacker's alignment places), as when a shot again at the limb caught
    only sky (2026-12-22)."""
    by_id: dict[int, list[tuple[dict, Path]]] = {}
    for t, p in stacked:
        by_id.setdefault(t["id"], []).append((t, p))
    out = []
    for tid, shots in by_id.items():
        if len(shots) == 1:
            out.append(shots[0])
            continue
        def places(p: Path) -> float | None:
            j = p.with_suffix(".json")
            return json.loads(j.read_text()).get("places") if j.exists() else None
        pl = [places(p) for _, p in shots]
        latest = len(shots) - 1
        best = max(range(len(shots)), key=lambda k: (pl[k] if pl[k] is not None else -1, k))
        pick = best if pl[latest] is not None and pl[best] and pl[latest] < 0.9 * pl[best] else latest
        print(f"  Tile {tid}: shot {pick + 1} of {len(shots)} used (alignment places: {pl}).")
        REPORT.setdefault("shots_chosen", []).append(f"tile {tid}: shot {pick + 1} of {len(shots)}")
        out.append(shots[pick])
    return out


def frames_stacked(tile: int, out: Path) -> dict | None:
    """How many of a tile's frames the Rust stacker used, as it wrote beside
    the stacked tile; None for a tile stacked before it did (2026-12-20)."""
    p = out.with_suffix(".json")
    f = json.loads(p.read_text()).get("frames") if p.exists() else None
    return {"tile": tile, **f} if f else None


# Placement from the images ---------------------------------------------------


def box_blur(img: np.ndarray, r: int) -> np.ndarray:
    """A (2r+1)-square mean, edges clamped; twice is near a Gaussian."""
    p = np.pad(img, r, mode="edge")
    c = np.cumsum(np.cumsum(p, axis=0), axis=1)
    c = np.pad(c, ((1, 0), (1, 0)))
    k = 2 * r + 1
    return (c[k:, k:] - c[:-k, k:] - c[k:, :-k] + c[:-k, :-k]) / (k * k)


def detail(path: Path, step: int) -> tuple[np.ndarray, np.ndarray]:
    """A stacked tile, every step-th pixel, band-passed (craters and the
    limb, not the glow or a cloud's gradient); and where it has data."""
    img = tifffile.imread(path).astype(np.float32)
    if img.ndim == 3:
        covered = img[..., -1] > 0 if img.shape[2] in (2, 4) else np.ones(img.shape[:2], bool)
        img = img[..., : min(3, img.shape[2])].mean(axis=2)
    else:
        covered = np.ones(img.shape, bool)
    h, w = (img.shape[0] // step) * step, (img.shape[1] // step) * step
    small = img[:h, :w].reshape(h // step, step, w // step, step).mean(axis=(1, 3))
    cov = covered[:h, :w].reshape(h // step, step, w // step, step).all(axis=(1, 3))
    band = (box_blur(box_blur(small, 1), 1) - box_blur(box_blur(small, 6), 6)) * cov
    # Less the sensor's row and column pattern, which every tile shares and
    # which would otherwise match best at no shift or straight along a row.
    for axis in (0, 1):
        n = np.maximum(cov.sum(axis=axis, keepdims=True), 1)
        band = (band - band.sum(axis=axis, keepdims=True) / n) * cov
    return band, cov


def overlap_match(a, ca, b, cb, dy: int, dx: int, min_share: float) -> float | None:
    """NCC of b against a where b's pixel (y, x) is a's (y + dy, x + dx),
    over the part both cover; None if that's too small or featureless."""
    h, w = a.shape
    y0, y1 = max(0, dy), min(h, h + dy)
    x0, x1 = max(0, dx), min(w, w + dx)
    if y1 - y0 < 8 or x1 - x0 < 8:
        return None
    pa, pb = a[y0:y1, x0:x1], b[y0 - dy : y1 - dy, x0 - dx : x1 - dx]
    m = ca[y0:y1, x0:x1] & cb[y0 - dy : y1 - dy, x0 - dx : x1 - dx]
    if m.sum() < min_share * h * w:
        return None
    va, vb = pa[m] - pa[m].mean(), pb[m] - pb[m].mean()
    den = np.sqrt((va * va).sum() * (vb * vb).sum())
    if den <= 0 or min(va.std(), vb.std()) < 1.0:
        return None
    return float((va * vb).sum() / den)


def masked_ncc_map(a, ma, b, mb, min_share: float) -> np.ndarray:
    """The correlation of b against a at every shift (no wrap-around),
    counting only pixels both cover; -1 where the overlap is under
    `min_share` of a frame. Index [dy, dx] (mod the padded size) means b's
    pixel (y, x) is a's (y + dy, x + dx)."""
    h, w = a.shape
    H, W = 2 * h, 2 * w
    F = lambda x: np.fft.rfft2(x, s=(H, W))
    def corr(fa, fb):  # sum over x of A(x + d) B(x)
        return np.fft.irfft2(fa * np.conj(fb), s=(H, W))
    ma, mb = ma.astype(np.float32), mb.astype(np.float32)
    a, b = a * ma, b * mb
    fa, fa2, fma = F(a), F(a * a), F(ma)
    fb, fb2, fmb = F(b), F(b * b), F(mb)
    n = corr(fma, fmb)
    sa, sb = corr(fa, fmb), corr(fma, fb)
    num = corr(fa, fb) - sa * sb / np.maximum(n, 1)
    va = corr(fa2, fmb) - sa * sa / np.maximum(n, 1)
    vb = corr(fma, fb2) - sb * sb / np.maximum(n, 1)
    out = num / np.sqrt(np.maximum(va * vb, 1e-6))
    out[n < min_share * h * w] = -1
    return out


# How far (full-resolution pixels) a pair's match may be from the shift the
# log gives: about 120″ on the ASI482MC, 60″ on the ASI662MC.
LOG_WINDOW_PX = 200


def place_by_images(stacked: list[tuple[dict, Path]], step: int = 4) -> tuple[dict[int, tuple[float, float]], int]:
    """Where each tile really was, from the images alone: every pair of tiles
    is correlated at every shift (counting only their overlap), the best
    shift kept if it correlates well and refined at finer scale; then the
    positions that best fit all good matches. The images fix only where
    the tiles are against each other, so the whole is shifted to agree with
    the log on most tiles. A tile matched to nothing keeps its logged
    place. Returns {id: (x, y)} and the matches used."""
    tiles = [t for t, _ in stacked]
    coarse = [detail(p, step) for _, p in stacked]
    # Sky alone (under 0.3% of the frame Moon) has nothing to match: its noise
    # and glow matched falsely (2026-11-25_20-03: tile 56, 489″ off). Such a
    # tile keeps its logged place.
    lum = []
    for _, p in stacked:
        img = tifffile.imread(p).astype(np.float32)
        lum.append(img[..., : min(3, img.shape[2])].mean(axis=2) if img.ndim == 3 else img)
    top = max(float(np.percentile(a, 99.5)) for a in lum)
    sky = {q for q, a in enumerate(lum) if lit_fraction(a, top) < 0.003}
    del lum
    fine_step = 2
    fine = [detail(p, fine_step) for _, p in stacked]
    n = len(tiles)
    links = []  # (i, j, dy, dx, score): tile j's centre less tile i's, full pixels
    for i in range(n):
        a, ca = coarse[i]
        if i in sky or a[ca].std() < 1:
            continue
        h, w = a.shape
        for j in range(i + 1, n):
            b, cb = coarse[j]
            if j in sky or b[cb].std() < 1:
                continue
            # Only tiles the log puts near enough to overlap (it is right to
            # a fraction of a frame), and any shift between them searched.
            lx = tiles[j]["logged"][0] - tiles[i]["logged"][0]
            ly = tiles[j]["logged"][1] - tiles[i]["logged"][1]
            if abs(lx) > 1.3 * w * step or abs(ly) > 1.3 * h * step:
                continue
            m = masked_ncc_map(a, ca, b, cb, 0.06)
            # Two tiles on one spot match on the sensor's fixed pattern alone:
            # not near zero shift.
            m[:6, :6] = m[:6, -6:] = m[-6:, :6] = m[-6:, -6:] = -1
            # Only shifts near the log's: since the tracking and the goto-
            # measured scale (2026-11-26) the log is right to about a minute
            # of arc. Searched everywhere, a crescent's limb and craters
            # matched falsely up to ~950″ away and scrambled both
            # 2026-12-15 runs, whose logged places alone made a clean Moon.
            sy_ = np.arange(m.shape[0]); sy_ = np.where(sy_ > m.shape[0] // 2, sy_ - m.shape[0], sy_)
            sx_ = np.arange(m.shape[1]); sx_ = np.where(sx_ > m.shape[1] // 2, sx_ - m.shape[1], sx_)
            win = max(tiles[i].get("window", LOG_WINDOW_PX), tiles[j].get("window", LOG_WINDOW_PX))
            near = (np.abs(sy_[:, None] * step - ly) <= win) & (np.abs(sx_[None, :] * step - lx) <= win)
            m = np.where(near, m, -1)
            y, x = np.unravel_index(np.argmax(m), m.shape)
            if m[y, x] < 0.5:
                continue
            dy = y - m.shape[0] if y > m.shape[0] // 2 else y
            dx = x - m.shape[1] if x > m.shape[1] // 2 else x
            # Refine at the finer scale, a few pixels each way.
            fa, fca = fine[i]
            fb, fcb = fine[j]
            k = step // fine_step
            best = None
            for ddy in range(-k, k + 1):
                for ddx in range(-k, k + 1):
                    sc = overlap_match(fa, fca, fb, fcb, dy * k + ddy, dx * k + ddx, 0.05)
                    if sc is not None and (best is None or sc > best[0]):
                        best = (sc, dy * k + ddy, dx * k + ddx)
            if best and best[0] > 0.5:
                # b's pixel (y, x) is a's (y + dy, x + dx): b's centre is a's + (dx, dy).
                links.append((i, j, best[1] * fine_step, best[2] * fine_step, best[0]))
    if not links:
        return {t["id"]: t["logged"] for t in tiles}, 0
    count = np.zeros(n, int)
    adj: dict[int, list[int]] = {}
    for i, j, *_ in links:
        count[i] += 1
        count[j] += 1
        adj.setdefault(i, []).append(j)
        adj.setdefault(j, []).append(i)
    anchor = int(np.argmax(count))
    reach, frontier = {anchor}, [anchor]
    while frontier:
        q = frontier.pop()
        for r in adj.get(q, []):
            if r not in reach:
                reach.add(r)
                frontier.append(r)
    idx = {q: c for c, q in enumerate(sorted(reach))}
    used = [l for l in links if l[0] in reach and l[1] in reach]
    links_found = len(links)
    for _ in range(len(used)):  # least squares, dropping matches that disagree
        rows = len(used) + 1
        A = np.zeros((rows, len(idx)))
        bx, by, wts = np.zeros(rows), np.zeros(rows), np.ones(rows)
        for r, (i, j, dy, dx, sc) in enumerate(used):
            A[r, idx[j]], A[r, idx[i]] = 1, -1
            bx[r], by[r], wts[r] = dx, dy, sc
        A[-1, idx[anchor]] = 1
        wts[-1] = 100
        sw = np.sqrt(wts)
        px = np.linalg.lstsq(A * sw[:, None], bx * sw, rcond=None)[0]
        py = np.linalg.lstsq(A * sw[:, None], by * sw, rcond=None)[0]
        res = [math.hypot(px[idx[j]] - px[idx[i]] - dx, py[idx[j]] - py[idx[i]] - dy) for i, j, dy, dx, _ in used]
        # A false match (the Moon's texture repeats) disagrees by tens of
        # pixels; the true ones by a few (the field turning a little as the
        # Moon crosses the sky). Drop the worst first, one round at a time.
        limit = max(25.0, 4 * float(np.median(res)))
        worst = int(np.argmax(res))
        if res[worst] <= limit:
            break
        used = [l for k, l in enumerate(used) if k != worst]
    sx = float(np.median([px[idx[q]] - tiles[q]["logged"][0] for q in idx]))
    sy = float(np.median([py[idx[q]] - tiles[q]["logged"][1] for q in idx]))
    out = {}
    for q, t in enumerate(tiles):
        out[t["id"]] = (float(px[idx[q]]) - sx, float(py[idx[q]]) - sy) if q in idx else t["logged"]
    # The log is right to about half a frame; a tile the images put far
    # beyond that was matched falsely (a limb's curve matches itself all
    # along: 2026-11-25_20-03 tile 58, 977″ off), and keeps its logged place.
    offs = {q: math.hypot(out[tiles[q]["id"]][0] - tiles[q]["logged"][0], out[tiles[q]["id"]][1] - tiles[q]["logged"][1]) for q in idx}
    limit = max(1.5 * coarse[0][0].shape[0] * step, 4 * float(np.median(list(offs.values()))))
    far = sorted(tiles[q]["id"] for q, d in offs.items() if d > limit)
    for q, d in offs.items():
        if d > limit:
            out[tiles[q]["id"]] = tiles[q]["logged"]
    placed = len(idx) - len(far)
    print(f"  {links_found} pairs matched; {len(used)} agree; {placed} of {n} tiles placed by them.")
    if sky:
        print(f"  Sky alone (not matched): tiles {', '.join(str(tiles[q]['id']) for q in sorted(sky))}.")
    if far:
        print(
            "  Matched far from the log (false matches), placed from the log: "
            + ", ".join(f"tile {tiles[q]['id']} ({d:.0f} px)" for q, d in sorted(offs.items()) if d > limit)
            + f" (limit {limit:.0f} px).")
    REPORT.update(
        pairs_matched=links_found, pairs_agree=len(used), tiles_placed_by_images=placed,
        sky_tiles=sorted(tiles[q]["id"] for q in sky), far_from_log=far,
        unmatched=sorted(set(far) | {t["id"] for q, t in enumerate(tiles) if q not in idx and q not in sky}))
    return out, len(used)


def moon_view(img: np.ndarray, scale: float):
    """An 8-bit, brightness-levelled view at scale, for matching craters
    across pictures, and where it shows the Moon."""
    import cv2
    from scipy import ndimage as nd

    small = cv2.resize(img, None, fx=scale, fy=scale, interpolation=cv2.INTER_AREA if scale < 1 else cv2.INTER_CUBIC)
    on = small > 0.05 * np.percentile(small, 99.9)
    x = np.where(on, small / (nd.gaussian_filter(small, 12) + 1e-3 * small.max()), 0)
    if on.sum() > 500:
        x = np.clip(x / max(float(np.percentile(x[on], 99.5)), 1e-6), 0, 1)
    return (x * 255).astype(np.uint8), (on * 255).astype(np.uint8)


def read_picture(path: Path) -> np.ndarray:
    """A reference picture's brightness, whatever its format."""
    s = path.suffix.lower()
    if s in (".tif", ".tiff"):
        a = tifffile.imread(path).astype(np.float32)
        if a.ndim == 3:
            a = a[..., : 3 if a.shape[2] >= 3 else 1].mean(axis=2)
        return a
    if s == ".fits":
        from astropy.io import fits

        a = fits.getdata(path).astype(np.float32)
        return a.mean(axis=0) if a.ndim == 3 else a
    from PIL import Image

    return np.asarray(Image.open(path).convert("L"), np.float32)


def place_by_reference(stacked: list[tuple[dict, Path]], plan: dict, refs: list[Path],
                       sky: set[int]) -> dict[int, tuple[float, float, float]]:
    """Each tile found in reference pictures of the Moon by its craters: its
    place (the plan's pixels) and roll (degrees). The tiles' turn and scale
    in the picture are all alike, which fixes how the picture lies against
    the plan; each picture's places are shifted to agree with the log on
    the median, and a later picture only adds tiles an earlier one missed.
    Returns {id: (x, y, roll)}."""
    import cv2

    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import moon_finish as mf

    sift, bf = cv2.SIFT_create(40000), cv2.BFMatcher()
    lums = {}
    for t, p in stacked:
        if t["id"] in sky:
            continue
        a = tifffile.imread(p).astype(np.float32)
        lums[t["id"]] = a[..., : min(3, a.shape[2])].mean(axis=2) if a.ndim == 3 else a
    found: dict[int, tuple[float, float, float]] = {}
    tile_by_id = {t["id"]: t for t, _ in stacked}
    for ref in refs:
        img = read_picture(ref)
        circle = mf.limb_circle(img, np.ones(img.shape, bool))
        if not circle:
            print(f"  {ref.name}: no limb found; not used.")
            continue
        # The picture's pixels per the plan's, roughly: the plan's Moon size
        # is only as good as its calibration (2026-11-19: 9% small). The
        # tiles' matches then measure it.
        ratio = circle[2] / plan["moonRadiusPixels"]
        st = min(0.5, max(0.2, ratio))  # tiles matched at this scale of theirs
        fr, mr = moon_view(img, st / ratio)
        kr, dr = sift.detectAndCompute(fr, mr)
        hits = []  # (id, flip, turn, scale, centre in the plan's scale about the picture, craters)
        for tid, lum in lums.items():
            best = None
            for flip in (False, True):
                ft, mt = moon_view(lum[::-1] if flip else lum, st)
                kt, dt = sift.detectAndCompute(ft, mt)
                if dt is None or len(kt) < 8:
                    continue
                good = [m for m, n in (q for q in bf.knnMatch(dt, dr, k=2) if len(q) == 2) if m.distance < 0.8 * n.distance]
                if len(good) < 8:
                    continue
                M, inl = cv2.estimateAffinePartial2D(np.float32([kt[g.queryIdx].pt for g in good]),
                                                     np.float32([kr[g.trainIdx].pt for g in good]),
                                                     method=cv2.RANSAC, ransacReprojThreshold=2)
                if M is None:
                    continue
                n, sc = int(inl.sum()), math.hypot(M[0, 0], M[1, 0])
                if n >= 12 and 0.75 < sc < 1.33 and (best is None or n > best[-1]):
                    h, w = ft.shape
                    c = M @ np.array([w / 2, h / 2, 1.0]) / st  # the tile's centre, the plan's scale
                    best = (tid, flip, math.degrees(math.atan2(M[1, 0], M[0, 0])), sc, c, n)
            if best:
                hits.append(best)
        if len(hits) < 2:
            print(f"  {ref.name}: {len(hits)} tiles found; not used.")
            continue
        # The picture is mirrored against the camera or not, one way for all.
        flip = sum(h[1] for h in hits) * 2 > len(hits)
        hits = [h for h in hits if h[1] == flip]
        turns = np.array([h[2] for h in hits])
        turn = float(np.median(turns))
        size = float(np.median([h[3] for h in hits]))
        # A tile turned or sized unlike the rest matched falsely.
        hits = [h for h in hits if abs(h[2] - turn) < 3 and abs(h[3] / size - 1) < 0.03]
        # The picture's frame in the plan's: undo the turn, then the mirror.
        c, s_ = math.cos(math.radians(-turn)), math.sin(math.radians(-turn))
        pts = {}
        for tid, _, tturn, _, cen, n in hits:
            cen = cen / size  # the plan's scale, as the matches measured it
            x, y = c * cen[0] - s_ * cen[1], s_ * cen[0] + c * cen[1]
            if flip:
                y = -y
            roll = tturn - turn
            pts[tid] = (x, y, -roll if flip else roll, n)
        # A false match lands far from where the other tiles say it should,
        # against the log's spacing: dropped if the log's place, shifted by
        # the median, is further off than the log could be.
        sx = float(np.median([pts[t][0] - tile_by_id[t]["logged"][0] for t in pts]))
        sy = float(np.median([pts[t][1] - tile_by_id[t]["logged"][1] for t in pts]))
        if found:  # agree with the tiles an earlier picture placed
            common = [t for t in pts if t in found]
            if common:
                sx = float(np.median([pts[t][0] - found[t][0] for t in common]))
                sy = float(np.median([pts[t][1] - found[t][1] for t in common]))
        new = 0
        for tid, (x, y, roll, n) in pts.items():
            lx, ly = tile_by_id[tid]["logged"]
            if found and tid in found:
                continue
            if not found and math.hypot(x - sx - lx, y - sy - ly) > 0.6 * plan["frameWidth"]:
                continue
            found[tid] = (x - sx, y - sy, roll)
            new += 1
        print(f"  {ref.name}: {len(hits)} tiles found by their craters ({'mirrored' if flip else 'not mirrored'}, "
              f"turned {turn:+.1f}°, the plan's scale ×{size:.3f}); {new} placed by it.")
    REPORT.update(tiles_placed_by_reference=sorted(found), references=[r.name for r in refs])
    return found


def report_placement(tiles: list[dict], placed: dict[int, tuple[float, float]], arcsec: float, path: Path) -> None:
    """Each tile's place from the images against where the session log put
    it (the encoders and the Moon model) and where the plan wanted it."""
    lines = ["id,start,file,image_x,image_y,log_off_arcsec,log_dx_arcsec,log_dy_arcsec,plan_off_arcsec"]
    offs = []
    for t in sorted(tiles, key=lambda t: t["start"]):
        x, y = placed[t["id"]]
        lx, ly = t.get("mount", t["logged"])
        px, py = t["planned"]
        lo = math.hypot(x - lx, y - ly) * arcsec
        po = math.hypot(x - px, y - py) * arcsec
        offs.append((lo, po, t))
        lines.append(f"{t['id']},{t['start']},{t['file']},{x:.1f},{y:.1f},{lo:.0f},{(x-lx)*arcsec:.0f},{(y-ly)*arcsec:.0f},{po:.0f}")
    path.write_text("\n".join(lines) + "\n")
    # How the log's positions map onto the images' (a scale off shows as a
    # stretch that grows toward the edges).
    L = np.array([[*placed[t["id"]], *t.get("mount", t["logged"])] for t in tiles])
    X = np.c_[L[:, 2:], np.ones(len(L))]
    coef = np.linalg.lstsq(X, L[:, :2], rcond=None)[0]
    a2 = coef[:2].T  # image ≈ a2 · logged + t
    sx, sy = np.hypot(*a2[:, 0]), np.hypot(*a2[:, 1])
    turn = math.degrees(math.atan2(a2[1, 0], a2[0, 0]))
    print(f"  The images against the log: ×{sx:.3f} across, ×{sy:.3f} up and down, turned {turn:+.2f}°.")
    REPORT.update(scale_across=round(sx, 4), scale_up_down=round(sy, 4), turn_deg=round(turn, 2))
    lo = np.array([o[0] for o in offs])
    po = np.array([o[1] for o in offs])
    print(
        f"  From the images: log off by median {np.median(lo):.0f}″, worst {lo.max():.0f}″; "
        f"{(lo > 60).sum()} tiles over 60″. Plan off by median {np.median(po):.0f}″, worst {po.max():.0f}″."
    )
    print(f"  Each tile's offsets: {path}")
    REPORT.update(
        log_off_median_arcsec=round(float(np.median(lo))), log_off_worst_arcsec=round(float(lo.max())),
        tiles_over_60_arcsec=int((lo > 60).sum()),
        plan_off_median_arcsec=round(float(np.median(po))), plan_off_worst_arcsec=round(float(po.max())))


# Stitching --------------------------------------------------------------------


def hugin(tools: str, name: str, *args: str) -> None:
    subprocess.run(
        [os.path.join(tools, name), *args],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )


def stitch(
    tools: str, work: Path, stacked: list[tuple[dict, Path]], plan: dict, out: Path
) -> tuple[int, list[int]]:
    """Seeds, control points, positions, remap and blend; returns the number
    of control points kept and the tiles left at their seeds."""
    scale = plan["calibration"]["arcsecPerPixel"] / 3600  # degrees per pixel
    base = work / "seed.pto"
    hugin(tools, "pto_gen", "-p", "0", "-f", "1", "-o", str(base), *(str(p) for _, p in stacked))
    # pto_gen sorts the images by name: take its order from the project.
    by_stem = {p.stem: tile for tile, p in stacked}
    tiles = [by_stem[Path(name).stem] for name in image_names(base)]
    sets = [f"v={plan['frameWidth'] * scale:.8f}"]  # all the frame's size: one lens
    for i, tile in enumerate(tiles):
        cx, cy = tile["center"]
        sets += [f"y{i}={cx * scale:.8f}", f"p{i}={-cy * scale:.8f}", f"r{i}={tile.get('roll', 0.0):.4f}"]
    seeded = work / "seeded.pto"
    hugin(tools, "pto_var", "--set=" + ",".join(sets), "-o", str(seeded), str(base))
    # Positions only, the lens fixed; the tile nearest the Moon's centre (the
    # most detail) holds the frame.
    # With reference pictures, a tile they placed holds it, so the tiles
    # placed by overlaps alone share the pictures' frame, turn included.
    held = [i for i in range(len(tiles)) if "roll" in tiles[i]] or range(len(tiles))
    a = min(held, key=lambda i: math.hypot(*tiles[i]["center"]))
    hugin(tools, "pto_var", f"--opt=y,p,r,!y{a},!p{a},!r{a}", "-o", str(seeded), str(seeded))
    side = int(2.2 * plan["moonRadiusPixels"]) & ~1
    hugin(
        tools, "pano_modify", "-p", "0", f"--fov={side * scale:.8f}",
        f"--canvas={side}x{side}", "--ldr-compression=LZW", "-o", str(seeded), str(seeded),
    )
    cps = work / "cp.pto"
    hugin(tools, "cpfind", "--prealigned", "-o", str(cps), str(seeded))
    # The Moon's texture repeats enough to fool the matcher now and then (a
    # pair matched a whole tile off); the log's positions are good to a few
    # pixels, so a match far from where they put it is dropped.
    near = work / "near.pto"
    drop_far_matches(cps, near, scale, limit=max(30.0, 0.08 * plan["frameHeight"]))
    clean = work / "clean.pto"
    hugin(tools, "cpclean", "-o", str(clean), str(near))
    final = work / "final.pto"
    hugin(tools, "autooptimiser", "-n", "-o", str(final), str(clean))
    kept = sum(1 for line in open(final) if line.startswith("c "))
    # A tile the optimiser moved more than half a frame from where the log put
    # it was matched wrongly (or its group had nothing to hold it): reset.
    reset = []
    for i, (tile, (y, p, r)) in enumerate(zip(tiles, positions(final))):
        cx, cy = tile["center"]
        moved = math.hypot(y / scale - cx, -p / scale - cy)
        if moved > 0.5 * plan["frameHeight"] or abs(r) > 5:
            reset.append(tile["id"])
            sets = f"y{i}={cx * scale:.8f},p{i}={-cy * scale:.8f},r{i}={tile.get('roll', 0.0):.4f}"
            hugin(tools, "pto_var", "--set=" + sets, "-o", str(final), str(final))
    for old in [*work.glob("remap*.tif"), *work.glob("remap*.covered")]:
        old.unlink()
    hugin(tools, "nona", "-m", "TIFF_m", "-z", "LZW", "-o", str(work / "remap"), str(final))
    # Seams by the nearest-feature transform: enblend's default graph-cut
    # left one tile's share black, a hole in the middle of the Moon (the
    # 2026-11-26 ASI482MC run: every remap was whole). Not optimised: the
    # optimiser still dropped stretches the remaps covered (2026-11-25_20-03:
    # 2% of the disk, a notch in the limb and patches by it).
    # enblend refuses a remap the others cover almost wholly ("excessive
    # image overlap"; 2026-12-16_20-09: limb tiles masked to slivers 98.6–
    # 99.9% inside their neighbours), or finds no seam line for it
    # ("degenerate image/mask geometry"), or crashes on it (both with the
    # Rust stacker's untrimmed tiles, 2026-12-16_20-22): then the most
    # covered is left out and the blend tried again.
    while True:
        try:
            hugin(
                tools, "enblend", "--compression=LZW", "--primary-seam-generator=nearest-feature-transform",
                "--no-optimize",
                "-o", str(out), *sorted(str(p) for p in work.glob("remap*.tif")),
            )
            break
        except subprocess.CalledProcessError as e:
            refusals = (b"excessive image overlap", b"degenerate image/mask geometry")
            refused = e.returncode < 0 or any(m in (e.stderr or b"") for m in refusals)
            if not refused or not set_aside_most_covered(sorted(work.glob("remap*.tif"))):
                raise
    return kept, reset


def set_aside_most_covered(remaps: list[Path], least: float = 0.95) -> Path | None:
    """Renames to .covered the remap whose Moon the others cover most (at
    least `least` of it), for a blend enblend refused. Returns it, or None."""
    def placed(path: Path) -> tuple[int, int, np.ndarray]:
        with tifffile.TiffFile(path) as t:
            p = t.pages[0]
            alpha = p.asarray()[..., -1] > 0

            def at(tag: str, res: str) -> int:
                if tag not in p.tags:
                    return 0
                n, d = p.tags[tag].value
                rn, rd = p.tags[res].value
                return int(round(n / d * rn / rd))

            return at("XPosition", "XResolution"), at("YPosition", "YResolution"), alpha
    if len(remaps) < 2:
        return None
    items = {r: placed(r) for r in remaps}
    w = max(x + m.shape[1] for x, _, m in items.values())
    h = max(y + m.shape[0] for _, y, m in items.values())
    count = np.zeros((h, w), np.uint16)
    for x, y, m in items.values():
        count[y : y + m.shape[0], x : x + m.shape[1]] += m
    def covered(r: Path) -> float:
        x, y, m = items[r]
        return float((count[y : y + m.shape[0], x : x + m.shape[1]][m] > 1).mean()) if m.any() else 1.0
    worst = max(items, key=covered)
    share = covered(worst)
    if share < least:
        return None
    worst.rename(worst.with_suffix(".covered"))
    print(f"  enblend refused an overlap: {worst.name} is {share:.1%} covered by the others; left out of the blend.")
    REPORT.setdefault("left_out_of_blend", []).append(worst.name)
    return worst


def balance_colour(path: Path) -> tuple[float, float, float] | None:
    """Scales a colour mosaic's channels so the lit Moon's medians match (the
    Moon is near enough grey; a colour sensor's raw green runs strong), then
    all three together so the brightest (99.99th percentile) stays below full
    scale. Returns the gains, or None for a mono mosaic."""
    img = tifffile.imread(path)
    if img.ndim != 3 or img.shape[2] < 3:
        return None
    rgb = img[..., :3].astype(np.float32)
    covered = img[..., 3] > 0 if img.shape[2] > 3 else np.ones(img.shape[:2], bool)
    lum = rgb.mean(axis=2)
    lit = covered & (lum > 0.1 * np.percentile(lum[covered], 99.9))
    medians = np.array([np.median(rgb[..., c][lit]) for c in range(3)])
    gains = medians.max() / np.maximum(medians, 1.0)
    top = max(np.percentile(rgb[..., c][covered], 99.99) * gains[c] for c in range(3))
    gains *= min(1.0, 65535 * 0.98 / top)
    img[..., :3] = np.clip(rgb * gains, 0, 65535).astype(np.uint16)
    extras = ["unassalpha"] * (img.shape[2] - 3)
    tifffile.imwrite(
        path, img, photometric="rgb", extrasamples=extras or None, compression="lzw"
    )
    return tuple(float(g) for g in gains)


def to_sky_view(path: Path, cal: dict) -> str:
    """Turns and flips the mosaic (camera pixels) to the view on the sky:
    azimuth to the right, altitude up, unmirrored. The calibration maps sky
    offsets to pixel offsets, and a feature at pixel offset p is at sky
    offset -M⁻¹p, so the view is D·(-M⁻¹) with D flipping y (rows count
    down). Done to the nearest quarter turn, without resampling. Returns
    what was done."""
    m = np.array([[cal["a"], cal["b"]], [cal["c"], cal["d"]]], float)
    t = np.diag([1.0, -1.0]) @ -np.linalg.inv(m)
    t /= math.sqrt(abs(np.linalg.det(t)))
    swap = abs(t[0, 1]) > abs(t[0, 0])
    q = np.round(t[:, ::-1] if swap else t)  # the signs, after any swap
    snapped = np.array([[0, q[0, 0]], [q[1, 1], 0]]) if swap else q
    mirrored = np.linalg.det(t) < 0
    img = tifffile.imread(path)
    if swap:
        img = np.swapaxes(img, 0, 1)
    if q[0, 0] < 0:
        img = img[:, ::-1]
    if q[1, 1] < 0:
        img = img[::-1, :]
    img = np.ascontiguousarray(img)
    if img.ndim == 3 and img.shape[2] in (1, 2):  # grey (and alpha)
        extras = ["unassalpha"] * (img.shape[2] - 1)
        tifffile.imwrite(path, img, photometric="minisblack", extrasamples=extras or None, compression="lzw")
    elif img.ndim == 3:
        extras = ["unassalpha"] * (img.shape[2] - 3)
        tifffile.imwrite(path, img, photometric="rgb", extrasamples=extras or None, compression="lzw")
    else:
        tifffile.imwrite(path, img, compression="lzw")
    left = math.degrees(math.atan2(*(t @ np.linalg.inv(snapped))[[1, 0], 0]))
    return (
        f"{'unmirrored and ' if mirrored else ''}turned to altitude up "
        f"({'swapped, ' if swap else ''}{'flipped left-right, ' if q[0, 0] < 0 else ''}"
        f"{'flipped top-bottom, ' if q[1, 1] < 0 else ''}{abs(left):.1f}° of turn left)"
    )


def match_channels(paths: list[Path]) -> int:
    """Gives mono stacks (the quick stack's, for tiles PSS couldn't align)
    three channels when the others are colour: Hugin won't blend a mono
    image with colour ones. Returns how many were changed."""
    def channels(p: Path) -> int:
        with tifffile.TiffFile(p) as t:
            shape = t.pages[0].shape
        return 1 if len(shape) == 2 else shape[2]
    if not any(channels(p) >= 3 for p in paths):
        return 0
    changed = 0
    for p in paths:
        if channels(p) == 1:
            img = tifffile.imread(p)
            tifffile.imwrite(p, np.repeat(img[..., None], 3, axis=2), photometric="rgb", compression="lzw")
            changed += 1
    return changed


def pad_to_frame(paths: list[Path], height: int, width: int) -> None:
    """Puts each stacked tile smaller than the frame (PSS trims each to what
    all its frames share) in the middle of a frame-sized canvas, the border
    transparent, so all share one lens in Hugin and keep their overlaps.
    Once any tile has a border, a full-frame one gets an opaque alpha
    channel too: Hugin blends only images with the same channels."""
    def shape(p: Path) -> tuple[int, ...]:
        with tifffile.TiffFile(p) as t:
            return t.pages[0].shape
    shapes = {p: shape(p) for p in paths}
    has_alpha = lambda s: len(s) == 3 and s[2] in (2, 4)
    any_border = any(s[:2] != (height, width) or has_alpha(s) for s in shapes.values())
    for p in paths:
        if shapes[p][:2] == (height, width) and (has_alpha(shapes[p]) or not any_border):
            continue
        img = tifffile.imread(p)
        h, w = img.shape[:2]
        channels = 1 if img.ndim == 2 else img.shape[2]
        out = np.zeros((height, width, channels + 1), dtype=np.uint16)
        y0, x0 = (height - h) // 2, (width - w) // 2
        out[y0 : y0 + h, x0 : x0 + w, :channels] = img.reshape(h, w, channels)
        out[y0 : y0 + h, x0 : x0 + w, channels] = 65535
        tifffile.imwrite(
            p, out, photometric="rgb" if channels == 3 else "minisblack",
            extrasamples=["unassalpha"], compression="lzw",
        )


def mask_sky(paths: list[Path], out_dir: Path) -> list[Path]:
    """Makes each tile's sky transparent, all but a band beyond the limb, so a
    tile placed a little wrong can't blend its sky over the Moon in a
    neighbour (2026-11-25_20-03: tile 59, a strip of limb placed from the
    log, cut a notch in the limb with its sky). The finished picture's sky
    is filled with the sky's colour. Writes copies to `out_dir` (the stacks
    stay as they were) and returns their paths."""
    out_dir.mkdir(parents=True, exist_ok=True)
    outs = []
    imgs = {p: tifffile.imread(p) for p in paths}
    lum = {
        p: (a[..., :3].mean(axis=2) if a.ndim == 3 and a.shape[2] >= 3 else (a[..., 0] if a.ndim == 3 else a)).astype(np.float32)
        for p, a in imgs.items()
    }
    top = max(float(np.percentile(l, 99.5)) for l in lum.values())
    for p, a in imgs.items():
        # Moon (above 4% of its brightness), spread out about 30 px past the limb.
        near = box_blur(box_blur((lum[p] > 0.04 * top).astype(np.float32), 15), 15) > 1e-3
        dest = out_dir / p.name
        outs.append(dest)
        if a.ndim == 2:
            a = a[..., None]
        if a.shape[2] in (2, 4):
            out = a.copy()
        else:
            full = 65535 if a.dtype == np.uint16 else 255
            out = np.concatenate([a, np.full(a.shape[:2] + (1,), full, a.dtype)], axis=2)
        out[..., -1][~near] = 0
        tifffile.imwrite(
            dest, out, photometric="rgb" if out.shape[2] == 4 else "minisblack",
            extrasamples=["unassalpha"], compression="lzw",
        )
    return outs


def drop_covered_unmatched(stacked: list[tuple[dict, Path]], unmatched: set[int],
                           least: float = 0.97) -> tuple[list[tuple[dict, Path]], list[int]]:
    """Leaves out each tile placed from the log alone whose Moon the matched
    tiles already cover. The log can be 100 px off there, and such a tile
    shows as a piece of Moon past the limb (2026-12-18_23-25: tile 12, a
    sliver of terminator and north limb). One that shows Moon no matched
    tile has is kept. Takes the masked tiles; returns the rest and the ids
    left out."""
    step = 8
    seen = {}
    for t, p in stacked:
        a = tifffile.imread(p)[::step, ::step]
        ys, xs = np.nonzero(a[..., -1])
        h, w = a.shape[:2]
        seen[t["id"]] = (t["center"][0] + (xs - w / 2) * step, t["center"][1] + (ys - h / 2) * step, w * step, h * step)
    good = [t for t, _ in stacked if t["id"] not in unmatched]
    out = []
    for t, _ in stacked:
        if t["id"] not in unmatched:
            continue
        x, y, _, _ = seen[t["id"]]
        covered = np.zeros(len(x), bool)
        for g in good:
            _, _, w, h = seen[g["id"]]
            covered |= (np.abs(x - g["center"][0]) < w / 2) & (np.abs(y - g["center"][1]) < h / 2)
        if len(x) == 0 or covered.mean() >= least:
            out.append(t["id"])
        else:
            print(f"  Tile {t['id']} is placed from the log alone, and kept: {1 - covered.mean():.0%} of its Moon is in no other tile.")
    return [(t, p) for t, p in stacked if t["id"] not in out], out


def drop_far_matches(pto: Path, out: Path, scale: float, limit: float) -> None:
    """Copies the project without control points that disagree with the
    images' seeded positions by more than `limit` pixels."""
    images = []  # (x, y) of each image's top-left corner on the canvas
    lines = open(pto).read().splitlines()
    for line in lines:
        if line.startswith("i "):
            f = {t[0]: t[1:] for t in line.split()[1:] if t[:1] in "ywhp"}
            images.append(
                (float(f["y"]) / scale - int(f["w"]) / 2, -float(f["p"]) / scale - int(f["h"]) / 2)
            )
    kept = []
    for line in lines:
        if line.startswith("c "):
            f = {t[0]: t[1:] for t in line.split()[1:]}
            a, b = images[int(f["n"])], images[int(f["N"])]
            dx = (a[0] + float(f["x"])) - (b[0] + float(f["X"]))
            dy = (a[1] + float(f["y"])) - (b[1] + float(f["Y"]))
            if math.hypot(dx, dy) > limit:
                continue
        kept.append(line)
    out.write_text("\n".join(kept) + "\n")


def image_names(pto: Path) -> list[str]:
    """The project's image files, in its order."""
    names = []
    for line in open(pto):
        if line.startswith("i "):
            names.append(line.split(' n"', 1)[1].rsplit('"', 1)[0])
    return names


def positions(pto: Path) -> list[tuple[float, float, float]]:
    """Each image's yaw, pitch and roll (degrees), in order."""
    out = []
    for line in open(pto):
        if line.startswith("i "):
            fields = {f[0]: f[1:] for f in line.split() if f[:1] in "ypr" and len(f) > 1}
            out.append(tuple(float(fields[k]) for k in "ypr"))
    return out


def rust_stitch(log: Path, work: Path, mosaic: Path, left_out: set[int]) -> None:
    """Places, blends, colour-balances and turns the mosaic, all in one."""
    print("Stitching with the Rust stitcher.", flush=True)
    part = work / "stitcher.json"
    r = subprocess.run([
        RUST_STITCHER, log, work / "stacked", mosaic, "--report", part,
        "--placement", work / "placement.csv",
        *(["--leave-out", ",".join(map(str, sorted(left_out)))] if left_out else [])])
    if r.returncode:
        sys.exit("The stitch failed.")
    REPORT.update(json.loads(part.read_text()))
    part.unlink()


def finish_up(folder: Path, work: Path, mosaic: Path, finisher: str) -> None:
    """Saves the report, then runs moon_finish.py on the session."""
    REPORT.setdefault("stitcher", "Hugin")
    REPORT["image"] = mosaic.name
    (work / "stitch.json").write_text(json.dumps(REPORT, indent=1) + "\n")
    old = folder / "mosaic.tif"  # the name before 2026-11-26
    if old.exists():
        old.unlink()
    print(f"Wrote {mosaic}", flush=True)
    finish = Path(__file__).with_name("moon_finish.py")
    subprocess.run([str(finish), str(folder), "--finisher", finisher], check=False)


# Main -------------------------------------------------------------------------


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("session", type=Path)
    ap.add_argument("--stacker", choices=["rust", "pss", "quick"], default="rust",
                    help="this project's own (default), Planetary System Stacker, or the script's quick one")
    ap.add_argument("--stitcher", choices=["rust", "hugin"],
                    help="this project's own (default), or Hugin, which --reference needs and so defaults to")
    ap.add_argument("--finisher", choices=["rust", "python"], default="rust",
                    help="this project's finisher (default), or moon_finish.py's own steps")
    ap.add_argument("--quick", action="store_true", help="the same as --stacker quick")
    ap.add_argument("--pss", default=os.environ.get("PSS", PSS_DEFAULT))
    ap.add_argument("--hugin", default=os.environ.get("HUGIN_TOOLS", HUGIN_DEFAULT))
    ap.add_argument("--reference", type=Path, action="append", default=[],
                    help="a picture of the Moon that night to place the tiles by (repeatable)")
    ap.add_argument("--leave-out", default="", metavar="IDS",
                    help="tiles to leave out, by id (comma-separated): ones placed wrongly and nothing to fix them by")
    ap.add_argument("--camera", nargs=2, type=float, metavar=("ARCSEC", "TURN"),
                    help="the camera's scale (arcsec a pixel) and turn (degrees), when Orient Camera got them wrong "
                         "(Rust stitcher only)")
    args = ap.parse_args()

    folder = args.session.expanduser().resolve()
    raw = folder / "captures" if (folder / "captures" / "session.ndjson").exists() else folder
    plan, tiles = load_session(raw)
    left_out = {int(x) for x in args.leave_out.split(",") if x.strip()}
    if left_out:
        tiles = [t for t in tiles if t["id"] not in left_out]
        print(f"Leaving out tiles {', '.join(map(str, sorted(left_out)))}, as asked.")
        REPORT.update(left_out_by_hand=sorted(left_out))
    if not tiles:
        sys.exit("No captured tiles in the session log.")
    args.stitcher = args.stitcher or ("hugin" if args.reference else "rust")
    if args.camera and args.stitcher != "rust":
        sys.exit("--camera needs --stitcher rust.")
    if args.stitcher == "rust":
        if args.reference:
            sys.exit("--reference needs --stitcher hugin.")
        if not os.access(RUST_STITCHER, os.X_OK):
            sys.exit("The Rust stitcher isn't built: run scripts/moon-process.sh, or cargo build --release -p cwb-moon-stitch.")
    elif not os.path.exists(os.path.join(args.hugin, "nona")):
        sys.exit(
            f"Hugin's tools aren't in {args.hugin} (brew install --cask hugin, "
            "or give --hugin DIR)."
        )
    pss = os.path.expanduser(args.pss)
    stacker = "quick" if args.quick else args.stacker
    if stacker == "rust" and not os.access(RUST_STACKER, os.X_OK):
        sys.exit("The Rust stacker isn't built: run scripts/moon-process.sh, or cargo build --release -p cwb-moon-stack.")
    use_pss = stacker == "pss" and os.access(pss, os.X_OK)
    if stacker == "pss" and not use_pss:
        stacker = "quick"
    work = folder / "processing"
    (work / "stacked").mkdir(parents=True, exist_ok=True)
    log, corrected = raw / "session.ndjson", work / "session.ndjson"
    if args.camera:
        recalibrate(log, corrected, *args.camera)
        print("Camera taken as {:.4f}″ a pixel, turned {:.1f}°, not as Orient Camera had it.".format(*args.camera))
        REPORT.update(camera_corrected=list(args.camera))
        log = corrected
    else:
        corrected.unlink(missing_ok=True)

    how = {"pss": "Planetary System Stacker", "rust": "the Rust stacker", "quick": "the quick stack"}[stacker]
    print(f"{len(tiles)} tiles of {len(plan['tiles'])} planned; stacking with {how}.")
    stacked = []
    quick = []  # tiles the stacker couldn't align (mostly sky), stacked here instead
    for n, tile in enumerate(tiles, 1):
        ser = raw / tile["file"]
        out = work / "stacked" / (Path(tile["file"]).stem + ".tif")
        if not out.exists() and not ser.exists():
            # The video deleted on the laptop once stacked (2026-12-22): its
            # stack from there.
            field = next((d / "field" / "stacked" / out.name for d in (folder, raw)
                          if (d / "field" / "stacked" / out.name).exists()), None)
            if field is None:
                print(f"\n  {tile['file']}: no video and no stack from the laptop; left out.")
                continue
            shutil.copy2(field, out)
            if field.with_suffix(".json").exists():
                shutil.copy2(field.with_suffix(".json"), out.with_suffix(".json"))
        stacked_it = out.exists()
        if not stacked_it and stacker != "quick":
            stacked_it = pss_stack(pss, ser, out, tile["share"]) if use_pss else rust_stack(ser, out, tile["share"])
        if not stacked_it:
            if stacker != "quick":
                quick.append(tile["id"])
            out.with_suffix(".json").unlink(missing_ok=True)  # an earlier stack's
            tifffile.imwrite(out, quick_stack(ser, tile["share"]), compression="lzw")
        stacked.append((tile, out))
        print(f"\r  stacked {n}/{len(tiles)}", end="", flush=True)
    print()
    if quick:
        ids = ", ".join(str(i) for i in quick)
        print(f"  {how[0].upper()}{how[1:]} couldn't stack tiles {ids} (PSS: too little to align on); quick-stacked those.")
    REPORT.update(tiles_stacked=len(tiles), tiles_planned=len(plan["tiles"]), stacker=how, quick_stacked=quick)
    counts = [frames_stacked(t["id"], p) for t, p in stacked] if stacker == "rust" else []
    REPORT.update(frames_stacked=[c for c in counts if c])
    if args.stitcher != "rust":  # the Rust stitcher chooses for itself
        stacked = choose_shots(stacked)

    mosaic = folder / f"Moon_{folder.name.removesuffix(' (no capture)')}.tif"
    if args.stitcher == "rust":
        rust_stitch(log, work, mosaic, left_out)
        finish_up(folder, work, mosaic, args.finisher)
        return
    match_channels([p for _, p in stacked])
    pad_to_frame([p for _, p in stacked], plan["frameHeight"], plan["frameWidth"])
    if args.reference:
        print("Finding each tile in the reference pictures.")
        for tile, _ in stacked:
            tile["mount"] = tile["logged"]
        lums = []
        for _, p in stacked:
            a = tifffile.imread(p).astype(np.float32)
            lums.append(a[..., : min(3, a.shape[2])].mean(axis=2) if a.ndim == 3 else a)
        top = max(float(np.percentile(a, 99.5)) for a in lums)
        sky_now = {t["id"] for (t, _), a in zip(stacked, lums) if lit_fraction(a, top) < 0.003}
        del lums
        by_ref = place_by_reference(stacked, plan, [r.expanduser().resolve() for r in args.reference], sky_now)
        for tile, _ in stacked:
            if tile["id"] in by_ref:
                x, y, roll = by_ref[tile["id"]]
                tile["logged"], tile["roll"] = (x, y), roll
        # A pair's match is then sought near the pictures' places, which are
        # good to a few pixels; with a tile no picture found, anywhere (its
        # log is what was off).
        for tile, _ in stacked:
            tile["window"] = 60 if tile["id"] in by_ref else 100000
    print("Placing the tiles from the images (every pair matched).")
    placed, used = place_by_images(stacked)
    print(f"  {used} matches between tiles.")
    report_placement([t for t, _ in stacked], placed, plan["calibration"]["arcsecPerPixel"], work / "placement.csv")
    for tile, _ in stacked:
        tile["center"] = placed[tile["id"]]
    masked = mask_sky([p for _, p in stacked], work / "masked")
    stacked = [(t, m) for (t, _), m in zip(stacked, masked)]
    # Sky alone stays out of the mosaic: with nothing to place it by but the
    # log, its frame can lie over the limb and blend sky into it. The sky's
    # colour fills what no tile covers.
    sky = set(REPORT.get("sky_tiles", []))
    if sky and len(sky) < len(stacked):
        stacked = [(t, p) for t, p in stacked if t["id"] not in sky]
        print(f"  {len(sky)} tiles of sky alone left out of the mosaic.")
    by_picture = {t["id"] for t, _ in stacked if "roll" in t}
    stacked, left = drop_covered_unmatched(stacked, set(REPORT.get("unmatched", [])) - by_picture)
    if left:
        print(f"  Left out, matched to no neighbour and covered by others: tiles {', '.join(map(str, left))}.")
    REPORT.update(covered_left_out=left)
    print("Stitching with Hugin (positions from the session log).")
    try:
        kept, reset = stitch(args.hugin, work, stacked, plan, mosaic)
    except subprocess.CalledProcessError as e:
        tool = Path(e.cmd[0]).name
        detail = (e.stderr or b"").decode(errors="replace").strip().splitlines()[-3:]
        sys.exit(f"{tool} failed: " + " / ".join(detail))
    print(f"  {kept} control points between overlapping tiles.")
    REPORT.update(control_points=kept)
    gains = balance_colour(mosaic)
    if gains:
        print("  Colour balanced: red ×{:.2f}, green ×{:.2f}, blue ×{:.2f}.".format(*gains))
        REPORT.update(colour_gains=[round(g, 3) for g in gains])
    view = to_sky_view(mosaic, plan["calibration"])
    print("  " + view.capitalize() + ".")
    REPORT.update(orientation=view)
    if reset:
        ids = ", ".join(str(i) for i in sorted(reset))
        print(f"  Placed from the log alone (no reliable match): tiles {ids}.")
    REPORT.update(placed_from_log_alone=sorted(reset or []), image=mosaic.name)
    finish_up(folder, work, mosaic, args.finisher)


if __name__ == "__main__":
    main()
