import Foundation
import Testing

@testable import MoonMosaicCore

/// Two calibration moves on the fake camera recover its scale and rotation,
/// and a planned tile's pointing shows the part of the Moon it was planned for.
@Test func calibrationRecoversScaleAndRotation() throws {
    let camera = FakeCamera(scale: 0.6, rotationDeg: 30)
    let reference = try #require(try camera.frame(timeoutMs: 0))
    camera.pointing = (60, 0)
    let afterAz = try #require(try camera.frame(timeoutMs: 0))
    camera.pointing = (60, 60)
    let afterAlt = try #require(try camera.frame(timeoutMs: 0))
    let s1 = Registration.shift(from: reference, to: afterAz)
    let s2 = Registration.shift(from: afterAz, to: afterAlt)
    let calibration = try #require(
        CameraCalibration(
            (SkyOffset(x: 60, y: 0), PixelOffset(x: s1.dx, y: s1.dy)),
            (SkyOffset(x: 0, y: 60), PixelOffset(x: s2.dx, y: s2.dy))))
    #expect(abs(calibration.arcsecPerPixel - 0.6) < 0.01, "\(calibration.arcsecPerPixel)")
    #expect(abs(calibration.rotationDeg - 30) < 0.5, "\(calibration.rotationDeg)°")

    // A tile planned at pixel c of the reference frame: pointing there puts
    // the sky point the reference frame saw at c in the middle of the frame.
    let plan = MosaicPlanner.plan(
        moonDiameterDeg: 0.52, calibration: calibration, frameWidth: 640, frameHeight: 360, spread: false)
    let tile = plan.tiles[plan.tiles.count / 3]
    camera.pointing = (0, 0)
    let want = camera.sky(u: tile.center.x, v: tile.center.y)
    #expect(abs(tile.pointing.x - want.x) < 1.5, "\(tile.pointing) vs \(want)")
    #expect(abs(tile.pointing.y - want.y) < 1.5, "\(tile.pointing) vs \(want)")
}

/// Calibration solves for any two non-parallel moves, including the Moon's
/// drift mixed into both.
@Test func calibrationSolvesMixedMoves() throws {
    let truth = CameraCalibration(a: 1.2, b: -0.7, c: 0.6, d: 1.4)
    let m1 = SkyOffset(x: 50, y: 8)
    let m2 = SkyOffset(x: -6, y: 45)
    let cal = try #require(
        CameraCalibration((m1, truth.image(for: m1)), (m2, truth.image(for: m2))))
    #expect(abs(cal.a - 1.2) < 1e-9 && abs(cal.d - 1.4) < 1e-9)
    let back = cal.sky(for: cal.image(for: SkyOffset(x: 13, y: -21)))
    #expect(abs(back.x - 13) < 1e-9 && abs(back.y + 21) < 1e-9)
    #expect(CameraCalibration((m1, truth.image(for: m1)), (m1, truth.image(for: m1))) == nil)
}

/// The ASI662MC at 2000 mm on a 0.52° Moon: about 30–40 tiles with 25%
/// overlap, every point of the disk inside a tile, neighbours overlapping.
@Test func thePlanCoversTheDisk() {
    // 0.30″ per pixel, camera turned 20°.
    let k = 1 / 0.30
    let t = 20 * Double.pi / 180
    let cal = CameraCalibration(a: k * cos(t), b: -k * sin(t), c: k * sin(t), d: k * cos(t))
    let plan = MosaicPlanner.plan(
        moonDiameterDeg: 0.52, calibration: cal, frameWidth: 1920, frameHeight: 1080)
    #expect(plan.tiles.count >= 25 && plan.tiles.count <= 45, "\(plan.tiles.count) tiles")
    let r = plan.moonRadiusPixels
    for y in stride(from: -r, through: r, by: r / 40) {
        for x in stride(from: -r, through: r, by: r / 40) where x * x + y * y <= r * r {
            let covered = plan.tiles.contains {
                abs(x - $0.center.x) <= 960 && abs(y - $0.center.y) <= 540
            }
            #expect(covered, "(\(x), \(y)) not covered")
            if !covered { return }
        }
    }
    // Every tile sees some of the Moon, at any of its sizes: none is all sky.
    for diameter in stride(from: 0.48, through: 0.57, by: 0.005) {
        let p = MosaicPlanner.plan(
            moonDiameterDeg: diameter, calibration: cal, frameWidth: 1920, frameHeight: 1080)
        for tile in p.tiles {
            let nearX = max(abs(tile.center.x) - 960, 0)
            let nearY = max(abs(tile.center.y) - 540, 0)
            let rr = p.moonRadiusPixels
            #expect(
                nearX * nearX + nearY * nearY < rr * rr, "\(diameter)°: tile \(tile.id) is all sky")
        }
    }
    // Consecutive tiles in a row are one step apart, always the same way,
    // overlapping by at least the 25% asked.
    let steps = zip(plan.tiles, plan.tiles.dropFirst()).filter { $0.0.row == $0.1.row }.map { $0.1.center.x - $0.0.center.x }
    #expect(!steps.isEmpty)
    for d in steps {
        #expect(abs(d - steps[0]) < 1e-6 && d > 0 && d <= 1920 * 0.75 + 1e-6, "step \(d)")
    }
}

