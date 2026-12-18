import Foundation
import Testing

@testable import MoonMosaicCore

/// Tiles of a synthetic Moon, placed by plan, give a seamless mosaic; the
/// missing, failed and soft tiles are flagged.
@Test func thePreviewPlacesTilesAndFlagsProblems() throws {
    let camera = FakeCamera(width: 640, height: 360, scale: 3, rotationDeg: 0)
    let k = 1 / 3.0
    // Pointing right moves the image left, pointing up moves it down.
    let cal = CameraCalibration(a: -k, b: 0, c: 0, d: k)
    let plan = MosaicPlanner.plan(
        moonDiameterDeg: 0.52, calibration: cal, frameWidth: 640, frameHeight: 360)
    #expect(plan.tiles.count > 4)
    var stacks: [Int: QuickStack] = [:]
    var states: [Int: TileState] = [:]
    for tile in plan.tiles.dropLast(2) {
        camera.pointing = (tile.pointing.x, tile.pointing.y)
        var stack = QuickStack(keep: 2)
        let frame = try #require(try camera.frame(timeoutMs: 0))
        stack.offer(frame)
        stacks[tile.id] = stack
        states[tile.id] = .done(file: "", frames: 1, sharpness: stack.bestSharpness)
    }
    let last = plan.tiles[plan.tiles.count - 1].id
    states[last] = .failed("test")
    let preview = MosaicPreview.make(plan: plan, stacks: stacks, states: states)

    #expect(preview.failed == [last])
    #expect(preview.missing == [plan.tiles[plan.tiles.count - 2].id])
    // The Moon's centre (bright) and a corner (dark sky) where they should be.
    let cx = preview.width / 2
    let cy = preview.height / 2
    #expect(preview.pixels[cy * preview.width + cx] > 0.3)
    #expect(preview.pixels[0] < 0.1)
    #expect(preview.soft.isEmpty, "soft \(preview.soft)")
    // A soft tile: blurred, so its shared strips are less sharp than its
    // neighbours' views of the same Moon.
    let middle = try #require(plan.tiles.min { hypot($0.center.x, $0.center.y) < hypot($1.center.x, $1.center.y) })
    camera.pointing = (middle.pointing.x, middle.pointing.y)
    var blurred = QuickStack(keep: 1)
    blurred.offer(boxBlur(try #require(try camera.frame(timeoutMs: 0)), radius: 8))
    stacks[middle.id] = blurred
    states[middle.id] = .done(file: "", frames: 1, sharpness: blurred.bestSharpness)
    #expect(MosaicPreview.make(plan: plan, stacks: stacks, states: states).soft == [middle.id])
}

/// Tiles of plain sky beyond the limb (the glow's tiles) have no detail to
/// judge, so they aren't flagged soft.
@Test func skyTilesArentSoft() throws {
    let camera = FakeCamera(width: 640, height: 360, scale: 3, rotationDeg: 0)
    let k = 1 / 3.0
    let cal = CameraCalibration(a: -k, b: 0, c: 0, d: k)
    let plan = MosaicPlanner.plan(
        moonDiameterDeg: 0.52, calibration: cal, frameWidth: 640, frameHeight: 360, margin: 0.5,
        spread: false)
    var stacks: [Int: QuickStack] = [:]
    var states: [Int: TileState] = [:]
    var skyOnly = 0
    for tile in plan.tiles {
        camera.pointing = (tile.pointing.x, tile.pointing.y)
        var stack = QuickStack(keep: 2)
        let frame = try #require(try camera.frame(timeoutMs: 0))
        if !frame.pixels.contains(where: { $0 > 40 }) { skyOnly += 1 }
        stack.offer(frame)
        stacks[tile.id] = stack
        states[tile.id] = .done(file: "", frames: 1, sharpness: stack.bestSharpness)
    }
    #expect(skyOnly > 0, "the plan should reach plain sky")
    let preview = MosaicPreview.make(plan: plan, stacks: stacks, states: states)
    #expect(preview.soft.isEmpty, "soft \(preview.soft)")
}

private func boxBlur(_ f: Frame, radius r: Int) -> Frame {
    var out = [UInt8](repeating: 0, count: f.pixels.count)
    for y in 0..<f.height {
        for x in 0..<f.width {
            var (s, n) = (0, 0)
            for yy in max(0, y - r)...min(f.height - 1, y + r) {
                for xx in max(0, x - r)...min(f.width - 1, x + r) {
                    s += Int(f.pixels[yy * f.width + xx])
                    n += 1
                }
            }
            out[y * f.width + x] = UInt8(s / n)
        }
    }
    return Frame(width: f.width, height: f.height, pixels: out, time: f.time)
}

/// The plan's rows run, and follow each other, the way the axes track: of
/// the four orders, the one chosen turns the axes least against the
/// tracking in its steps along a row and from row to row (azimuth weighted
/// for its larger backlash).
@Test(arguments: [(1.0, 1.0), (1.0, -1.0), (-1.0, 1.0)], [0.0, 90.0, 180.0, 233.0])
func thePlanMovesWithTheTracking(rates: (Double, Double), turnDeg: Double) {
    let k = 1 / 0.3
    let c = cos(turnDeg * .pi / 180), s = sin(turnDeg * .pi / 180)
    let cal = CameraCalibration(a: -k * c, b: -k * s, c: -k * s, d: k * c)
    let (az, alt) = rates
    func against(_ a: Tile, _ b: Tile) -> Double {
        let d = MosaicPlanner.axes(
            for: SkyOffset(x: b.pointing.x - a.pointing.x, y: b.pointing.y - a.pointing.y), altitudeDeg: 40)
        return (d.azDeg * az < 0 ? abs(d.azDeg) * 245 : 0) + (d.altDeg * alt < 0 ? abs(d.altDeg) * 100 : 0)
    }
    // Steps along a row, and from each row's first tile to the next's.
    func cost(_ order: MosaicPlanner.Order, rowStarts: Bool = true) -> Double {
        let plan = MosaicPlanner.plan(
            moonDiameterDeg: 0.52, calibration: cal, frameWidth: 1920, frameHeight: 1080, order: order)
        var total = 0.0
        var starts: [Tile] = []
        for (i, t) in plan.tiles.enumerated() {
            if i == 0 || plan.tiles[i - 1].row != t.row { starts.append(t) }
            else { total += against(plan.tiles[i - 1], t) }
        }
        if rowStarts {
            for (a, b) in zip(starts, starts.dropFirst()) { total += against(a, b) }
        }
        return total
    }
    let chosen = MosaicPlanner.trackingOrder(
        calibration: cal, frameWidth: 1920, frameHeight: 1080, altitudeDeg: 40, azRate: az, altRate: alt)
    let all = [false, true].flatMap { c in [false, true].map { MosaicPlanner.Order(reverseColumns: c, reverseRows: $0) } }
    let best = all.map { cost($0) }.min()!
    #expect(cost(chosen) <= best + 1e-9, "chosen \(cost(chosen)), best \(best)")
    // Square to the axes (0° or 180°), no step along a row goes against them
    // (a row's start can: rows are as wide as the disk there).
    if turnDeg == 0 || turnDeg == 180 { #expect(cost(chosen, rowStarts: false) < 1e-9) }
}

/// A half Moon whose tiles the mount aimed up to 60″ off (40 pixels): the
/// preview lines them up by their overlaps, as the errors say, and finds no
/// sunlit Moon uncovered. With a sunlit tile left out, its place is a gap.
@Test func thePreviewLinesUpMisaimedTilesAndFindsGaps() throws {
    // Small frames against the Moon, so a tile left out leaves a hole.
    let camera = FakeCamera(width: 640, height: 360, scale: 1.5, rotationDeg: 0)
    camera.elongationDeg = 90
    camera.sunDirectionDeg = 0
    let k = 1 / 1.5
    let cal = CameraCalibration(a: -k, b: 0, c: 0, d: k)
    var plan = MosaicPlanner.plan(moonDiameterDeg: 0.52, calibration: cal, frameWidth: 640, frameHeight: 360)
    var rng: UInt64 = 7
    func next() -> Double {
        rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(rng >> 11) / Double(1 << 53) * 2 - 1
    }
    var stacks: [Int: QuickStack] = [:]
    var states: [Int: TileState] = [:]
    var errors: [Int: (Double, Double)] = [:]
    var tiles = plan.tiles
    for i in tiles.indices {
        let t = tiles[i]
        let e = (next() * 60, next() * 60)
        camera.pointing = (t.pointing.x + e.0, t.pointing.y + e.1)
        let frame = try #require(try camera.frame(timeoutMs: 0))
        // As the survey would: dark tiles (no sunlit Moon) aren't taken.
        tiles[i].lit = frame.pixels.contains { $0 > 60 }
        guard tiles[i].lit else { continue }
        errors[t.id] = e
        var stack = QuickStack(keep: 1)
        stack.offer(frame)
        stacks[t.id] = stack
        states[t.id] = .done(file: "", frames: 1, sharpness: stack.bestSharpness)
    }
    plan = MosaicPlan(
        tiles: tiles, overlap: plan.overlap, moonRadiusPixels: plan.moonRadiusPixels,
        frameWidth: plan.frameWidth, frameHeight: plan.frameHeight)
    let preview = MosaicPreview.make(plan: plan, stacks: stacks, states: states)
    let reg = try #require(preview.registration)
    #expect(reg.placed.count >= errors.count - 1, "placed \(reg.placed.sorted()) of \(errors.keys.sorted())")
    // Content shifts by M·e; the tile is moved back by that, 4× binned.
    for l in reg.links where l.used {
        let (ea, eb) = (errors[l.a]!, errors[l.b]!)
        let want = ((eb.0 - ea.0) / 6, -(eb.1 - ea.1) / 6)
        #expect(abs(l.dx - want.0) <= 1.5 && abs(l.dy - want.1) <= 1.5, "link \(l.a)-\(l.b): \(l.dx), \(l.dy) want \(want)")
    }
    let cov = try #require(preview.coverage)
    #expect(cov.limbFitted)
    #expect(abs(cov.radius - plan.moonRadiusPixels / 4) < 3, "radius \(cov.radius)")
    #expect(cov.gapFraction < 0.002, "gap \(cov.gapFraction) \(cov.gaps)")

    // A sunlit tile in the middle of the disk left out: a gap, named.
    let middle = try #require(
        plan.tiles.filter { stacks[$0.id] != nil }.min { hypot($0.center.x, $0.center.y) < hypot($1.center.x, $1.center.y) })
    stacks[middle.id] = nil
    states[middle.id] = .pending
    let holed = MosaicPreview.make(plan: plan, stacks: stacks, states: states)
    let gap = try #require(holed.coverage)
    #expect(gap.gapFraction > 0.01, "gap \(gap.gapFraction)")
    #expect(gap.gaps.first?.tiles.contains(middle.id) == true, "gaps \(gap.gaps)")
}
