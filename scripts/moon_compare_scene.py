#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy>=1.26", "scipy>=1.11", "tifffile>=2024.1", "imagecodecs>=2024.1", "pillow>=10"]
# ///
"""Compares a simulated run's mosaic with the scene image it was made from.

    moon_compare_scene.py <session folder> [--scene IMAGE] [--out DIR]

The session's mosaic (Moon_<session>.tif) (from moon-process.sh) against the scene its
session.ndjson names, which is looked for under sim-scenes/ beside the
session folder unless --scene gives it. The scene is found in the mosaic:
the turn and mirroring (searched whole), the scale and the shift. Then it
reports:

- how well the whole disc matches, and how well its detail matches once the
  scene is blurred to the mosaic's sharpness (that blur, in arcseconds, is
  what seeing and stacking cost);
- 128-pixel blocks across the disc: each one's detail match and how far it
  sits from where the scene says (a misplaced tile or a bad seam shows as a
  patch of blocks off by several pixels; low-detail maria score lower anyway);
- the lit Moon's colour balance against the scene's.

It writes side-by-side.jpg (scene | mosaic), crops.png (full resolution:
the best block, the weakest block, the centre) and block-ncc.png (the block
match map, white = 1) to <session>/processing/compare/, or --out.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import numpy as np
import tifffile
from PIL import Image
from scipy import ndimage as ndi

Image.MAX_IMAGE_PIXELS = None
BLOCK = 128


# Helpers ----------------------------------------------------------------------



def mosaic_path(folder: Path) -> Path:
    """The stitched mosaic: Moon_<session>.tif since 2026-11-26, mosaic.tif before."""
    for p in (folder / f"Moon_{folder.name}.tif", folder / "mosaic.tif"):
        if p.exists():
            return p
    return folder / f"Moon_{folder.name}.tif"

def disc(img: np.ndarray) -> tuple[float, float, float]:
    """The Moon's centre (y, x) and radius: the biggest bright blob, filled."""
    sm = ndi.gaussian_filter(img, 4)
    lab, _ = ndi.label(sm > 0.15 * np.percentile(sm, 99.9))
    mask = ndi.binary_fill_holes(lab == np.argmax(np.bincount(lab.ravel())[1:]) + 1)
    cy, cx = ndi.center_of_mass(mask)
    return cy, cx, float(np.sqrt(mask.sum() / np.pi))


def hp(img: np.ndarray, s: float = 3) -> np.ndarray:
    """Detail only: the image less its Gaussian blur."""
    return img - ndi.gaussian_filter(img, s)


def ncc(a: np.ndarray, b: np.ndarray, mask: np.ndarray) -> float:
    a, b = a[mask] - a[mask].mean(), b[mask] - b[mask].mean()
    return float((a * b).sum() / np.sqrt((a * a).sum() * (b * b).sum() + 1e-12))


def xshift(a: np.ndarray, b: np.ndarray, mask: np.ndarray) -> tuple[float, int, int]:
    """(score, dy, dx): where a's content lies in b, by cross-correlation."""
    m = mask > 0
    a = (a - a[m].mean()) * mask
    b = (b - b[m].mean()) * mask
    cc = np.fft.irfft2(np.fft.rfft2(b) * np.conj(np.fft.rfft2(a)), s=a.shape)
    y, x = np.unravel_index(np.argmax(cc), cc.shape)
    h, w = a.shape
    score = cc[y, x] / np.sqrt((a * a).sum() * (b * b).sum() + 1e-12)
    return float(score), int(y - h if y > h / 2 else y), int(x - w if x > w / 2 else x)


class Placement:
    """The scene on the mosaic's grid: turned, perhaps mirrored, scaled about
    the two discs' centres, then shifted."""

    def __init__(self, mosaic_centre, scene_centre, shape):
        self.mc, self.sc, self.shape = np.array(mosaic_centre), np.array(scene_centre), shape
        self.rot, self.flip, self.scale, self.dy, self.dx = 0.0, False, 1.0, 0.0, 0.0

    def warp(self, img, rot=None, flip=None, scale=None, dy=None, dx=None, step=1, din=1, shape=None):
        """img (the scene, or the scene downsampled by din) on the mosaic's
        grid (or every step-th pixel of it)."""
        rot = self.rot if rot is None else rot
        flip = self.flip if flip is None else flip
        scale = self.scale if scale is None else scale
        dy = self.dy if dy is None else dy
        dx = self.dx if dx is None else dx
        t = np.deg2rad(rot)
        r = np.array([[np.cos(t), -np.sin(t)], [np.sin(t), np.cos(t)]])
        f = np.diag([1.0, -1.0]) if flip else np.eye(2)
        a = (f @ r.T) / scale * step / din
        c_out = (self.mc + [dy, dx]) / step
        c_in = self.sc / din
        out = shape or tuple(int(np.ceil(n / step)) for n in self.shape)
        return ndi.affine_transform(img, a, offset=c_in - a @ c_out, output_shape=out, order=1, cval=0)


