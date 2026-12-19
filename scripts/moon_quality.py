#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy>=1.26", "tifffile>=2024.1", "imagecodecs>=2024.1", "scipy>=1.11", "pillow>=10"]
# ///
"""How accurate and how sharp a Moon mosaic is, against a map's picture of it.

    moon_quality.py --render RENDER.jpg MOSAIC.tif [MOSAIC.jpg ...]

A design-time check: it needs maptool's render of the same view (the same
size, scale and turn, made from the Moon's measured heights and the photo's
Sun), which the capture app doesn't have. For each picture:

- position: the render's 96-px patches are found in the picture; what is
  left after one shift, turn, scale and shear for the whole Moon is the
  mosaic's distortion (and the air's, and a little of the render's own).
- contrast: how much of the render's detail of each size the picture shows,
  1 at the coarsest. Blur lowers it; sharpening raises it, above 1 if overdone.
- agreement: the correlation with the render at each size. Sharpening can't
  raise it much; noise, false detail and misplaced frames lower it. It is
  the fairer figure for comparing ways of stacking.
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
from scipy.signal import fftconvolve

Image.MAX_IMAGE_PIXELS = None
HALF = 48  # half a patch
REACH = 20  # how far from the overall shift a patch is sought
LIT = 25  # of 255: the render's sunlit Moon
SIZES = np.array([40, 24, 16, 12, 9, 7, 5.6, 4.6, 3.8, 3.2, 2.6])  # periods, px


def grey(path: Path) -> np.ndarray:
    a = tifffile.imread(path) if path.suffix.lower() in (".tif", ".tiff") else np.asarray(Image.open(path))
    a = a.astype(np.float32)
    return a[..., 1] if a.ndim == 3 else a


def band(a: np.ndarray) -> np.ndarray:
    return ndi.gaussian_filter(a, 1.2) - ndi.gaussian_filter(a, 8)


def vertex(a: float, b: float, c: float) -> float:
    d = a - 2 * b + c
    return 0.5 * (a - c) / d if d < 0 else 0.0


def find(patch: np.ndarray, area: np.ndarray) -> tuple[float, float, float] | None:
    """The patch's best match in the area: (correlation, dy, dx)."""
    p = patch - patch.mean()
    ones = np.ones_like(p)
    s, s2 = fftconvolve(area, ones, "valid"), fftconvolve(area**2, ones, "valid")
    c = fftconvolve(area, p[::-1, ::-1], "valid") / np.sqrt(np.maximum(s2 - s * s / p.size, 1e-9) * (p * p).sum())
    y, x = np.unravel_index(c.argmax(), c.shape)
    if not (0 < y < c.shape[0] - 1 and 0 < x < c.shape[1] - 1):
        return None
    return (float(c[y, x]), y - REACH + vertex(c[y - 1, x], c[y, x], c[y + 1, x]),
            x - REACH + vertex(c[y, x - 1], c[y, x], c[y, x + 1]))


def overall(r: np.ndarray, i: np.ndarray) -> tuple[int, int]:
    h, w = min(r.shape[0], i.shape[0]), min(r.shape[1], i.shape[1])
    c = np.fft.irfft2(np.fft.rfft2(i[:h, :w]) * np.conj(np.fft.rfft2(r[:h, :w])), s=(h, w))
    y, x = np.unravel_index(c.argmax(), c.shape)
    return int(y - h * (y > h / 2)), int(x - w * (x > w / 2))


def whole_turn(render: np.ndarray, image: np.ndarray) -> float:
    """Degrees the picture must be turned (as scipy turns) to lie as the
    render does, to 0.1°, from quarter-size views."""
    def view(a: np.ndarray) -> np.ndarray:
        s = ndi.zoom(ndi.gaussian_filter(a, 2), 0.25, order=1)
        s = ndi.gaussian_filter(s, 1) - ndi.gaussian_filter(s, 5)
        side = 1100
        out = np.zeros((side, side), np.float32)
        h, w = min(side, s.shape[0]), min(side, s.shape[1])
        out[:h, :w] = s[:h, :w]
        return out
    r = np.conj(np.fft.rfft2(view(render)))
    small = view(image)

    def fit(deg: float) -> float:
        return float(np.fft.irfft2(np.fft.rfft2(ndi.rotate(small, deg, reshape=False, order=1)) * r).max())
    best = max(np.arange(-4, 4.01, 0.5), key=fit)
    return float(max(np.arange(best - 0.4, best + 0.41, 0.1), key=fit))


