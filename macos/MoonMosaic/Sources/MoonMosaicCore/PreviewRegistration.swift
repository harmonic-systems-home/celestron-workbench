import Foundation

/// A light registration for the field preview: each tile placed where its
/// overlaps with its neighbours say it is, not where the mount was told to
/// aim (2026-12-17: the gotos ended up to 112″ short, and the preview's
/// doubled limb looked like a gap). Then the Moon's limb is fitted, and the
/// sunlit disk not covered by any tile is found: the answer to "do I need
/// another run?".
///
/// Everything is at the preview's 4× binning. The desktop stitch
/// (moon_process.py) still places tiles properly; this only has to be
/// right to a few binned pixels.
public enum PreviewRegistration {
    /// One pair's measured shift: b's content sits `dx, dy` (binned pixels)
    /// further than planned from a's, and how sure the match is (0–1).
    public struct Link: Sendable, Equatable {
        public let a: Int
        public let b: Int
        public let dx: Double
        public let dy: Double
        public let score: Double
        public var used = true
    }

    public struct Result: Sendable {
        /// Each tile's place against its planned one (binned pixels): tiles
        /// no link reaches stay where they were aimed (0, 0).
        public let offsets: [Int: (dx: Double, dy: Double)]
        public let links: [Link]
        /// Tiles placed by at least one link.
        public let placed: Set<Int>
        /// Tiles no link placed, moved onto the limb's circle instead.
        public var limbPlaced: Set<Int> = []
    }

    /// Lines up the tiles' 4×-binned images (`tw`×`th`, values 0–1).
    /// `search`: the largest aiming error looked for, binned pixels; by
    /// default a third of the frame's height (90 binned pixels, 220″ on the
    /// ASI482; 2026-11-23's bottom row was left 70 short).
    public static func register(
        plan: MosaicPlan, images: [Int: [Float]], tw: Int, th: Int, search: Int? = nil
    ) -> Result {
        let range = search ?? max(12, th / 3)
        let tiles = plan.tiles.filter { images[$0.id] != nil }
        var links: [Link] = []
        for (i, a) in tiles.enumerated() {
            for b in tiles[(i + 1)...] {
                let px = (b.center.x - a.center.x) / 4
                let py = (b.center.y - a.center.y) / 4
                // Neighbours only: frames that overlap as planned.
                guard abs(px) < Double(tw) * 0.95, abs(py) < Double(th) * 0.95 else { continue }
                guard let ia = images[a.id], let ib = images[b.id],
                    let m = match(ia, ib, tw: tw, th: th, planned: (px, py), range: range)
                else { continue }
                links.append(Link(a: a.id, b: b.id, dx: m.dx, dy: m.dy, score: m.score))
            }
        }
        var offsets = solve(tiles: tiles.map(\.id), links: links)
        // Robustly: a link far from the rest's solution is a false match.
        for tol in [8.0, 4.0] {
            var changed = false
            for i in links.indices where links[i].used {
                let l = links[i]
                guard let oa = offsets[l.a], let ob = offsets[l.b] else { continue }
                let r = hypot(ob.dx - oa.dx - l.dx, ob.dy - oa.dy - l.dy)
                if r > tol {
                    links[i].used = false
                    changed = true
                }
            }
            if changed { offsets = solve(tiles: tiles.map(\.id), links: links) }
        }
        var placed = Set<Int>()
        for l in links where l.used {
            placed.insert(l.a)
            placed.insert(l.b)
        }
        return Result(offsets: offsets, links: links, placed: placed)
    }

