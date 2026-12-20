"""Where the Moon lies in a picture, to about a pixel, with no map: the rims
of known craters (moon_craters.json) fitted to the picture's edges.

The caller gives a first guess, the limb's circle and lunar north as the
bright limb puts it, and how the Moon faced us (moon_composite.facing).
Every crater that is lit and not too foreshortened is drawn as a circle on
the sphere and seen in perspective. Then:

1. one turn and shift for all of them puts their rims on the sharpest edges;
2. each crater is moved by itself to its best place, and one turn, size and
   shift is fitted to those places, so that worn craters and wrong matches
   count for little.

With too few craters for step 2 (a thin crescent, a small picture) step 1
stands, at the limb's size, if two halves of the craters agree on the turn.
When there were plenty and they still didn't fit, the guess was wrong (a
partial mosaic's loose limb), and nothing is claimed. Used by moon_composite.py; see ADR 0027.
"""

from __future__ import annotations

import json
import math
from functools import lru_cache
from pathlib import Path

import numpy as np

MOON_KM = 1737.4
SCALE = 1600  # the pixels given back are of a Moon this big in radius
MIN_FIT = 12  # craters moved on their own for a fit of turn, size and shift
MAX_TURN = 5.0  # degrees the first guess may be off


@lru_cache
def craters() -> list[tuple[str, np.ndarray, float]]:
    """Name, direction in the Moon's frame and angular radius of each."""
    out = []
    for name, lat, lon, km in json.loads((Path(__file__).parent / "moon_craters.json").read_text())["craters"]:
        la, lo = math.radians(lat), math.radians(lon)
        out.append((name, np.array([math.cos(la) * math.cos(lo), math.cos(la) * math.sin(lo), math.sin(la)]), km / 2 / MOON_KM))
    return out


def _turned(deg: float) -> np.ndarray:
    a = math.radians(deg)
    return np.array([[math.cos(a), -math.sin(a)], [math.sin(a), math.cos(a)]])