/// A frame a large share of the Moon (2026-11-25, a wider camera: the Moon
/// about 1.7 frames across and 3 high): the grid spreads to fit, so it
/// covers the disk with fewer tiles than one stepped from the centre, and
/// no edge tile hangs more than about half a frame past the limb.
@Test(arguments: [0.278, 0.59, 0.45, 0.75, 1.0])
func aWideFrameSpreadsTheGridToFit(arcsecPerPixel: Double) {
    let k = 1 / arcsecPerPixel
    let t = 90 * Double.pi / 180
    let cal = CameraCalibration(a: k * cos(t), b: -k * sin(t), c: k * sin(t), d: k * cos(t))
    let plan = MosaicPlanner.plan(moonDiameterDeg: 0.556, calibration: cal, frameWidth: 1920, frameHeight: 1080)
    let old = MosaicPlanner.plan(
        moonDiameterDeg: 0.556, calibration: cal, frameWidth: 1920, frameHeight: 1080, spread: false)
    #expect(plan.tiles.count <= old.tiles.count, "\(plan.tiles.count) against \(old.tiles.count)")
    let r = plan.moonRadiusPixels
    for y in stride(from: -r, through: r, by: r / 40) {
        for x in stride(from: -r, through: r, by: r / 40) where x * x + y * y <= r * r {
            let covered = plan.tiles.contains { abs(x - $0.center.x) <= 960 && abs(y - $0.center.y) <= 540 }
            #expect(covered, "(\(x), \(y)) not covered")
            if !covered { return }
        }
    }
    // Spread, the grid's outer edges are half the overlap past the reach
    // (3% margin); stepped (kept when no worse), at least that.
    let reach = r * 1.03
    let right = plan.tiles.map { $0.center.x + 960 }.max() ?? 0
    let bottom = plan.tiles.map { $0.center.y + 540 }.max() ?? 0
    #expect(right >= reach + 0.125 * 1920 - 1e-6, "right edge \(right), reach \(reach)")
    #expect(bottom >= reach + 0.125 * 1080 - 1e-6, "bottom edge \(bottom), reach \(reach)")
    if plan.tiles.count < old.tiles.count {
        #expect(abs(right - (reach + 0.125 * 1920)) < 1e-6, "right edge \(right), reach \(reach)")
        #expect(abs(bottom - (reach + 0.125 * 1080)) < 1e-6, "bottom edge \(bottom), reach \(reach)")
    }
    print("\(arcsecPerPixel)″/px: \(plan.tiles.count) tiles (stepped from the centre: \(old.tiles.count))")
}

@Test func axesWidenAzimuthByAltitude() {
    let m = MosaicPlanner.axes(for: SkyOffset(x: 3600, y: 1800), altitudeDeg: 60)
    #expect(abs(m.azDeg - 2) < 1e-9 && abs(m.altDeg - 0.5) < 1e-9)
}

/// The glow around the sunlit limb is captured: sky out to `glowArcsec`
/// beyond a sunlit stretch of the limb is covered by tiles kept as lit;
/// beyond the dark limb, nothing extra.
@Test func thePlanCoversTheGlowBeyondTheSunlitLimb() {
    let k = 1 / 0.29
    let t = 20 * Double.pi / 180
    let cal = CameraCalibration(a: k * cos(t), b: -k * sin(t), c: k * sin(t), d: k * cos(t))
    let r = 946.0
    let glow = 240.0
    // A gibbous Moon lit from +x (sky).
    let e = 130.0
    let phase = Ephemeris.Phase(
        illuminatedFraction: (1 - cos(e * .pi / 180)) / 2, phaseAngleDeg: 180 - e, brightLimb: (1, 0),
        brightLimbFromZenithDeg: 90)
    var plan = MosaicPlanner.plan(
        moonDiameterDeg: 2 * r / 3600, calibration: cal, frameWidth: 1920, frameHeight: 1080,
        margin: glow / r + 0.05)
    plan = MosaicPlanner.withoutDark(
        MosaicPlanner.markLit(plan, calibration: cal, phase: phase, radiusArcsec: r, glowArcsec: glow))
    let without = MosaicPlanner.withoutDark(
        MosaicPlanner.markLit(
            MosaicPlanner.plan(moonDiameterDeg: 2 * r / 3600, calibration: cal, frameWidth: 1920, frameHeight: 1080, margin: 0.2),
            calibration: cal, phase: phase, radiusArcsec: r))
    // (Not a count against `without`: a grid spread to fit lays out its
    // rows afresh for each reach, so the glow's can even take fewer.)
    #expect(!plan.tiles.isEmpty && !without.tiles.isEmpty)
    // Is a sky point (″ from the centre) inside some tile's frame?
    func covered(_ s: SkyOffset) -> Bool {
        let p = cal.image(for: s)
        return plan.tiles.contains { abs(-p.x - $0.center.x) <= 960 && abs(-p.y - $0.center.y) <= 540 }
    }
    // Beyond the sunlit limb, all round it, out to the glow's reach.
    for a in stride(from: -80.0, through: 80, by: 5) {
        let u = (x: cos(a * .pi / 180), y: sin(a * .pi / 180))
        let s = SkyOffset(x: u.x * (r + glow), y: u.y * (r + glow))
        #expect(covered(s), "\(a)°: glow at \(s) not covered")
    }
    // Beyond the dark limb, well out: nothing.
    #expect(!covered(SkyOffset(x: -(r + glow + 300), y: 0)))
}