def find_scene(folder: Path, name: str) -> Path | None:
    for root in (folder.parent / "sim-scenes",):
        for p in sorted(root.rglob(name + ".*")) if root.is_dir() else []:
            if p.suffix.lower() in (".jpg", ".jpeg", ".png", ".tif", ".tiff"):
                return p
    return None


def to8(rgb: np.ndarray) -> np.ndarray:
    return (np.clip(rgb / max(np.percentile(rgb, 99.8), 1e-6), 0, 1) * 255).astype(np.uint8)


# Main -------------------------------------------------------------------------


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("session", type=Path)
    ap.add_argument("--scene", type=Path, help="the scene image (default: found by name)")
    ap.add_argument("--out", type=Path, help="where the pictures go")
    args = ap.parse_args()
    folder = args.session.expanduser().resolve()

    plan = None
    for line in open(next(p for p in (folder / "captures" / "session.ndjson", folder / "session.ndjson") if p.exists())):
        if line.strip():
            r = json.loads(line)
            if r.get("type") == "plan":
                plan = r
    if plan is None:
        sys.exit("No plan in the session log.")
    arcsec = plan["calibration"]["arcsecPerPixel"]
    scene_path = args.scene or (find_scene(folder, plan["scene"]) if plan.get("scene") else None)
    if scene_path is None:
        sys.exit(f"Can't find the scene {plan.get('scene')!r}; give --scene IMAGE.")
    out = args.out or folder / "processing" / "compare"
    out.mkdir(parents=True, exist_ok=True)

    m = tifffile.imread(mosaic_path(folder)).astype(np.float32)
    if m.ndim == 2:
        m = m[..., None]
    covered = m[..., -1] > 0 if m.shape[2] in (2, 4) else np.ones(m.shape[:2], bool)
    m_rgb = m[..., :3] / 65535 if m.shape[2] >= 3 else np.repeat(m[..., :1] / 65535, 3, axis=2)
    M = m_rgb.mean(axis=2)
    s_rgb = np.asarray(Image.open(scene_path).convert("RGB"), dtype=np.float32) / 255
    S = s_rgb.mean(axis=2)
    print(f"Mosaic {M.shape[1]}×{M.shape[0]}; scene {scene_path.name}, {S.shape[1]}×{S.shape[0]}.")

    mcy, mcx, mr = disc(M)
    scy, scx, sr = disc(S)
    place = Placement((mcy, mcx), (scy, scx), M.shape)
    inner = np.hypot(*(np.mgrid[: M.shape[0], : M.shape[1]] - np.array([mcy, mcx])[:, None, None])) < 0.95 * mr

    # The turn and mirroring, whole, on the maria at 1/8 size.
    k = 8
    Ms = ndi.gaussian_filter(M[::k, ::k], 1.5)
    Sd = ndi.gaussian_filter(S, 6)[::k, ::k]
    best = None
    for flip in (False, True):
        for rot in np.arange(0, 360, 1.0):
            w = ndi.gaussian_filter(place.warp(Sd, rot, flip, mr / sr, 0, 0, step=k, din=k, shape=Ms.shape), 1.5)
            c = ncc(Ms, w, inner[::k, ::k])
            if best is None or c > best[0]:
                best = (c, rot, flip)
    place.rot, place.flip, place.scale = best[1], best[2], mr / sr

    # Turn, scale and shift, finer and finer (the shift found for each try).
    for kk, sig, rots, scales in (
        (8, 1.5, np.arange(-2, 2.01, 0.25), np.arange(0.90, 1.151, 0.005)),
        (4, 1.0, np.arange(-0.3, 0.31, 0.05), 1 + np.arange(-0.006, 0.0061, 0.001)),
        (2, 0.0, np.arange(-0.06, 0.061, 0.02), 1 + np.arange(-0.0015, 0.00151, 0.0005)),
    ):
        Mt = M[::kk, ::kk]
        Mt = ndi.gaussian_filter(Mt, sig) if sig else Mt
        St = ndi.gaussian_filter(S, kk * 0.7)[::kk, ::kk]
        mask = inner[::kk, ::kk].astype(np.float32)
        best = None
        for r in rots:
            for s in scales:
                w = place.warp(St, place.rot + r, None, place.scale * s, step=kk, din=kk, shape=Mt.shape)
                w = ndi.gaussian_filter(w, sig) if sig else w
                a, b = (w, Mt) if kk == 8 else (hp(w, 2), hp(Mt, 2))
                v, yy, xx = xshift(a, b, mask)
                if best is None or v > best[0]:
                    best = (v, place.rot + r, place.scale * s, place.dy + yy * kk, place.dx + xx * kk)
        _, place.rot, place.scale, place.dy, place.dx = best
    W = place.warp(S)
    _, yy, xx = xshift(hp(W, 2), hp(M, 2), inner.astype(np.float32))
    place.dy += yy
    place.dx += xx
    W = place.warp(S)
    # The Moon's size and place from the scene's disc (the mosaic's own outline
    # is ragged where the limb is dim).
    off_centre = np.hypot(mcy + place.dy - M.shape[0] / 2, mcx + place.dx - M.shape[1] / 2)
    print(
        f"Scene in the mosaic: turned {place.rot % 360:.2f}°, "
        f"{'mirrored' if place.flip else 'not mirrored'}, {1 / place.scale:.4f} scene px per mosaic px; "
        f"the Moon {sr * place.scale:.0f} px in radius, {off_centre:.0f} px from the mosaic's centre."
    )

    moon = inner & covered
    fits = []
    for sig in np.arange(0.0, 4.01, 0.25):
        fits.append((ncc(hp(M, 6), hp(ndi.gaussian_filter(W, sig) if sig else W, 6), moon), sig))
    detail, sig = max(fits)
    Wb = ndi.gaussian_filter(W, sig) if sig else W
    print(f"Whole disc match: {ncc(M, Wb, moon):.3f} (1 = the same).")
    print(
        f"Detail match: {detail:.3f}, with the scene blurred by {2.355 * sig * arcsec:.2f}″ FWHM "
        f"({fits[0][0]:.3f} unblurred)."
    )

    # Blocks.
    nb = (M.shape[0] // BLOCK, M.shape[1] // BLOCK)
    block_ncc = np.full(nb, np.nan)
    block_off = np.full(nb, np.nan)
    win = np.outer(np.hanning(BLOCK), np.hanning(BLOCK))
    for i in range(nb[0]):
        for j in range(nb[1]):
            sl = (slice(i * BLOCK, (i + 1) * BLOCK), slice(j * BLOCK, (j + 1) * BLOCK))
            if moon[sl].mean() < 0.9:
                continue
            a, b = hp(Wb[sl], 3), hp(M[sl], 3)
            block_ncc[i, j] = ncc(a, b, np.ones_like(a, bool))
            cross = np.fft.fft2(b * win) * np.conj(np.fft.fft2(a * win))
            cc = np.real(np.fft.ifft2(cross / (np.abs(cross) + 1e-9)))
            y, x = np.unravel_index(np.argmax(cc), cc.shape)
            block_off[i, j] = np.hypot(y - BLOCK if y > BLOCK / 2 else y, x - BLOCK if x > BLOCK / 2 else x)
    ok = ~np.isnan(block_ncc)
    v, o = block_ncc[ok], block_off[ok]
    print(
        f"{ok.sum()} blocks of {BLOCK} px on the disc: detail match median {np.median(v):.2f}, "
        f"5% below {np.percentile(v, 5):.2f}; off from the scene median {np.median(o):.0f} px, "
        f"95% within {np.percentile(o, 95):.1f} px, {int((o > 3).sum())} off by more than 3 px."
    )
    print("Blocks off by:  . ≤1.5 px   o ≤3 px   X more")
    for i in range(nb[0]):
        row = "".join(
            " " if np.isnan(block_off[i, j]) else "." if block_off[i, j] <= 1.5 else "o" if block_off[i, j] <= 3 else "X"
            for j in range(nb[1])
        )
        if row.strip():
            print("    " + row)

    # Colour.
    lit = moon & (Wb > 0.05)
    Wrgb = np.stack([place.warp(s_rgb[..., c]) for c in range(3)], axis=2)

    def ratios(rgb):
        med = np.array([np.median(rgb[..., c][lit]) for c in range(3)])
        return med / med[1]

    rs, rm = ratios(Wrgb), ratios(m_rgb)
    print(
        f"Colour of the lit Moon (red/green, blue/green): scene {rs[0]:.3f}, {rs[2]:.3f}; "
        f"mosaic {rm[0]:.3f}, {rm[2]:.3f}."
    )

    # Pictures.
    Image.fromarray(np.concatenate([to8(Wrgb), to8(m_rgb)], axis=1)).resize(
        (2400, 1200), Image.LANCZOS
    ).save(out / "side-by-side.jpg", quality=90)
    flat = np.where(ok, block_ncc, np.nan)
    picks = [np.unravel_index(np.nanargmax(flat), nb), np.unravel_index(np.nanargmin(flat), nb)]
    centres = [(int((i + 0.5) * BLOCK), int((j + 0.5) * BLOCK)) for i, j in picks] + [(int(mcy), int(mcx))]
    rows = []
    for cy, cx in centres:
        y0 = min(max(0, cy - 200), M.shape[0] - 400)
        x0 = min(max(0, cx - 200), M.shape[1] - 400)
        a, b = Wrgb[y0 : y0 + 400, x0 : x0 + 400], m_rgb[y0 : y0 + 400, x0 : x0 + 400]
        rows.append(np.concatenate([to8(a), np.full((400, 8, 3), 255, np.uint8), to8(b)], axis=1))
        rows.append(np.full((8, 808, 3), 255, np.uint8))
    Image.fromarray(np.concatenate(rows[:-1], axis=0)).save(out / "crops.png")
    heat = (np.clip(np.nan_to_num(block_ncc, nan=0), 0, 1) * 255).astype(np.uint8)
    Image.fromarray(heat).resize((nb[1] * 16, nb[0] * 16), Image.NEAREST).save(out / "block-ncc.png")
    print(f"Pictures in {out}")


if __name__ == "__main__":
    main()