def measure(render: np.ndarray, image: np.ndarray) -> dict:
    turn = whole_turn(render, image)
    if abs(turn) > 0.05:
        image = ndi.rotate(image, turn, reshape=False, order=3)
    rb, ib = band(render), band(image)
    gy, gx = overall(rb, ib)
    plain = np.median(np.abs(rb)[render > LIT])
    points, shifts, match = [], [], []
    edge = HALF + REACH
    for y in range(edge, render.shape[0] - edge, HALF):
        for x in range(edge, render.shape[1] - edge, HALF):
            here = np.s_[y - HALF : y + HALF, x - HALF : x + HALF]
            if (render[here] > LIT).mean() < 0.6 or rb[here].std() < plain:
                continue
            yy, xx = y + gy, x + gx
            if min(yy, xx) < edge or yy + edge > image.shape[0] or xx + edge > image.shape[1]:
                continue
            m = find(rb[here], ib[yy - edge : yy + edge, xx - edge : xx + edge])
            if m and m[0] > 0.45:
                points.append((x, y))
                shifts.append((m[2] + gx, m[1] + gy))
                match.append(m[0])
    if len(points) < 30:
        sys.exit(f"Only {len(points)} places match the render: is it of the same view?")
    p, d = np.array(points, float), np.array(shifts)
    a = np.column_stack([np.ones(len(p)), p / 1000])
    keep = np.ones(len(p), bool)
    for _ in range(6):
        k = np.linalg.lstsq(a[keep], d[keep], rcond=None)[0]
        off = np.hypot(*(d - a @ k).T)
        keep = off < max(1.5, 3.5 * np.median(off))
    contrast, agreement = detail(render, image, p[keep], d[keep])
    return {"turned_deg": round(turn, 1), "places": len(p), "median_px": float(np.median(off)), "p95_px": float(np.percentile(off, 95)),
            "over_3px": float((off > 3).mean()), "match": float(np.median(match)),
            "contrast": contrast.tolist(), "agreement": agreement.tolist()}


def detail(render: np.ndarray, image: np.ndarray, points: np.ndarray, shifts: np.ndarray):
    n = 2 * HALF
    win = np.outer(np.hanning(n), np.hanning(n))
    ky, kx = np.fft.fftfreq(n)[:, None], np.fft.fftfreq(n)[None]
    k = np.hypot(ky, kx)
    rr, ii, ri = np.zeros((n, n)), np.zeros((n, n)), np.zeros((n, n), complex)
    for (x, y), (dx, dy) in zip(points.astype(int), shifts):
        ix, iy = round(dx), round(dy)
        r = render[y - HALF : y + HALF, x - HALF : x + HALF]
        i = image[y + iy - HALF : y + iy + HALF, x + ix - HALF : x + ix + HALF]
        if i.shape != r.shape or i.mean() <= 0:
            continue
        fr = np.fft.fft2((r / r.mean() - 1) * win)
        fi = np.fft.fft2((i / i.mean() - 1) * win) * np.exp(2j * np.pi * (kx * (dx - ix) + ky * (dy - iy)))
        rr += np.abs(fr) ** 2
        ii += np.abs(fi) ** 2
        ri += fi * np.conj(fr)
    contrast, agreement = [], []
    for hi, lo in zip(SIZES[:-1], SIZES[1:]):
        m = (k > 1 / hi) & (k <= 1 / lo)
        c = ri[m].sum().real
        contrast.append(c / rr[m].sum())
        agreement.append(c / np.sqrt(rr[m].sum() * ii[m].sum()))
    return np.array(contrast) / contrast[0], np.array(agreement)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("images", nargs="+", type=Path)
    ap.add_argument("--render", required=True, type=Path)
    ap.add_argument("--json", type=Path, help="also write the figures here")
    args = ap.parse_args()
    render = grey(args.render)
    out = {}
    print("detail, px".ljust(22) + "".join(f"{a:g}-{b:g}".rjust(9) for a, b in zip(SIZES[:-1], SIZES[1:])))
    for path in args.images:
        m = out[str(path)] = measure(render, grey(path))
        print(f"\n{path.name}: turned {m['turned_deg']:+.1f}° to match; {m['places']} places; off by median {m['median_px']:.2f} px, "
              f"95% within {m['p95_px']:.2f}, {m['over_3px']:.1%} over 3; match {m['match']:.3f}")
        for what in ("contrast", "agreement"):
            print(f"  {what}".ljust(22) + "".join(f"{v:9.2f}" for v in m[what]), flush=True)
    if args.json:
        args.json.write_text(json.dumps({"sizes_px": SIZES.tolist(), "images": out}, indent=1) + "\n")


if __name__ == "__main__":
    main()
