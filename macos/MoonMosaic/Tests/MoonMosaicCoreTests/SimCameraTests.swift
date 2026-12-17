import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import MoonMosaicCore

/// The simulated camera (ADR 0022 amendment 7): scenes, optics, focus and
/// exposure behave as the real ones do, so the app's steps can be tested
/// against it.

private let scene = MoonScene.synthetic(size: 512, phaseAngleDeg: 60, brightLimbDeg: 90)

/// A still, sharp camera on a small sensor, unless the test changes it.
private func camera(_ optics: SimOptics = SimOptics(focalLengthMm: 2032, sensor: .testMono))
    -> SimCamera
{
    let c = SimCamera(optics: optics, scene: scene)
    var cond = SimCamera.Conditions()
    cond.seeingArcsec = 0
    c.conditions = cond
    try? c.configure(exposureUs: 2000, gain: 100)
    return c
}

/// The content shift (pixels, x right, y down) that moving the pointing by
/// `d` arcseconds should cause, from the camera's own mapping.
private func expectedShift(_ c: SimCamera, _ d: (x: Double, y: Double)) -> (Double, Double) {
    let o = c.sky(u: 0, v: 0, pointing: (0, 0))
    let ex = c.sky(u: 1, v: 0, pointing: (0, 0))
    let ey = c.sky(u: 0, v: 1, pointing: (0, 0))
    let (a, b) = (ex.x - o.x, ey.x - o.x)
    let (cc, dd) = (ex.y - o.y, ey.y - o.y)
    let det = a * dd - b * cc
    // A·s = −d
    return ((-d.x * dd + d.y * b) / det, (-d.y * a + d.x * cc) / det)
}

@Test func syntheticSceneHasItsDiskAndBrightLimb() throws {
    // Refit from the pixels alone.
    let refit = MoonScene(
        name: "refit", width: scene.width, height: scene.height, pixels: scene.levels[0].pixels)
    // From the sunlit limb alone (the dark side is black, as in a real
    // image without earthshine): within 2.5 px of the true centre.
    #expect(abs(refit.centre.x - 256.5) < 2.5 && abs(refit.centre.y - 256.5) < 2.5, "\(refit.centre)")
    #expect(abs(refit.radius - scene.radius) < 2, "\(refit.radius) vs \(scene.radius)")
    let limb = try #require(scene.brightLimbDeg)
    #expect(abs(limb - 90) < 5, "bright limb \(limb)")
    // 60° phase angle: (1 + cos 60°) / 2 = 75% lit.
    #expect(abs(scene.litFraction - 0.75) < 0.06, "lit \(scene.litFraction)")
}

@Test(arguments: [(false, 1.0, 0.0), (true, 1.0, 25.0), (false, 2.0, -40.0)])
func movingThePointingMovesTheImageAsTheOpticsSay(diagonal: Bool, barlow: Double, turn: Double) throws {
    // A focal length at which the synthetic scene (3.6″ per scene pixel)
    // still has detail at the pixels, even through the Barlow.
    var o = SimOptics(focalLengthMm: 400, sensor: .testMono)
    o.diagonal = diagonal
    o.multiplier = barlow
    o.cameraRotationDeg = turn
    let c = camera(o)
    c.pointing = (-300, 100)
    let a = try #require(try c.frame(timeoutMs: 0))
    let d = (x: 45.0 / barlow, y: -27.0 / barlow)
    c.pointing = (-300 + d.x, 100 + d.y)
    let b = try #require(try c.frame(timeoutMs: 0))
    let s = Registration.shift(from: a, to: b)
    let e = expectedShift(c, d)
    #expect(abs(s.dx - e.0) < 0.7 && abs(s.dy - e.1) < 0.7, "found \(s), expected \(e)")
    // The scale follows the optics.
    #expect(abs(o.arcsecPerPixel - 206.265 * 2.9 / (400 * barlow)) < 1e-9)
}

