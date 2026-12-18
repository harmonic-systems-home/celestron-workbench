import Foundation

/// The field check (ADR 0019): each tile's quick stack placed (4× binned)
/// where its overlaps with its neighbours put it (PreviewRegistration), or
/// at its planned position when nothing links it; overlaps feathered; tiles
/// flagged that need another go; and the sunlit Moon no tile covers.
public struct MosaicPreview: Sendable {
    public let width: Int
    public let height: Int
    /// 0–1 brightness, row by row.
    public let pixels: [Float]
    /// Tiles not captured, failed, or much softer than the rest.
    public let missing: [Int]
    public let failed: [Int]
    public let soft: [Int]
    /// Each tile's rectangle in the preview (x, y, width, height), for drawing.
    public let rects: [Int: (x: Int, y: Int, w: Int, h: Int)]
    /// How the tiles were lined up (nil: placed as planned).
    public var registration: PreviewRegistration.Result? = nil
    /// The sunlit Moon no tile covers.
    public var coverage: PreviewCoverage? = nil

    public static func make(
        plan: MosaicPlan, stacks: [Int: QuickStack], states: [Int: TileState],
        softFraction: Double = 0.6, register: Bool = true, sun: (x: Double, y: Double, z: Double)? = nil
    ) -> MosaicPreview {
        let (tw, th) = (plan.frameWidth / 4, plan.frameHeight / 4)
        var images: [Int: [Float]] = [:]
        for tile in plan.tiles {
            if let image = stacks[tile.id]?.image(), image.width == tw, image.height == th {
                images[tile.id] = image.pixels
            }
        }
        var reg = register ? PreviewRegistration.register(plan: plan, images: images, tw: tw, th: th) : nil
        // The canvas: every tile's planned place, with room for the aiming
        // error and the whole disk, the Moon's centre (the plan's origin)
        // at (-minX, -minY).
        let pad = register ? Double(max(12, th / 3) + 8) : 0
        let rMoon = plan.moonRadiusPixels / 4
        let xs = plan.tiles.map { $0.center.x / 4 }
        let ys = plan.tiles.map { $0.center.y / 4 }
        let minX = min((xs.min() ?? 0) - Double(tw) / 2 - pad, register ? -rMoon - pad : .infinity)
        let minY = min((ys.min() ?? 0) - Double(th) / 2 - pad, register ? -rMoon - pad : .infinity)
        let width = Int((max((xs.max() ?? 0) + Double(tw) / 2 + pad, register ? rMoon + pad : -.infinity) - minX).rounded(.up))
        let height = Int((max((ys.max() ?? 0) + Double(th) / 2 + pad, register ? rMoon + pad : -.infinity) - minY).rounded(.up))
        var offsets: [Int: (dx: Double, dy: Double)] = [:]
        if let reg {
            // Tiles no overlap places (the limb's, the glow's) move as the
            // rest say: the mount's errors run alike from tile to tile, and
            // the plan's scale and turn can be a few per cent off the sky's
            // (2026-11-23: ×1.09, 2026-12-17: ×1.04 and 2.3°), so a turn,
            // a scale and a shift fitted to the placed tiles' moves.
            let model = similarity(plan.tiles.filter { reg.placed.contains($0.id) }.compactMap { t in
                reg.offsets[t.id].map { ((t.center.x / 4, t.center.y / 4), $0) }
            })
            // Held within the aiming error of the placed tiles' typical move:
            // a model fitted to the middle tiles can run wild at the edges.
            let placed = reg.placed.compactMap { reg.offsets[$0] }
            let m = (dx: median(placed.map(\.dx)), dy: median(placed.map(\.dy)))
            let most = Double(max(12, th / 3))
            for t in plan.tiles {
                if reg.placed.contains(t.id) {
                    offsets[t.id] = reg.offsets[t.id]
                } else {
                    let p = model(t.center.x / 4, t.center.y / 4)
                    offsets[t.id] = (m.dx + max(-most, min(most, p.dx - m.dx)), m.dy + max(-most, min(most, p.dy - m.dy)))
                }
            }
        }
        func offset(_ id: Int) -> (dx: Double, dy: Double) { offsets[id] ?? (0, 0) }
        func render(_ ids: Set<Int>) -> (sum: [Float], weight: [Float], rects: [Int: (x: Int, y: Int, w: Int, h: Int)]) {
            var sum = [Float](repeating: 0, count: max(width * height, 1))
            var weight = [Float](repeating: 0, count: max(width * height, 1))
            var rects: [Int: (x: Int, y: Int, w: Int, h: Int)] = [:]
            // Feathering: weight falls to zero at a tile's edges.
            let feather = { (i: Int, n: Int) -> Float in
                let d = Float(min(i, n - 1 - i)) / Float(max(n / 6, 1))
                return min(1, max(0.02, d))
            }
            for tile in plan.tiles {
                let o = offset(tile.id)
                let x0 = Int((tile.center.x / 4 + o.dx - Double(tw) / 2 - minX).rounded())
                let y0 = Int((tile.center.y / 4 + o.dy - Double(th) / 2 - minY).rounded())
                rects[tile.id] = (x0, y0, tw, th)
                guard ids.contains(tile.id), let image = images[tile.id] else { continue }
                for y in 0..<th {
                    let py = y0 + y
                    guard py >= 0, py < height else { continue }
                    for x in 0..<tw {
                        let px = x0 + x
                        guard px >= 0, px < width else { continue }
                        let w = feather(x, tw) * feather(y, th)
                        sum[py * width + px] += image[y * tw + x] * w
                        weight[py * width + px] += w
                    }
                }
            }
            return (sum, weight, rects)
        }
        var circle: (Double, Double, Double)?
        if let r = reg {
            // The limb's circle from the tiles the overlaps placed; then each
            // tile they didn't is moved so its own stretch of limb lies on it.
            let first = render(r.placed)
            let px = zip(first.sum, first.weight).map { $1 > 0 ? $0 / $1 : 0 }
            circle = PreviewCoverage.limbCircle(
                pixels: px, weight: first.weight, width: width, height: height,
                start: (-minX + (r.placed.isEmpty ? 0 : median(r.placed.compactMap { offsets[$0]?.dx })),
                        -minY + (r.placed.isEmpty ? 0 : median(r.placed.compactMap { offsets[$0]?.dy }))),
                radius: rMoon)
            if let c = circle {
                var snapped = Set<Int>()
                for t in plan.tiles where !r.placed.contains(t.id) {
                    guard let image = images[t.id] else { continue }
                    let rect = first.rects[t.id]!
                    if let s = PreviewCoverage.snapToLimb(image: image, tw: tw, th: th, at: (Double(rect.x), Double(rect.y)), circle: c) {
                        let o = offset(t.id)
                        offsets[t.id] = (o.dx + s.0, o.dy + s.1)
                        snapped.insert(t.id)
                    }
                }
                reg?.limbPlaced = snapped
            }
        }
        let (sum, weight, rects) = render(Set(images.keys))
        let pixels = zip(sum, weight).map { $1 > 0 ? $0 / $1 : 0 }
        var missing: [Int] = []
        var failed: [Int] = []
        var sharpness: [Int: Double] = [:]
        for tile in plan.tiles {
            switch states[tile.id] {
            case .done(_, _, let s): sharpness[tile.id] = s
            case .failed: failed.append(tile.id)
            // A dark tile not taken isn't missing: it waits for earthshine.
            default: if tile.lit { missing.append(tile.id) }
            }
        }
        // Soft against its neighbours, in the strips they share: the same
        // part of the Moon in both, so the content (mare or highland, near
        // the terminator or not) cancels (2026-11-20: a whole-tile score
        // flagged 15 tiles whose content was just smooth). A tile with no
        // neighbour to compare falls back to its score against the sunlit
        // tiles' median.
        var ratios: [Int: [Double]] = [:]
        let tiles = plan.tiles.filter { images[$0.id] != nil && sharpness[$0.id] != nil }
        for (i, a) in tiles.enumerated() {
            for b in tiles[(i + 1)...] {
                guard let (ea, eb) = overlapEnergy(a, b, images, tw, th, offset(b.id).dx - offset(a.id).dx, offset(b.id).dy - offset(a.id).dy) else { continue }
                ratios[a.id, default: []].append(ea / eb)
                ratios[b.id, default: []].append(eb / ea)
            }
        }
        let litScores = plan.tiles.filter(\.lit).compactMap { sharpness[$0.id] }.sorted()
        let median = litScores.isEmpty ? 0 : litScores[litScores.count / 2]
        // A tile that is nearly all sky (the glow beyond the limb) has no
        // detail to be soft in: its score is only noise (2026-11-23: every
        // glow tile at full Moon was flagged).
        func moonFraction(_ id: Int) -> Double {
            guard let px = images[id], !px.isEmpty else { return 0 }
            return Double(px.lazy.filter { $0 > 0.1 }.count) / Double(px.count)
        }
        var soft: [Int] = []
        for (id, s) in sharpness {
            if let r = ratios[id], !r.isEmpty {
                let m = r.sorted()[r.count / 2]
                if m < softFraction { soft.append(id) }
            } else if plan.tiles.first(where: { $0.id == id })?.lit ?? true, moonFraction(id) >= 0.1,
                s < softFraction * median
            {
                soft.append(id)
            }
        }
        soft.sort()
        var preview = MosaicPreview(
            width: width, height: height, pixels: pixels, missing: missing, failed: failed,
            soft: soft, rects: rects)
        preview.registration = reg
        if register {
            var centres: [Int: (Double, Double)] = [:]
            for t in plan.tiles {
                if let r = rects[t.id] { centres[t.id] = (Double(r.x) + Double(tw) / 2, Double(r.y) + Double(th) / 2) }
            }
            preview.coverage = PreviewCoverage.measure(
                pixels: pixels, weight: weight, width: width, height: height,
                start: circle ?? (-minX, -minY, rMoon), radius: rMoon, tileCentres: centres,
                sun: sun.map { ($0.x, $0.y, $0.z) })
        }
        return preview
    }