def fit(lum, covered, circle, north: float, observer, sun, distance: float) -> dict | None:
    """How far off the guess is. lum: linear brightness, sky at 0; circle:
    the limb's centre and radius, pixels; north: lunar north, degrees
    clockwise from up; observer, sun: directions in the Moon's frame;
    distance: in Moon radii.

    Gives the better circle, the turn to add to north, how ("each crater" or
    "together"), the craters used, and for "each crater" the median left over
    and the standard errors, in pixels of a 1600 px radius, degrees and
    percent; for "together", how far the halves' turns differ."""
    from scipy import ndimage as nd

    cx, cy, r = circle
    k = max(1, round(r / SCALE))
    img, cov = np.sqrt(np.clip(lum[::k, ::k], 0, None)), covered[::k, ::k]
    rk = r / k
    unit = rk / SCALE
    g = nd.gaussian_filter(img, 1.5 if rk > 800 else 1.0)
    edge = np.hypot(nd.sobel(g, 0), nd.sobel(g, 1))
    # Against the edges around it, so the terminator's shadows don't outvote the rest.
    edge = np.minimum(edge / (nd.gaussian_filter(edge, 25 * unit + 6) + 0.02 * np.percentile(edge[cov], 99) + 1e-12), 6)
    c = np.array([cx, cy]) / k

    up = np.array([0, 0, 1.0]) - observer[2] * observer
    up /= np.linalg.norm(up)
    right = np.cross(up, observer)
    phi, th = math.radians(north), np.linspace(0, 2 * math.pi, 72, endpoint=False)[:, None]
    rims, mids = [], []
    for _, v, a in craters():
        toward = v @ observer
        if toward < 0.25 or not 3 < math.degrees(math.asin(np.clip(v @ sun, -1, 1))) < 65 or 2 * a * rk * toward < 7:
            continue  # near the limb, unlit or washed out, or too small here
        e1 = np.cross([0, 0, 1.0], v)
        e1 /= np.linalg.norm(e1)
        w = np.vstack([math.cos(a) * v + math.sin(a) * (np.cos(th) * e1 + np.sin(th) * np.cross(v, e1)), v[None]])
        q = rk * math.sqrt(distance * distance - 1) / (distance - w @ observer)
        sx, sy = q * (w @ right), q * (w @ up)
        p = np.stack([sx * math.cos(phi) + sy * math.sin(phi), sx * math.sin(phi) - sy * math.cos(phi)], 1)
        x, y = np.round(p + c).astype(int).T
        if min(x.min(), y.min()) < 0 or x.max() >= cov.shape[1] or y.max() >= cov.shape[0] or not cov[y, x].all():
            continue
        rims.append(p[:-1])
        mids.append(p[-1])
    if len(rims) < 6:
        return None
    rims, mids = np.array(rims), np.array(mids)

    def scores(m, t):
        q = rims @ m.T + c + t
        return nd.map_coordinates(edge, (q[..., 1], q[..., 0]), order=1).mean(1)

    # 1. All together.
    lim, step = max(6 * unit, 3.0), max(2 * unit, 0.75)
    turns, moves = np.arange(-MAX_TURN, MAX_TURN + 0.01, 0.2), np.arange(-lim, lim + 0.01, step)
    grid = [(a, x, y) for a in turns for x in moves for y in moves]
    table = np.array([scores(_turned(a), np.array([x, y])) for a, x, y in grid])
    a, x, y = grid[int(table.sum(1).argmax())]
    halves = [grid[int(table[:, i::2].sum(1).argmax())][0] for i in (0, 1)]

    def result(m, t, **more):
        s = math.hypot(m[0, 0], m[1, 0])
        return {"circle": (cx + t[0] * k, cy + t[1] * k, r * s), "turn": math.degrees(math.atan2(m[1, 0], m[0, 0])),
                "of": len(rims), **more}

    m, t = _turned(a), np.array([x, y])
    differ = abs(halves[0] - halves[1])
    together = result(m, t, how="together", craters=len(rims), halves_differ=round(differ, 2)) \
        if differ <= 0.6 and abs(a) < MAX_TURN - 0.1 and len(rims) <= 3 * MIN_FIT else None

    # 2. Each by itself.
    reach = max(5 * unit, 2.0)
    for _ in range(4):
        n = 11
        gr = np.linspace(-reach, reach, n)
        v = np.array([[scores(m, t + (dx, dy)) for dy in gr] for dx in gr])  # dx, dy, crater
        flat = v.reshape(n * n, -1)
        ix, iy = np.divmod(flat.argmax(0), n)
        gain = flat.max(0) - np.median(flat, 0)
        ok = np.nonzero((ix > 0) & (ix < n - 1) & (iy > 0) & (iy < n - 1) & (gain > 0.05))[0]
        if len(ok) < MIN_FIT:
            return together
        ix, iy, gain = ix[ok], iy[ok], gain[ok]

        def vertex(lo, mid, hi):
            d = lo - 2 * mid + hi
            return np.where(d < 0, 0.5 * (lo - hi) / np.where(d < 0, d, -1), 0)

        mid = v[ix, iy, ok]
        dx = gr[ix] + vertex(v[ix - 1, iy, ok], mid, v[ix + 1, iy, ok]) * (gr[1] - gr[0])
        dy = gr[iy] + vertex(v[ix, iy - 1, ok], mid, v[ix, iy + 1, ok]) * (gr[1] - gr[0])
        o = mids[ok]
        seen = o @ m.T + t + np.stack([dx, dy], 1)
        one, nil = np.ones(len(o)), np.zeros(len(o))
        A = np.vstack([np.c_[o[:, 0], -o[:, 1], one, nil], np.c_[o[:, 1], o[:, 0], nil, one]])
        b = np.r_[seen[:, 0], seen[:, 1]]
        wt = gain
        for _ in range(25):  # the ones in the wrong place mustn't count
            w = np.sqrt(np.r_[wt, wt])
            f = np.linalg.lstsq(A * w[:, None], b * w, rcond=None)[0]
            left = np.hypot(*(b - A @ f).reshape(2, -1))
            wt = gain / (1 + (left / (1.5 * max(float(np.median(left)), 0.15))) ** 2)
        m, t = np.array([[f[0], -f[1]], [f[1], f[0]]]), f[2:]
        reach = max(reach * 0.7, 1.5 * max(unit, 0.4))
    typical = float(np.median(left))
    err = np.sqrt(np.diag(np.linalg.inv((A * (np.r_[wt, wt] / gain.mean())[:, None]).T @ A))) * typical
    return result(m, t, how="each crater", craters=len(ok), left_px=round(typical / unit, 2),
                  error={"centre_px": round(math.hypot(err[2], err[3]) / unit, 2), "size_percent": round(100 * err[0], 3),
                         "turn_deg": round(math.degrees(err[1]), 3)})
