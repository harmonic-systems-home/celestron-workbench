import Foundation

/// An offset on the sky, in arcseconds: `x` along azimuth as seen on the sky
/// (Δazimuth × cos altitude), `y` along altitude.
public struct SkyOffset: Sendable, Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// A shift in the image, in pixels: x right, y down.
public struct PixelOffset: Sendable, Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// How the image moves when the pointing moves relative to the Moon
/// (ADR 0019): a 2×2 matrix in pixels per arcsecond, measured from two
/// calibration moves, so the camera can sit at any angle and either way up.
public struct CameraCalibration: Sendable, Equatable {
    /// image = [[a, b], [c, d]] · sky
    public let a: Double
    public let b: Double
    public let c: Double
    public let d: Double

    public init(a: Double, b: Double, c: Double, d: Double) {
        (self.a, self.b, self.c, self.d) = (a, b, c, d)
    }

    /// From two moves: each the change in pointing relative to the Moon
    /// (the mount's move minus the Moon's own motion meanwhile) and the image
    /// shift it caused. The moves must not be parallel.
    public init?(
        _ m1: (sky: SkyOffset, image: PixelOffset), _ m2: (sky: SkyOffset, image: PixelOffset)
    ) {
        // P = M S, so M = P S⁻¹.
        let det = m1.sky.x * m2.sky.y - m2.sky.x * m1.sky.y
        guard abs(det) > 1e-6 else { return nil }
        let (s11, s12, s21, s22) = (
            m2.sky.y / det, -m2.sky.x / det, -m1.sky.y / det, m1.sky.x / det
        )
        a = m1.image.x * s11 + m2.image.x * s21
        b = m1.image.x * s12 + m2.image.x * s22
        c = m1.image.y * s11 + m2.image.y * s21
        d = m1.image.y * s12 + m2.image.y * s22
    }

    public var arcsecPerPixel: Double { 1 / abs(a * d - b * c).squareRoot() }

    /// Whether the image is mirrored against a camera that sees the sky
    /// directly. With +y up on the sky and rows counting down, a direct view
    /// has det M < 0 (checked against the fake camera, both ways).
    public var mirrored: Bool { a * d - b * c > 0 }

    /// How far the camera is turned (degrees), for display: 0 when its
    /// rows run along azimuth with altitude up. The image moves against the
    /// pointing, and image rows count downwards, hence the signs.
    public var rotationDeg: Double { atan2(b, -a) * 180 / .pi }

    public func image(for sky: SkyOffset) -> PixelOffset {
        PixelOffset(x: a * sky.x + b * sky.y, y: c * sky.x + d * sky.y)
    }

    public func sky(for image: PixelOffset) -> SkyOffset {
        let det = a * d - b * c
        return SkyOffset(
            x: (d * image.x - b * image.y) / det, y: (-c * image.x + a * image.y) / det)
    }
}

/// One tile of the mosaic.
public struct Tile: Sendable, Equatable, Identifiable {
    public let id: Int
    public let row: Int
    public let column: Int
    /// Where the tile's centre is, in pixels from the Moon's centre, in the
    /// camera's frame as it was when calibrated.
    public let center: PixelOffset
    /// The pointing, relative to the Moon's centre, that puts the tile in view.
    public let pointing: SkyOffset
    /// Whether the survey saw sunlit Moon in the tile (true without a
    /// survey). Dark tiles are left for an earthshine pass.
    public var lit: Bool = true

    public init(id: Int, row: Int, column: Int, center: PixelOffset, pointing: SkyOffset, lit: Bool = true) {
        self.id = id
        self.row = row
        self.column = column
        self.center = center
        self.pointing = pointing
        self.lit = lit
    }
}

public struct MosaicPlan: Sendable, Equatable {
    public let tiles: [Tile]
    public let overlap: Double
    public let moonRadiusPixels: Double
    public let frameWidth: Int
    public let frameHeight: Int

    public init(tiles: [Tile], overlap: Double, moonRadiusPixels: Double, frameWidth: Int, frameHeight: Int) {
        self.tiles = tiles
        self.overlap = overlap
        self.moonRadiusPixels = moonRadiusPixels
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
    }
}