    /// The shift of b against a that best matches their shared strip, by
    /// normalised correlation of the band-passed images: first at twice the
    /// binning over the whole range, then refined. Nil when the strip holds
    /// too little Moon or detail, or the best match isn't clearly best.
    static func match(
        _ a: [Float], _ b: [Float], tw: Int, th: Int, planned: (Double, Double), range: Int
    ) -> (dx: Double, dy: Double, score: Double)? {
        let fa = bandPass(a, tw, th)
        let fb = bandPass(b, tw, th)
        // Coarse: about 135 pixels high (a 1080-row frame's binned image
        // halved), the whole range. Coarser loses the full Moon's faint
        // detail (2026-11-23: a third left 1% of the disk looking uncovered).
        let f = max(2, th / 135)
        let (a2, b2) = (shrink(fa, tw, th, f), shrink(fb, tw, th, f))
        let (w2, h2) = (tw / f, th / f)
        let r2 = (range + f - 1) / f
        let (p2x, p2y) = (Int((planned.0 / Double(f)).rounded()), Int((planned.1 / Double(f)).rounded()))
        var scores: [(s: Double, x: Int, y: Int)] = []
        for sy in -r2...r2 {
            for sx in -r2...r2 {
                if let s = ncc(a2, b2, w2, h2, dx: p2x + sx, dy: p2y + sy, step: 1, minCount: 1200 / (f * f)) {
                    scores.append((s, sx, sy))
                }
            }
        }
        guard let best = scores.max(by: { $0.s < $1.s }), best.s > 0.25 else { return nil }
        // At the window's edge: the true shift is likely further out.
        guard abs(best.x) < r2, abs(best.y) < r2 else { return nil }
        // Clearly best: nothing else as good away from it (a limb alone, or a
        // bland strip, matches along a whole line).
        let rival = scores.filter { abs($0.x - best.x) > 2 || abs($0.y - best.y) > 2 }.map(\.s).max() ?? 0
        guard best.s - rival > 0.06 else { return nil }
        // Refine at the full binning.
        let (pxi, pyi) = (f * p2x, f * p2y)
        var fine: (s: Double, x: Int, y: Int) = (-1, 0, 0)
        for sy in (f * best.y - f)...(f * best.y + f) {
            for sx in (f * best.x - f)...(f * best.x + f) {
                if let s = ncc(fa, fb, tw, th, dx: pxi + sx, dy: pyi + sy, step: 1, minCount: 800), s > fine.s {
                    fine = (s, sx, sy)
                }
            }
        }
        guard fine.s > 0.25 else { return nil }
        return (Double(pxi + fine.x) - planned.0, Double(pyi + fine.y) - planned.1, fine.s)
    }

    /// Normalised correlation where b's top-left sits at (dx, dy) in a's
    /// pixels, over the pixels both cover and where either has detail.
    static func ncc(
        _ a: [Float], _ b: [Float], _ w: Int, _ h: Int, dx: Int, dy: Int, step: Int, minCount: Int
    ) -> Double? {
        let x0 = max(0, dx), x1 = min(w, w + dx)
        let y0 = max(0, dy), y1 = min(h, h + dy)
        guard x1 - x0 >= 6, y1 - y0 >= 6 else { return nil }
        var (sa, sb, saa, sbb, sab) = (0.0, 0.0, 0.0, 0.0, 0.0)
        var n = 0
        for y in stride(from: y0, to: y1, by: step) {
            let ra = y * w
            let rb = (y - dy) * w - dx
            for x in stride(from: x0, to: x1, by: step) {
                let va = Double(a[ra + x])
                let vb = Double(b[rb + x])
                sa += va
                sb += vb
                saa += va * va
                sbb += vb * vb
                sab += va * vb
                n += 1
            }
        }
        guard n >= minCount else { return nil }
        let nn = Double(n)
        let va = saa - sa * sa / nn
        let vb = sbb - sb * sb / nn
        // Too little detail in the shared strip (sky, or a bland mare).
        guard va > 2e-6 * nn, vb > 2e-6 * nn else { return nil }
        return (sab - sa * sb / nn) / sqrt(va * vb)
    }

    /// Structure of a few to a dozen pixels: the image less its 9×9 box
    /// mean (brightness differences and vignetting drop out), lightly
    /// smoothed (noise).
    static func bandPass(_ p: [Float], _ w: Int, _ h: Int) -> [Float] {
        let wide = boxBlur(p, w, h, radius: 4)
        let narrow = boxBlur(p, w, h, radius: 1)
        return zip(narrow, wide).map { $0 - $1 }
    }

