import Foundation
import Testing

@testable import MoonMosaicCore

/// Orient Camera (ADR 0022 amendment 7) on the simulated mount and camera:
/// a drift gives the scale and turn, one nudge across it settles mirroring.
/// No Here is needed. Checked against the simulated camera's true mapping.
@Test(.timeLimit(.minutes(3)), arguments: [(0.0, true), (137.0, false), (250.0, true)])
func orientCameraFindsScaleTurnAndMirroring(turn: Double, diagonal: Bool) async throws {
    try await orientCamera(turn: turn, diagonal: diagonal, across: 0, tolerance: 0.05)
}

/// The real Moon sliding against the model across its motion, 1.4″/s (a mount
/// not level, 2026-11-20: it turns the model's motion and keeps its speed).
@Test(.timeLimit(.minutes(3)), arguments: [(30.0, true), (200.0, false)])
func orientCameraWithTheMoonSliding(turn: Double, diagonal: Bool) async throws {
    try await orientCamera(turn: turn, diagonal: diagonal, across: 1.4, tolerance: 0.03)
}

/// The tube 44″ from the altitude encoder after each goto, the slack then
/// taken up at 10″/s (2026-12-19: 13% and 9° off, from the goto).
@Test(.timeLimit(.minutes(3)))
func orientCameraWithSlackAfterTheGoto() async throws {
    try await orientCamera(turn: 102, diagonal: true, across: 0, slack: 44, tolerance: 0.03)
}

/// The hold's correction turns the drift and leaves its length.
@Test func holdTurnsTheDriftOnly() {
    let t = MosaicSession.turned(PixelOffset(x: 30, y: 40), toward: PixelOffset(x: 0, y: 80))
    #expect(abs(t.x) < 1e-9 && abs(t.y - 50) < 1e-9)
}

/// A step matched to the wrong detail is left out of the drift.
@Test func aDriftStepThatDisagreesIsLeftOut() {
    let sky = SkyOffset(x: -60, y: 60)
    let good = (sky: sky, px: PixelOffset(x: 95, y: 106))
    let wrong = (sky: sky, px: PixelOffset(x: 12, y: -8))
    #expect(MosaicSession.agreeing([good, wrong, good, good, wrong, good]) == [true, false, true, true, false, true])
}

/// With ORIENT_FRAMES a folder of saved Orient Camera frames: their drift
/// matched again, and its scale and kept steps printed beside the records'.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ORIENT_FRAMES"] != nil))
func savedDriftMatchedAgain() throws {
    let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ORIENT_FRAMES"]!)
    for line in try String(contentsOf: dir.appendingPathComponent("records.ndjson"), encoding: .utf8).split(separator: "\n") {
        guard let r = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
            let drift = r["drift"] as? [[String: Any]], let time = r["time"] as? String, let n = r["attempt"] as? Int
        else { continue }
        func frame(_ i: Int) throws -> Frame {
            let d = try Data(contentsOf: dir.appendingPathComponent(String(format: "%@-o%d-drift%02d.pgm", time, n, i)))
            let size = 1920 * 1080
            return Frame(width: 1920, height: 1080, pixels: [UInt8](d.suffix(size)), time: Date())
        }
        var steps: [(sky: SkyOffset, px: PixelOffset)] = []
        for (i, d) in drift.enumerated() {
            let s = d["sky"] as! [Double]
            let shift = Registration.shift(
                from: try frame(i), to: try frame(i + (d["lag"] as! Int)), minShift: max(6, 0.4 * hypot(s[0], s[1]) / 0.598))
            if shift.peak > 0.05 { steps.append((SkyOffset(x: s[0], y: s[1]), PixelOffset(x: shift.dx, y: shift.dy))) }
        }
        let keep = MosaicSession.agreeing(steps)
        let kept = zip(steps, keep).filter(\.1).map(\.0)
        let sky = hypot(kept.map(\.sky.x).reduce(0, +), kept.map(\.sky.y).reduce(0, +))
        let px = hypot(kept.map(\.px.x).reduce(0, +), kept.map(\.px.y).reduce(0, +))
        print(String(format: "SAVED %@: %d of %d steps kept, %.4f″/px; turned %.1f° (recorded)", dir.path, kept.count, drift.count, sky / px, r["driftRotationDeg"] as? Double ?? .nan))
    }
}