public enum MosaicPlanner {
    /// A grid in the camera's own frame covering the Moon's disk (plus
    /// `margin` of its radius), tiles overlapping by at least `overlap` of
    /// the frame, tiles that miss the disk dropped. Every row runs the same
    /// way (amendment 7), so each move along a row takes up the gears' slack
    /// the same way and the tiles land consistently; `serpentine` alternates
    /// instead (shorter moves between rows). `order` sets which way the rows
    /// run and which row comes first (see `trackingOrder`); by default left
    /// to right in the frame, top row first.
    ///
    /// `spread`: the fewest rows and columns that reach as far past the limb
    /// as a step's overlap, spread evenly to fit (the overlap only grows, and
    /// the count can be even). Without, a step of the frame less the overlap
    /// from a tile on the centre: always an odd count, and with a frame a
    /// large share of the Moon the outer tiles hang far past the limb
    /// (2026-11-25, a wider camera: 16 tiles where 12 covered it). The
    /// spread grid only when it takes fewer tiles: with as many rows and
    /// columns, its smaller steps can keep an extra corner tile (the ASI662:
    /// 56 against 53).
    public static func plan(
        moonDiameterDeg: Double, calibration: CameraCalibration, frameWidth: Int, frameHeight: Int,
        overlap: Double = 0.25, margin: Double = 0.03, serpentine: Bool = false,
        order: Order = Order(), spread: Bool = true
    ) -> MosaicPlan {
        func make(_ spread: Bool) -> MosaicPlan {
            layout(
                moonDiameterDeg: moonDiameterDeg, calibration: calibration, frameWidth: frameWidth,
                frameHeight: frameHeight, overlap: overlap, margin: margin, serpentine: serpentine, order: order,
                spread: spread)
        }
        let stepped = make(false)
        guard spread else { return stepped }
        let fit = make(true)
        return fit.tiles.count < stepped.tiles.count ? fit : stepped
    }

    private static func layout(
        moonDiameterDeg: Double, calibration: CameraCalibration, frameWidth: Int, frameHeight: Int,
        overlap: Double, margin: Double, serpentine: Bool, order: Order, spread: Bool
    ) -> MosaicPlan {
        let (w, h) = (Double(frameWidth), Double(frameHeight))
        let radius = moonDiameterDeg / 2 * 3600 / calibration.arcsecPerPixel
        let reach = radius * (1 + margin)
        // Each tile's own share of the grid is its step around its centre;
        // the shares fit together without gaps, so the tiles whose shares
        // reach the Moon cover it, and the overlap beyond each share takes
        // up aiming error. The outermost frames reach at least half the
        // overlap past the limb, as when the shares just reach it.
        func steps(_ size: Double) -> (n: Int, step: Double, first: Double) {
            let most = size * (1 - overlap)
            if spread {
                let n = max(1, Int((2 * reach / most - 1e-9).rounded(.up)))
                let step = n > 1 ? (2 * reach - most) / Double(n - 1) : most
                return (n, step, -Double(n - 1) / 2 * step)
            }
            let half = Int(((reach - most / 2) / most).rounded(.up))
            return (2 * half + 1, most, -Double(half) * most)
        }
        let (cols, rowsSpec) = (steps(w), steps(h))
        let (sx, sy) = (cols.step, rowsSpec.step)
        var tiles: [Tile] = []
        let rows = order.reverseRows ? Array((0..<rowsSpec.n).reversed()) : Array(0..<rowsSpec.n)
        for (k, r) in rows.enumerated() {
            let columns = order.reverseColumns ? Array((0..<cols.n).reversed()) : Array(0..<cols.n)
            for i in (!serpentine || k.isMultiple(of: 2)) ? columns : columns.reversed() {
                let center = PixelOffset(x: cols.first + Double(i) * sx, y: rowsSpec.first + Double(r) * sy)
                // The share's nearest point to the Moon's centre.
                let nearX = max(abs(center.x) - sx / 2, 0)
                let nearY = max(abs(center.y) - sy / 2, 0)
                guard nearX * nearX + nearY * nearY < reach * reach else { continue }
                // To bring this part of the Moon to the frame's centre, the
                // image must move by minus its position.
                let pointing = calibration.sky(for: PixelOffset(x: -center.x, y: -center.y))
                tiles.append(
                    Tile(
                        id: tiles.count, row: r, column: i, center: center, pointing: pointing)
                )
            }
        }
        return MosaicPlan(
            tiles: tiles, overlap: overlap, moonRadiusPixels: radius, frameWidth: frameWidth,
            frameHeight: frameHeight)
    }