    static func boxBlur(_ p: [Float], _ w: Int, _ h: Int, radius r: Int) -> [Float] {
        var tmp = [Float](repeating: 0, count: w * h)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            var s: Float = 0
            var n: Float = 0
            for x in 0..<min(w, r + 1) {
                s += p[y * w + x]
                n += 1
            }
            for x in 0..<w {
                tmp[y * w + x] = s / n
                if x + r + 1 < w {
                    s += p[y * w + x + r + 1]
                    n += 1
                }
                if x - r >= 0 {
                    s -= p[y * w + x - r]
                    n -= 1
                }
            }
        }
        for x in 0..<w {
            var s: Float = 0
            var n: Float = 0
            for y in 0..<min(h, r + 1) {
                s += tmp[y * w + x]
                n += 1
            }
            for y in 0..<h {
                out[y * w + x] = s / n
                if y + r + 1 < h {
                    s += tmp[(y + r + 1) * w + x]
                    n += 1
                }
                if y - r >= 0 {
                    s -= tmp[(y - r) * w + x]
                    n -= 1
                }
            }
        }
        return out
    }

    static func shrink(_ p: [Float], _ w: Int, _ h: Int, _ f: Int) -> [Float] {
        let (w2, h2) = (w / f, h / f)
        var out = [Float](repeating: 0, count: w2 * h2)
        let n = Float(f * f)
        for y in 0..<h2 {
            for x in 0..<w2 {
                var s: Float = 0
                for dy in 0..<f {
                    let row = (f * y + dy) * w + f * x
                    for dx in 0..<f { s += p[row + dx] }
                }
                out[y * w2 + x] = s / n
            }
        }
        return out
    }

    /// Offsets that best agree with the used links, each tile held lightly
    /// to where it was aimed (so tiles no link reaches stay there, and the
    /// group as a whole doesn't drift).
    static func solve(tiles: [Int], links: [Link]) -> [Int: (dx: Double, dy: Double)] {
        let n = tiles.count
        guard n > 0 else { return [:] }
        let index = Dictionary(uniqueKeysWithValues: tiles.enumerated().map { ($1, $0) })
        let prior = 0.01
        var m = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        var bx = [Double](repeating: 0, count: n)
        var by = [Double](repeating: 0, count: n)
        for i in 0..<n { m[i][i] = prior }
        for l in links where l.used {
            guard let i = index[l.a], let j = index[l.b] else { continue }
            let w = l.score
            m[i][i] += w
            m[j][j] += w
            m[i][j] -= w
            m[j][i] -= w
            // o_b − o_a = d
            bx[j] += w * l.dx
            bx[i] -= w * l.dx
            by[j] += w * l.dy
            by[i] -= w * l.dy
        }
        let x = gauss(m, bx)
        let y = gauss(m, by)
        var out: [Int: (dx: Double, dy: Double)] = [:]
        for (t, i) in index { out[t] = (x[i], y[i]) }
        return out
    }

    static func gauss(_ m0: [[Double]], _ b0: [Double]) -> [Double] {
        var m = m0
        var b = b0
        let n = b.count
        for c in 0..<n {
            let p = (c..<n).max { abs(m[$0][c]) < abs(m[$1][c]) }!
            m.swapAt(c, p)
            b.swapAt(c, p)
            let d = m[c][c]
            guard abs(d) > 1e-12 else { continue }
            for r in (c + 1)..<n where m[r][c] != 0 {
                let f = m[r][c] / d
                for k in c..<n { m[r][k] -= f * m[c][k] }
                b[r] -= f * b[c]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = b[r]
            for k in (r + 1)..<n { s -= m[r][k] * x[k] }
            x[r] = abs(m[r][r]) > 1e-12 ? s / m[r][r] : 0
        }
        return x
    }
}

/// How much of the sunlit Moon the preview covers.
public struct PreviewCoverage: Sendable, Equatable {
    /// The Moon's disk in the preview (pixels), fitted to its sunlit limb
    /// (or where the plan put it, when too little limb shows).
    public let centreX: Double
    public let centreY: Double
    public let radius: Double
    public let limbFitted: Bool
    /// Pixels of the disk that should hold sunlit Moon but no tile covers.
    public let gapPixels: Int
    /// The gap's share of the sunlit Moon the preview should show.
    public let gapFraction: Double
    /// Each gap's tiles (nearest tile centres) and size (pixels).
    public let gaps: [Gap]
    /// Gap pixels, row by row (true: a gap), to draw.
    public let mask: [Bool]