/// The slack left, ″: full while a goto runs, then closing at 10″/s.
private final class Slack: @unchecked Sendable {
    let full: Double
    private let lock = NSLock()
    private var ended: Date?
    init(_ full: Double) { self.full = full }
    func left(moving: Bool) -> Double {
        lock.withLock {
            if moving { ended = Date() }
            guard let ended else { return 0 }
            return max(0, full - 10 * Date().timeIntervalSince(ended))
        }
    }
}

private func orientCamera(
    turn: Double, diagonal: Bool, across: Double, slack: Double = 0, tolerance: Double
) async throws {
    let site = Site(latitudeDeg: 40, longitudeDeg: -100)
    var t = Date(timeIntervalSince1970: 1_793_491_200)
    for _ in 0..<(24 * 30) {
        if Ephemeris.moon(at: t, from: site).horizontal.altDeg > 35 { break }
        t.addTimeInterval(3600)
    }
    let epoch = t
    // The slide, square to the Moon's motion on the sky.
    let (m0, m1) = (MosaicSession.moonAxes(at: epoch, site), MosaicSession.moonAxes(at: epoch.addingTimeInterval(60), site))
    let way = (x: wrap180(m1.az - m0.az) * cos(m0.alt * .pi / 180), y: m1.alt - m0.alt)
    let n = hypot(way.x, way.y)
    let slide = (x: -way.y / n * across, y: way.x / n * across)
    let gears = Slack(slack)
    let started = Date()
    let clock: @Sendable () -> Date = { epoch.addingTimeInterval(Date().timeIntervalSince(started)) }
    let mount = try MountSession(port: "simulate", safety: ["max_goto_deg": 5.0])
    var optics = SimOptics(focalLengthMm: 600, sensor: .testMono)
    optics.cameraRotationDeg = turn
    optics.diagonal = diagonal
    let camera = SimCamera(optics: optics, scene: MoonScene.synthetic(size: 768, phaseAngleDeg: 40))
    var c = SimCamera.Conditions()
    c.seeingArcsec = 1
    camera.conditions = c
    var settings = MosaicSettings(site: site)
    settings.focalLengthMm = 600
    let session = MosaicSession(
        mount: mount, camera: camera, settings: settings, clock: clock,
        onEvent: { if case .message(let m) = $0 { print("EVENT \(m)") } })
    for _ in 0..<50 where try mount.status().positionsDeg == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    try mount.setAltitudeReference(Ephemeris.moon(at: clock(), from: site).horizontal.altDeg)
    // The camera starts on textured Moon, 300″ left and 100″ up of the centre.
    let p0 = try await session.freshPosition()
    let o0 = session.offset(of: p0, at: clock())
    camera.provider = { [weak session] in
        guard let session, let st = try? session.mount.status(), var p = st.positionsDeg else { return (0, 0) }
        if let r = st.tracking, let age = st.positionsAgeMs { p = [p[0] + r[0] * Double(age) / 1000, p[1] + r[1] * Double(age) / 1000] }
        let o = session.offset(of: p, at: clock())
        let alt = Ephemeris.moon(at: clock(), from: site).horizontal.altDeg
        let t = Date().timeIntervalSince(started)
        return (
            -300 + wrap180(o.az - o0.az) * cos(alt * .pi / 180) * 3600 - slide.x * t,
            100 + (o.alt - o0.alt) * 3600 - slide.y * t - gears.left(moving: st.state == "Moving")
        )
    }
    let result = try await session.orientCamera()
    try? mount.stopTracking()
    // The true map: a pointing change d shifts the content by −A⁻¹ d.
    let o = camera.sky(u: 0, v: 0, pointing: (0, 0))
    let ex = camera.sky(u: 1, v: 0, pointing: (0, 0))
    let ey = camera.sky(u: 0, v: 1, pointing: (0, 0))
    let (a, b, cc, d) = (ex.x - o.x, ey.x - o.x, ex.y - o.y, ey.y - o.y)
    let det = a * d - b * cc
    for s in [SkyOffset(x: 100, y: 0), SkyOffset(x: 0, y: 100)] {
        let truth = ((-s.x * d + s.y * b) / det, (-s.y * a + s.x * cc) / det)
        let got = result.calibration.image(for: s)
        let err = hypot(got.x - truth.0, got.y - truth.1) / hypot(truth.0, truth.1)
        #expect(err < tolerance, "for \(s): got \(got), true \(truth)")
    }
}