@Test func theFocusKnobBlursShiftsAndFlops() throws {
    // A short focal length, so the synthetic scene's own detail reaches the
    // pixels (at 0.3″/px it is far smoother than the noise).
    let c = camera(SimOptics(focalLengthMm: 200, sensor: .testMono))
    c.pointing = (-300, 100)
    let sharp = Focus.sharpness(try #require(try c.frame(timeoutMs: 0)))
    c.focuser.turn(by: 1)
    let soft = Focus.sharpness(try #require(try c.frame(timeoutMs: 0)))
    #expect(soft < sharp * 0.5, "sharp \(sharp), a turn off \(soft)")
    // Back to the start: sharp again, but the mirror sits on its other side.
    let before = c.focuser.effect.shift
    c.focuser.turn(by: -1)
    let back = c.focuser.effect
    #expect(back.blurArcsec < 2, "blur \(back.blurArcsec)")
    #expect(hypot(back.shift.x - before.x, back.shift.y - before.y) > 1, "shift \(back.shift)")
    #expect(abs(back.scale - 1) < 0.01)
}

@Test func exposureAndGainSaturateOrStarve() throws {
    let c = camera()
    c.pointing = (-300, 100)
    try c.configure(exposureUs: 20000, gain: 200)
    let hot = try #require(try c.frame(timeoutMs: 0)).pixels
    let clipped = Double(hot.filter { $0 == 255 }.count) / Double(hot.count)
    #expect(clipped > 0.5, "clipped \(clipped)")
    try c.configure(exposureUs: 200, gain: 0)
    let dim = try #require(try c.frame(timeoutMs: 0)).pixels
    let mean = Double(dim.reduce(0) { $0 + Int($1) }) / Double(dim.count)
    #expect(mean < 15, "mean \(mean)")
}

@Test func framesComeAtTheSensorsRate() throws {
    var o = SimOptics(focalLengthMm: 2032, sensor: .testMono)
    o.sensor.fps = 20
    let c = camera(o)
    _ = try c.frame(timeoutMs: 0)
    let start = Date()
    for _ in 0..<5 { _ = try c.frame(timeoutMs: 1000) }
    let took = Date().timeIntervalSince(start)
    // Never faster than the rate (slower only when the machine is busy).
    #expect(took > 0.22, "5 frames at 20 fps took \(took) s")
}

@Test func aSceneLoadsFromAnImageFileWithItsSidecar() throws {
    // A plain lit disk, written as a PNG.
    let (w, h) = (400, 300)
    var bytes = [UInt8](repeating: 3, count: w * h)
    for y in 0..<h {
        for x in 0..<w where hypot(Double(x) + 0.5 - 220, Double(y) + 0.5 - 140) < 110 {
            bytes[y * w + x] = 210
        }
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scene-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("disk.png")
    let image = try #require(
        CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
    let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    #expect(CGImageDestinationFinalize(dest))
    try Data(#"{"source":"test","licence":"none","northDeg":12}"#.utf8)
        .write(to: url.appendingPathExtension("json"))
    let s = try MoonScene(contentsOf: url)
    #expect(abs(s.centre.x - 220) < 1.5 && abs(s.centre.y - 140) < 1.5, "\(s.centre)")
    #expect(abs(s.radius - 110) < 1.5, "\(s.radius)")
    #expect(s.brightLimbDeg == nil, "a full disk has no bright limb")
    #expect(s.info.northDeg == 12 && s.info.source == "test")
}

@Test func fullSizeFramesRenderQuickly() throws {
    let c = SimCamera(optics: .sct8, scene: scene)
    c.pointing = (-300, 100)
    _ = try c.frame(timeoutMs: 0)
    let start = Date()
    for _ in 0..<3 { _ = c.render(at: Date()) }
    let each = Date().timeIntervalSince(start) / 3
    print("SimCamera: a 1920×1080 frame takes \(Int(each * 1000)) ms (this build)")
    // Debug builds are far slower than release; this only catches a collapse.
    #expect(each < 20.0)
}

/// The atmosphere: with shimmer, parts of the image move against each other
/// from frame to frame; without it (and with little tip-tilt) they hold still.
@Test func shimmerMovesPartsOfTheImage() throws {
    func change(shimmer: Double) throws -> Double {
        let c = camera()
        var k = SimCamera.Conditions()
        k.seeingArcsec = 0.3
        k.shimmerArcsec = shimmer
        k.shakeArcsec = 0
        c.conditions = k
        c.pointing = (-300, 100)
        try c.configure(exposureUs: 2000, gain: 100)
        try c.start()
        defer { c.stop() }
        let a = try #require(try c.frame(timeoutMs: 1000))
        Thread.sleep(forTimeInterval: 0.12)
        let b = try #require(try c.frame(timeoutMs: 1000))
        return Double(zip(a.pixels, b.pixels).map { abs(Int($0) - Int($1)) }.reduce(0, +)) / Double(a.pixels.count)
    }
    let still = try change(shimmer: 0)
    let moving = try change(shimmer: 3)
    #expect(moving > still * 1.3, "still \(still), shimmering \(moving)")
}

/// A bright daytime sky on the colour sensor, with no Moon in view, doesn't
/// pass as the Moon under any trigger; with the Moon in view it does under
/// the day trigger.
@Test func aPlainDaytimeSkyIsNotTheMoon() throws {
    let c = SimCamera(optics: SimOptics(focalLengthMm: 2032, sensor: .asi662mc), scene: MoonScene.synthetic(size: 512, phaseAngleDeg: 60))
    var k = SimCamera.Conditions()
    k.skyLevel = 0.3
    k.shakeArcsec = 0
    c.conditions = k
    try c.configure(exposureUs: 1000, gain: 100)
    c.pointing = (3000, 3000)
    let sky = c.render(at: Date())
    for trigger in Blob.Sky.allCases {
        #expect(!Blob.looksLikeMoon(Blob.find(sky, thresholdFraction: 0.3), sky: trigger), "\(trigger)")
    }
    // The bright limb crossing the frame, as a sweep sees it.
    c.pointing = (900, 0)
    let moon = c.render(at: Date().addingTimeInterval(1))
    #expect(Blob.looksLikeMoon(Blob.find(moon, thresholdFraction: 0.3), sky: .day))
}

/// 2026-12-12 (ASI482MC, after dark): a badly defocused crescent, a broad
/// arc peaking near 36 on a sky of 0–3, was in view at a spiral stop and the
/// search went past it. It counts as the Moon on a clear night now; the
/// dark sky alone, hot pixels and all, still doesn't.
@Test func aDimDefocusedCrescentOnABlackSkyIsTheMoon() {
    let (w, h) = (1920, 1080)
    var rng = SystemRandomNumberGenerator()
    var sky = [UInt8](repeating: 0, count: w * h)
    for i in sky.indices { sky[i] = UInt8.random(in: 0...3, using: &rng) }
    for _ in 0..<40 { sky[Int.random(in: 0..<(w * h), using: &rng)] = 200 }
    var arc = sky
    // An arc of radius 1300 px centred off the frame's left, 300 px wide.
    let (cx, cy, r, half) = (-400.0, 1400.0, 1300.0, 150.0)
    for y in 0..<h {
        for x in 0..<w {
            let d = (hypot(Double(x) - cx, Double(y) - cy) - r) / half
            guard abs(d) < 1 else { continue }
            let v = 30 * (1 - d * d) * (0.6 + 0.4 * Double(y) / Double(h))
            arc[y * w + x] = UInt8(min(255, Double(sky[y * w + x]) + v))
        }
    }
    let t = Date()
    let dark = Blob.find(Frame(width: w, height: h, pixels: sky, time: t), thresholdFraction: 0.3, minPeak: Blob.searchMinPeak)
    let moon = Blob.find(Frame(width: w, height: h, pixels: arc, time: t), thresholdFraction: 0.3, minPeak: Blob.searchMinPeak)
    #expect(!Blob.looksLikeMoon(dark, sky: .clearNight))
    #expect(Blob.looksLikeMoon(moon, sky: .clearNight), "\(String(describing: moon.map { ($0.smoothPeak, $0.litAbove(8)) }))")
}

/// Find's view of a frame (2026-12-16): the share lit, and whether it is in
/// focus, for both cameras, the Moon wholly in view and at the limb.
@Test(arguments: [SimSensor.asi482mc, SimSensor.asi662mc])
func findTellsASharpFrameFromABlurredOne(sensor: SimSensor) throws {
    let scene = MoonScene.synthetic(size: 768, phaseAngleDeg: 40, brightLimbDeg: 90)
    for (pointing, minLit) in [((0.0, 0.0), 0.6), ((1100.0, 0.0), 0.1)] {
        var views: [MosaicSession.View] = []
        for start in [0.0, -6.0] {
            let c = SimCamera(
                optics: SimOptics(focalLengthMm: 2032, sensor: sensor), scene: scene,
                focuser: SimFocuser(bestTurns: 0, startTurns: start))
            c.moonRadiusArcsec = 930
            c.pointing = pointing
            try c.configure(exposureUs: 2000, gain: 100)
            try c.start()
            views.append(MosaicSession.view(try #require(try c.frame(timeoutMs: 1000)), arcsecPerPixel: c.optics.arcsecPerPixel))
        }
        print("VIEW \(sensor.name) \(pointing): \(views[0].description) / \(views[1].description)")
        #expect(views[0].sharp, "in focus at \(pointing): \(views[0].description)")
        #expect(!views[1].sharp, "6 turns out at \(pointing): \(views[1].description)")
        #expect(views[0].lit >= minLit, "\(views[0].description)")
    }
}