    public struct Gap: Sendable, Equatable {
        public let tiles: [Int]
        public let pixels: Int
    }

    /// `pixels`/`weight`: the preview and how much tile covers each pixel
    /// (0: none). `start`: the limb's circle from an earlier pass, or where
    /// the plan put the Moon; `radius`: the plan's. `tileCentres`: each
    /// tile's centre in the preview, to name gaps. `sun`: toward the Sun
    /// from the ephemeris (x, y in the camera frame, z toward us); without
    /// it, the phase and the Sun's direction that best explain the
    /// preview's own lit and dark pixels.
    static func measure(
        pixels: [Float], weight: [Float], width: Int, height: Int, start: (Double, Double, Double), radius: Double,
        tileCentres: [Int: (Double, Double)], sun known: (Double, Double, Double)? = nil
    ) -> PreviewCoverage {
        let fit = limbCircle(
            pixels: pixels, weight: weight, width: width, height: height, start: (start.0, start.1), radius: start.2)
        let (cx, cy, r) = fit ?? start
        // Sunlit or not: against the disk's typical brightness (a dark
        // mare at full Moon is about half the highlands').
        var inDisk: [Float] = []
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) where weight[y * width + x] > 0 {
                if hypot(Double(x) - cx, Double(y) - cy) < r { inDisk.append(pixels[y * width + x]) }
            }
        }
        inDisk.sort()
        let dark = inDisk.isEmpty ? 0.05 : max(0.03, 0.15 * inDisk[inDisk.count * 9 / 10])
        // Which part of the disk the Sun lights: the phase and the Sun's
        // direction that best explain the covered pixels (a sphere lit from
        // s, seen from +z). Then a gap is sunlit disk that no tile covers or
        // that a tile shows as sky (one aimed off the Moon).
        func normal(_ x: Int, _ y: Int) -> (Double, Double, Double)? {
            let (u, v) = ((Double(x) - cx) / r, (Double(y) - cy) / r)
            let q = 1 - u * u - v * v
            return q > 0 ? (u, v, sqrt(q)) : nil
        }
        var samples: [((Double, Double, Double), Bool)] = []
        for y in stride(from: 0, to: height, by: 6) {
            for x in stride(from: 0, to: width, by: 6) where weight[y * width + x] > 0 {
                if let n = normal(x, y) { samples.append((n, pixels[y * width + x] > dark)) }
            }
        }
        var sun = known ?? (0.0, 0.0, 1.0)
        var bestAgree = -1
        if known == nil {
            for phase in stride(from: 0.0, through: 170.0, by: 5.0) {
                for dir in stride(from: 0.0, to: phase == 0 ? 1 : 360.0, by: 5.0) {
                    let (p, d) = (phase * .pi / 180, dir * .pi / 180)
                    let sv = (sin(p) * cos(d), sin(p) * sin(d), cos(p))
                    var agree = 0
                    for (n, lit) in samples where (n.0 * sv.0 + n.1 * sv.1 + n.2 * sv.2 > 0) == lit { agree += 1 }
                    if agree > bestAgree {
                        bestAgree = agree
                        sun = sv
                    }
                }
            }
        }
        var mask = [Bool](repeating: false, count: width * height)
        var expected = 0
        for y in 0..<height {
            for x in 0..<width {
                guard hypot(Double(x) - cx, Double(y) - cy) < r - 2, let n = normal(x, y) else { continue }
                // The Sun's height there (sine): near the terminator the
                // shading is soft and shadows are long, so only a tile
                // showing sky where the Sun stands well up counts.
                let h = n.0 * sun.0 + n.1 * sun.1 + n.2 * sun.2
                guard h > 0.05 else { continue }
                expected += 1
                let i = y * width + x
                if weight[i] <= 0 || (h > 0.3 && pixels[i] < dark) { mask[i] = true }
            }
        }
        // Gaps as connected groups, each named by its nearest tiles; specks
        // (a dark crater floor, a tile's corner) don't count.
        var seen = [Bool](repeating: false, count: width * height)
        var gaps: [Gap] = []
        var kept = 0
        for start in 0..<(width * height) where mask[start] && !seen[start] {
            var stack = [start]
            seen[start] = true
            var members: [Int] = []
            while let i = stack.popLast() {
                members.append(i)
                let (x, y) = (i % width, i / width)
                for (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
                where nx >= 0 && ny >= 0 && nx < width && ny < height {
                    let j = ny * width + nx
                    if mask[j] && !seen[j] {
                        seen[j] = true
                        stack.append(j)
                    }
                }
            }
            if members.count < 40 {
                for i in members { mask[i] = false }
                continue
            }
            kept += members.count
            let mx = members.reduce(0.0) { $0 + Double($1 % width) } / Double(members.count)
            let my = members.reduce(0.0) { $0 + Double($1 / width) } / Double(members.count)
            let near = tileCentres.sorted {
                hypot($0.value.0 - mx, $0.value.1 - my) < hypot($1.value.0 - mx, $1.value.1 - my)
            }
            gaps.append(Gap(tiles: Array(near.prefix(2).map(\.key)).sorted(), pixels: members.count))
        }
        gaps.sort { $0.pixels > $1.pixels }
        return PreviewCoverage(
            centreX: cx, centreY: cy, radius: r, limbFitted: fit != nil, gapPixels: kept,
            gapFraction: Double(kept) / Double(max(1, expected)), gaps: gaps, mask: mask)
    }

    /// Sharp limb points: steps from sunlit Moon down to sky that stays
    /// dark further out, every pixel looked at covered. `weight` nil: all
    /// covered.
    static func limbPoints(pixels: [Float], weight: [Float]?, width: Int, height: Int) -> [(Double, Double)] {
        let k = 3
        var pts: [(Double, Double)] = []
        // Levels from the image itself: the sky's, and the Moon's typical.
        var vals: [Float] = []
        for i in stride(from: 0, to: pixels.count, by: 7) where weight == nil || weight![i] > 0 { vals.append(pixels[i]) }
        vals.sort()
        guard vals.count > 50 else { return [] }
        let sky = vals[vals.count / 20]
        let moon = vals[vals.count * 199 / 200]  // a limb tile can be mostly sky
        let contrast = moon - sky
        guard contrast > 0.08 else { return [] }
        func v(_ x: Int, _ y: Int) -> Float? {
            guard x >= 0, y >= 0, x < width, y < height else { return nil }
            if let weight, weight[y * width + x] <= 0 { return nil }
            return pixels[y * width + x]
        }
        for y in (k * 3)..<max(k * 3, height - k * 3) {
            for x in (k * 3)..<max(k * 3, width - k * 3) {
                guard let c = v(x, y), let l = v(x - 1, y), let r = v(x + 1, y), let u = v(x, y - 1),
                    let d = v(x, y + 1)
                else { continue }
                let (gx, gy) = (Double(r - l) / 2, Double(d - u) / 2)
                let mag = hypot(gx, gy)
                guard mag > 0.04 * Double(contrast) else { continue }
                let (nx, ny) = (gx / mag, gy / mag)  // toward brighter
                func at(_ s: Double) -> Float? { v(x + Int((nx * s).rounded()), y + Int((ny * s).rounded())) }
                guard let bright = at(Double(k)), let dark = at(-Double(k)), let far = at(-3 * Double(k)),
                    let ahead = at(1), let behind = at(-1)
                else { continue }
                guard bright > sky + 0.35 * contrast, dark < sky + 0.12 * contrast, far <= dark + 0.03 * contrast
                else { continue }
                guard mag >= Double(abs(ahead - c)), mag >= Double(abs(c - behind)) else { continue }
                pts.append((Double(x), Double(y)))
            }
        }
        return pts
    }

    /// The disk's circle through the preview's sharp limb. The radius may
    /// differ a little from the plan's (its scale is the calibration's).
    static func limbCircle(
        pixels: [Float], weight: [Float], width: Int, height: Int, start: (Double, Double), radius: Double
    ) -> (Double, Double, Double)? {
        let pts = limbPoints(pixels: pixels, weight: weight, width: width, height: height)
        guard pts.count >= 30 else { return nil }
        var (cx, cy, r) = (start.0, start.1, radius)
        for tol in [0.25 * radius, 0.12 * radius, 0.06 * radius, 0.03 * radius, 6.0, 3.0] {
            for _ in 0..<3 {
                let inl = pts.filter { abs(hypot($0.0 - cx, $0.1 - cy) - r) < tol }
                guard inl.count >= 30 else { return nil }
                // Gauss–Newton on Σ(|p − c| − r)², the radius free.
                for _ in 0..<6 {
                    var a = [[Double]](repeating: [0, 0, 0], count: 3)
                    var b = [0.0, 0.0, 0.0]
                    for p in inl {
                        let (dx, dy) = (cx - p.0, cy - p.1)
                        let d = max(1e-6, hypot(dx, dy))
                        let j = [dx / d, dy / d, -1.0]
                        let res = d - r
                        for m in 0..<3 {
                            for n in 0..<3 { a[m][n] += j[m] * j[n] }
                            b[m] -= j[m] * res
                        }
                    }
                    let s = PreviewRegistration.gauss(a, b)
                    cx += s[0]
                    cy += s[1]
                    r += s[2]
                }
            }
        }
        // A limb arc too short to size the circle: keep the plan's radius.
        guard r > 0.85 * radius, r < 1.15 * radius else { return nil }
        return (cx, cy, r)
    }

    /// How far to move a tile (top-left at `at` in the preview) so the
    /// limb in its image lies on `circle`: mostly across the limb, which
    /// the limb fixes; along it, only as much as its curve says. Nil when
    /// the tile shows too little limb, or no move fits it.
    static func snapToLimb(
        image: [Float], tw: Int, th: Int, at: (Double, Double), circle: (Double, Double, Double)
    ) -> (Double, Double)? {
        let pts = limbPoints(pixels: image, weight: nil, width: tw, height: th).map { ($0.0 + at.0, $0.1 + at.1) }
        guard pts.count >= 15 else { return nil }
        let (cx, cy, r) = circle
        // First straight across the limb by the median distance (the mount
        // can leave a limb tile further out than the overlaps' search).
        let d0 = pts.map { hypot($0.0 - cx, $0.1 - cy) - r }.sorted()[pts.count / 2]
        guard abs(d0) < 0.3 * r else { return nil }
        let mx = pts.reduce(0.0) { $0 + $1.0 } / Double(pts.count) - cx
        let my = pts.reduce(0.0) { $0 + $1.1 } / Double(pts.count) - cy
        let mn = max(1e-9, hypot(mx, my))
        var s = (-d0 * mx / mn, -d0 * my / mn)
        for tol in [60.0, 25.0, 10.0, 5.0] {
            for _ in 0..<5 {
                var (a11, a12, a22, b1, b2) = (1.0, 0.0, 1.0, 0.0, 0.0)  // a light hold where it is
                var n = 0
                for p in pts {
                    let (dx, dy) = (p.0 + s.0 - cx, p.1 + s.1 - cy)
                    let d = max(1e-6, hypot(dx, dy))
                    let res = d - r
                    guard abs(res) < tol else { continue }
                    let (jx, jy) = (dx / d, dy / d)
                    a11 += jx * jx
                    a12 += jx * jy
                    a22 += jy * jy
                    b1 -= jx * res
                    b2 -= jy * res
                    n += 1
                }
                guard n >= 15 else { return nil }
                let det = a11 * a22 - a12 * a12
                s.0 += (a22 * b1 - a12 * b2) / det
                s.1 += (a11 * b2 - a12 * b1) / det
            }
        }
        // It fits: most of its limb on the circle.
        let on = pts.filter { abs(hypot($0.0 + s.0 - cx, $0.1 + s.1 - cy) - r) < 3 }.count
        guard Double(on) > 0.5 * Double(pts.count) else { return nil }
        return s
    }
}