    /// The move o = [a −b; b a]·p + t that best fits the placed tiles'
    /// moves (p: their planned centres): a small turn and scale and a
    /// shift. With fewer than three, their median move.
    static func similarity(
        _ pairs: [((Double, Double), (dx: Double, dy: Double))]
    ) -> (Double, Double) -> (dx: Double, dy: Double) {
        let m = (dx: median(pairs.map(\.1.dx)), dy: median(pairs.map(\.1.dy)))
        guard pairs.count >= 3 else { return { _, _ in m } }
        var a = [[Double]](repeating: [0, 0, 0, 0], count: 4)
        var b = [0.0, 0.0, 0.0, 0.0]
        for ((x, y), o) in pairs {
            for (row, v) in [([x, -y, 1, 0], o.dx), ([y, x, 0, 1], o.dy)] {
                for i in 0..<4 {
                    for j in 0..<4 { a[i][j] += row[i] * row[j] }
                    b[i] += row[i] * v
                }
            }
        }
        for i in 0..<4 { a[i][i] += 1e-6 }
        let p = PreviewRegistration.gauss(a, b)
        return { x, y in (p[0] * x - p[1] * y + p[2], p[1] * x + p[0] * y + p[3]) }
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Gradient energy of two tiles in the strip they share (4× binned,
    /// inset for aiming error), counting only pixels that are Moon in both;
    /// nil when the strip holds too little Moon to judge.
    static func overlapEnergy(
        _ a: Tile, _ b: Tile, _ images: [Int: [Float]], _ tw: Int, _ th: Int, _ ox: Double = 0, _ oy: Double = 0
    ) -> (Double, Double)? {
        guard let ia = images[a.id], let ib = images[b.id] else { return nil }
        // b's top-left in a's pixels.
        let dx = Int(((b.center.x - a.center.x) / 4 + ox).rounded())
        let dy = Int(((b.center.y - a.center.y) / 4 + oy).rounded())
        let inset = 6
        let x0 = max(0, dx) + inset, x1 = min(tw, tw + dx) - inset
        let y0 = max(0, dy) + inset, y1 = min(th, th + dy) - inset
        guard x1 - x0 >= 8, y1 - y0 >= 8 else { return nil }
        var (ea, eb, n) = (0.0, 0.0, 0)
        for y in y0..<y1 {
            for x in x0..<x1 {
                let (bx, by) = (x - dx, y - dy)
                guard bx >= 1, by >= 1, bx < tw - 1, by < th - 1, x >= 1, y >= 1, x < tw - 1, y < th - 1 else { continue }
                let pa = y * tw + x
                let pb = by * tw + bx
                guard ia[pa] > 0.1, ib[pb] > 0.1 else { continue }
                let gax = Double(ia[pa + 1] - ia[pa - 1]), gay = Double(ia[pa + tw] - ia[pa - tw])
                let gbx = Double(ib[pb + 1] - ib[pb - 1]), gby = Double(ib[pb + tw] - ib[pb - tw])
                ea += gax * gax + gay * gay
                eb += gbx * gbx + gby * gby
                n += 1
            }
        }
        guard n >= 200, ea > 0, eb > 0 else { return nil }
        return (ea, eb)
    }
}