    /// Marks each tile lit if a sunlit survey cell falls in its frame (a
    /// cell's width of margin either way). A part of the Moon at sky offset
    /// s from the centre shows at −M·s in the camera's frame.
    /// Marks each tile lit when any part of it, or of a margin around it
    /// (`margin` of the frame each way, for error in the centre and the
    /// turn), falls on the sunlit part of the disk as the ephemeris predicts
    /// it (`phase`), sampling the tile on a grid. With `glowArcsec`, the sky
    /// that far beyond a sunlit stretch of the limb counts too (the glow
    /// around it in haze, which the picture should keep).
    public static func markLit(
        _ plan: MosaicPlan, calibration: CameraCalibration, phase: Ephemeris.Phase,
        radiusArcsec r: Double, margin: Double = 0.1, glowArcsec: Double = 0
    ) -> MosaicPlan {
        func shows(_ x: Double, _ y: Double) -> Bool {
            if phase.isLit(x, y) { return true }
            let d = hypot(x, y)
            // Outside the disk, within the glow: lit if the limb straight
            // in from it is.
            guard glowArcsec > 0, d >= 1, d <= 1 + glowArcsec / r else { return false }
            return phase.isLit(x / d * 0.999, y / d * 0.999)
        }
        let (hw, hh) = (Double(plan.frameWidth) / 2 * (1 + 2 * margin), Double(plan.frameHeight) / 2 * (1 + 2 * margin))
        let tiles = plan.tiles.map { t -> Tile in
            var t = t
            var lit = false
            for gx in -8...8 where !lit {
                for gy in -6...6 {
                    let px = PixelOffset(
                        x: -(t.center.x + Double(gx) / 8 * hw),
                        y: -(t.center.y + Double(gy) / 6 * hh))
                    let sky = calibration.sky(for: px)
                    if shows(sky.x / r, sky.y / r) {
                        lit = true
                        break
                    }
                }
            }
            t.lit = lit
            return t
        }
        return MosaicPlan(
            tiles: tiles, overlap: plan.overlap, moonRadiusPixels: plan.moonRadiusPixels,
            frameWidth: plan.frameWidth, frameHeight: plan.frameHeight)
    }

    /// The plan without its dark tiles (no earthshine to capture), ids
    /// renumbered in order.
    public static func withoutDark(_ plan: MosaicPlan) -> MosaicPlan {
        let kept = plan.tiles.filter(\.lit).enumerated().map { i, t in
            Tile(id: i, row: t.row, column: t.column, center: t.center, pointing: t.pointing, lit: true)
        }
        return MosaicPlan(
            tiles: kept, overlap: plan.overlap, moonRadiusPixels: plan.moonRadiusPixels,
            frameWidth: plan.frameWidth, frameHeight: plan.frameHeight)
    }

    public static func markLit(
        _ plan: MosaicPlan, litSky: [SkyOffset], calibration: CameraCalibration,
        marginPixels: Double = 80
    ) -> MosaicPlan {
        let lit = litSky.map { s -> PixelOffset in
            let p = calibration.image(for: s)
            return PixelOffset(x: -p.x, y: -p.y)
        }
        let (hw, hh) = (
            Double(plan.frameWidth) / 2 + marginPixels, Double(plan.frameHeight) / 2 + marginPixels
        )
        let tiles = plan.tiles.map { t -> Tile in
            var t = t
            t.lit = lit.contains { abs($0.x - t.center.x) <= hw && abs($0.y - t.center.y) <= hh }
            return t
        }
        return MosaicPlan(
            tiles: tiles, overlap: plan.overlap, moonRadiusPixels: plan.moonRadiusPixels,
            frameWidth: plan.frameWidth, frameHeight: plan.frameHeight)
    }

    /// The mount's move, in its own axes (degrees), that turns a sky offset
    /// at the Moon's altitude.
    /// Which way a plan's rows run, and which row comes first.
    public struct Order: Sendable, Equatable {
        public var reverseColumns = false
        public var reverseRows = false
        public init(reverseColumns: Bool = false, reverseRows: Bool = false) {
            self.reverseColumns = reverseColumns
            self.reverseRows = reverseRows
        }
    }

    /// The order that moves with the tracking: each step along a row, and
    /// each step to the next row, turns the axes the way they track (the
    /// Moon's motion, `azRate` and `altRate` in any units), so a move needs
    /// no going past and back to end the tracking way (`Follow.tackDeg`).
    /// Only the jump back to a row's start does, and it then arrives the way
    /// the row runs. An axis a step barely turns counts for little; azimuth,
    /// with the larger backlash (245″ against 70–120″), counts for more.
    public static func trackingOrder(
        calibration: CameraCalibration, frameWidth: Int, frameHeight: Int, overlap: Double = 0.25,
        altitudeDeg: Double, azRate: Double, altRate: Double
    ) -> Order {
        // Pointing moves by −M⁻¹ of a step in the frame.
        func cost(_ step: PixelOffset) -> Double {
            let sky = calibration.sky(for: PixelOffset(x: -step.x, y: -step.y))
            let a = axes(for: sky, altitudeDeg: altitudeDeg)
            return (a.azDeg * azRate < 0 ? abs(a.azDeg) * 245 : 0)
                + (a.altDeg * altRate < 0 ? abs(a.altDeg) * 100 : 0)
        }
        let sx = Double(frameWidth) * (1 - overlap)
        let sy = Double(frameHeight) * (1 - overlap)
        return Order(
            reverseColumns: cost(PixelOffset(x: -sx, y: 0)) < cost(PixelOffset(x: sx, y: 0)),
            reverseRows: cost(PixelOffset(x: 0, y: -sy)) < cost(PixelOffset(x: 0, y: sy)))
    }

    public static func axes(for sky: SkyOffset, altitudeDeg: Double) -> (
        azDeg: Double, altDeg: Double
    ) {
        (sky.x / 3600 / cos(altitudeDeg * .pi / 180), sky.y / 3600)
    }
}
