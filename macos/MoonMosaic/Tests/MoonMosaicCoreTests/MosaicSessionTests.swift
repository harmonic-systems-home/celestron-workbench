import Foundation
import Testing

@testable import MoonMosaicCore

/// A moment when the Moon is high above `site` and well away from the Sun.
private func moonUp(over site: Site) throws -> Date {
    var t = Date(timeIntervalSince1970: 1_793_491_200)  // 2026-11-01 00:00 UTC
    for _ in 0..<(24 * 30) {
        let moon = Ephemeris.moon(at: t, from: site).horizontal
        let separation = Ephemeris.separationDeg(
            Ephemeris.sun(at: t), Ephemeris.moon(at: t).equatorial)
        if moon.altDeg > 35, separation > 60 { return t }
        t.addTimeInterval(3_600)
    }
    throw MosaicError(description: "no suitable moment found")
}

/// The whole workflow on the simulated mount: Here, calibration, a plan, and
/// three tiles captured, each pointing where it was planned.
@Test(.timeLimit(.minutes(3)))
func aMosaicRunsOnTheSimulatedMount() async throws {
    let site = Site(latitudeDeg: 40, longitudeDeg: -100)
    let epoch = try moonUp(over: site)
    let started = Date()
    let clock: @Sendable () -> Date = {
        epoch.addingTimeInterval(Date().timeIntervalSince(started))
    }

    let mount = try MountSession(port: "simulate", safety: ["max_goto_deg": 1.0])
    let camera = FakeCamera(width: 640, height: 360, scale: 0.3, rotationDeg: 20)
    var settings = MosaicSettings(site: site)
    settings.videoSeconds = 0.4
    settings.settleSeconds = 0.3
    let session = MosaicSession(
        mount: mount, camera: camera, settings: settings, clock: clock,
        onEvent: { if case .message(let m) = $0 { print("EVENT \(m)") } })
    // The fake camera sees the Moon from wherever the simulated mount points.
    camera.provider = { [weak session] in
        guard let session, let here = session.here,
            let p = try? session.mount.status().positionsDeg
        else { return (0, 0) }
        return session.relativeMove(
            from: (here.time, [here.azimuthDeg, here.altitudeDeg]), to: (clock(), p)
        ).tuple
    }
    for _ in 0..<50 where try mount.status().positionsDeg == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    try await Task.sleep(for: .milliseconds(600))

    try await session.markHere()
    // Steps arm the mount for their own moves only, leaving the keys free.
    #expect(try mount.status().state == "ConnectedReadOnly")
    try await session.calibrate()
    #expect(try mount.status().state == "ConnectedReadOnly")
    let cal = try #require(session.calibration)
    #expect(abs(cal.arcsecPerPixel - 0.3) < 0.01, "\(cal.arcsecPerPixel)″/px")

    // Without a centre fit, planning needs the operator's say-so: the grid
    // would be centred on Here, wherever that is (2026-11-17).
    #expect(throws: MosaicError.self) { try session.makePlan() }
    #expect(session.plan == nil)
    // No survey here: plan around Here on purpose.
    let plan = try session.makePlan(allowWithoutCentre: true)
    let middle = plan.tiles.sorted {
        hypot($0.center.x, $0.center.y) < hypot($1.center.x, $1.center.y)
    }.prefix(3).map(\.id)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
        "moonmosaic-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    for id in middle {
        let before = camera.history.count
        try await session.run(tiles: [id], into: folder)
        let during = camera.history[before...]
        guard case .done(let file, let frames, _) = session.states[id] else {
            Issue.record("tile \(id): \(String(describing: session.states[id]))")
            continue
        }
        #expect(frames > 0)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path))
        // Only the sharpest 40% (at least 5) saved, the file whole once the
        // run is back: its header's count, its size, and the log's numbers.
        let ser = try Data(contentsOf: folder.appendingPathComponent(file))
        let count = Int(ser[38..<42].withUnsafeBytes { $0.loadUnaligned(as: Int32.self).littleEndian })
        #expect(count == frames)
        #expect(ser.count == 178 + frames * 640 * 360 + frames * 8)
        let record = try #require(
            try String(contentsOf: folder.appendingPathComponent(SessionLog.fileName), encoding: .utf8)
                .split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                .last { $0["type"] as? String == "tile" && $0["id"] as? Int == id })
        let captured = try #require(record["captured"] as? Int)
        #expect(record["frames"] as? Int == frames)
        #expect(frames == MosaicSession.sharpest(Array(repeating: 1, count: captured), fraction: 0.4).count)
        // Where the camera pointed in the middle of the video, against the
        // plan: within a tenth of the frame's short side (the field is
        // 192″ × 108″ here), well inside the 25% overlap.
        let tile = try #require(plan.tiles.first { $0.id == id })
        let mid = try #require(during.dropFirst(during.count / 2).first)
        #expect(
            hypot(mid.x - tile.pointing.x, mid.y - tile.pointing.y) < 0.1 * 108,
            "tile \(id): at \(mid), planned \(tile.pointing)")
        #expect(session.stacks[id]?.image() != nil)
        // What the log says the camera saw, against where it really pointed.
        let seen = cal.image(for: SkyOffset(x: mid.x, y: mid.y))
        let logged = try #require(try loggedTiles(in: folder)[id])
        #expect(
            hypot(logged.x + seen.x, logged.y + seen.y) < 20,
            "tile \(id): logged \(logged), camera saw \((-seen.x, -seen.y))")
    }
    // The plan, once, ahead of the tiles.
    let lines = try String(
        contentsOf: folder.appendingPathComponent(SessionLog.fileName), encoding: .utf8
    ).split(separator: "\n")
    let records = try lines.map {
        try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    #expect(records.map { $0["type"] as? String } == ["plan"] + middle.map { _ in "tile" })
    #expect((records[0]["tiles"] as? [Any])?.count == plan.tiles.count)

    // Go to Top and Bottom: the limb (the Moon's radius out) where the
    // camera's view is up or down. A tile at mosaic place C (y down) points
    // at sky(for: −C), so the top of the view is image(for: offset) = (0, +r).
    let r = try #require(session.here).moon.diameterDeg * 1800
    for (feature, sign) in [(MosaicSession.Feature.top, 1.0), (.bottom, -1.0)] {
        let o = try session.featureOffset(feature)
        #expect(abs(hypot(o.x, o.y) - r) < 1, "\(feature): \(o)")
        let p = cal.image(for: o)
        #expect(abs(p.x) < 1e-6 * abs(p.y) + 1e-3 && p.y * sign > 0, "\(feature): image \(p)")
    }
}

/// Each done tile's measured centre from the session log, by id.
private func loggedTiles(in folder: URL) throws -> [Int: (x: Double, y: Double)] {
    let text = try String(
        contentsOf: folder.appendingPathComponent(SessionLog.fileName), encoding: .utf8)
    var out: [Int: (x: Double, y: Double)] = [:]
    for line in text.split(separator: "\n") {
        guard
            let r = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
            r["type"] as? String == "tile", let id = r["id"] as? Int,
            let m = r["measured"] as? [String: Double], let x = m["x"], let y = m["y"]
        else { continue }
        out[id] = (x, y)
    }
    return out
}

extension SkyOffset {
    fileprivate var tuple: (x: Double, y: Double) { (x, y) }
}

/// Hold tracks (ADR 0022 amendment 5): after one goto it runs the axes at
/// the Moon's rate, so the aim stays on the Moon with no more jumps, and a
/// move afterwards takes over cleanly.
@Test(.timeLimit(.minutes(2)))
func holdTracksTheMoonWithoutJumping() async throws {
    let site = Site(latitudeDeg: 40, longitudeDeg: -100)
    let epoch = try moonUp(over: site)
    let started = Date()
    let clock: @Sendable () -> Date = {
        epoch.addingTimeInterval(Date().timeIntervalSince(started))
    }
    let mount = try MountSession(port: "simulate", safety: ["max_goto_deg": 1.0])
    let camera = FakeCamera(width: 640, height: 360, scale: 0.3, rotationDeg: 20)
    var settings = MosaicSettings(site: site)
    settings.settleSeconds = 0.3
    let session = MosaicSession(
        mount: mount, camera: camera, settings: settings, clock: clock, onEvent: { _ in })
    for _ in 0..<50 where try mount.status().positionsDeg == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    try await Task.sleep(for: .milliseconds(600))
    try await session.markHere()
    let here = try #require(session.here)
    func offMoon() throws -> Double {
        let p = try #require(try mount.status().positionsDeg)
        let r = session.relativeMove(
            from: (here.time, [here.azimuthDeg, here.altitudeDeg]), to: (clock(), p))
        return hypot(r.x, r.y)
    }
    try await session.hold()
    #expect(try mount.status().tracking != nil)
    var worst = 0.0
    for _ in 0..<8 {
        try await Task.sleep(for: .milliseconds(1_000))
        try await session.hold()
        worst = max(worst, try offMoon())
    }
    // Untracked, 8 s would drift ~120″. Tracked, it stays within the first
    // goto's lead (it aims a few seconds ahead) while the correction closes it.
    #expect(worst < 40, "worst \(worst)″ off the Moon while holding")
    #expect(try mount.status().lastFault == nil)
    // A move takes over: tracking stops and the goto runs.
    try await session.armForStep()
    #expect(try mount.status().tracking == nil)
    try await session.goToSky(SkyOffset(x: 60, y: 0))
    session.endStep()
    #expect(try mount.status().lastFault == nil)
}

/// A tile's video saves its sharpest frames, in their order: the share
/// asked for (rounded up), at least 5, never more than recorded.
@Test func theSharpestFramesAreKeptInOrder() {
    let s: [Double] = [3, 9, 1, 7, 5, 8, 2, 6, 4, 10]
    #expect(MosaicSession.sharpest(s, fraction: 0.5) == [1, 3, 5, 7, 9])
    #expect(MosaicSession.sharpest(s, fraction: 0.2) == [1, 3, 5, 7, 9])  // at least 5
    #expect(MosaicSession.sharpest((0..<20).map { Double(($0 * 7) % 20) }, fraction: 0.25) == [5, 8, 11, 14, 17])
    #expect(MosaicSession.sharpest(s, fraction: 1) == Array(0..<10))
    #expect(MosaicSession.sharpest([1, 2, 3], fraction: 0.4) == [0, 1, 2])
    // Ties at the cut: still exactly the number asked for.
    #expect(MosaicSession.sharpest(Array(repeating: 1, count: 20), fraction: 0.4).count == 8)
}

/// Hold is gentle on the hand controller (2026-11-25: it stopped answering
/// under the Hold after a capture): nothing is sent while the position
/// reads are old; a far aim is taken by the motor controllers' gotos, once
/// a minute at most at the same aim, and a pan's new aim at once.
@Test(.timeLimit(.minutes(2)))
func holdWaitsForTheHandControllerAndAimsByGoto() async throws {
    let site = Site(latitudeDeg: 40, longitudeDeg: -100)
    let epoch = try moonUp(over: site)
    let started = Date()
    let clock: @Sendable () -> Date = {
        epoch.addingTimeInterval(Date().timeIntervalSince(started))
    }
    let mount = try MountSession(port: "simulate", safety: ["max_goto_deg": 1.0])
    let camera = FakeCamera(width: 640, height: 360, scale: 0.3, rotationDeg: 20)
    var settings = MosaicSettings(site: site)
    settings.settleSeconds = 0.3
    let session = MosaicSession(
        mount: mount, camera: camera, settings: settings, clock: clock, onEvent: { _ in })
    for _ in 0..<50 where try mount.status().positionsDeg == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    try await Task.sleep(for: .milliseconds(600))
    try await session.markHere()
    let here = try #require(session.here)
    func offAim() throws -> Double {
        let p = try #require(try mount.status().positionsDeg)
        let r = session.relativeMove(
            from: (here.time, [here.azimuthDeg, here.altitudeDeg]), to: (clock(), p))
        return hypot(r.x - session.aimOffset.x, r.y - session.aimOffset.y)
    }
    #expect(try await session.hold() == .aimed)
    #expect(try await session.hold() == .tracked)
    // The reads stop: Hold sends nothing (no track request goes out).
    try mount.inject(.quiet(seconds: 5))
    try await Task.sleep(for: .milliseconds(3_500))
    #expect(try await session.hold() == .waited)
    try await Task.sleep(for: .milliseconds(300))
    #expect((try mount.status().trackSentAgeMs ?? 0) > 3_000)
    try await Task.sleep(for: .milliseconds(2_500))
    #expect(try await session.hold() == .tracked)
    // A pan's new aim, far off: gone to by goto at once.
    session.aimOffset = SkyOffset(x: 400, y: -200)
    #expect(try await session.hold() == .aimed)
    let off = try offAim()
    #expect(off < 40, "\(off)″ off the new aim")
    // Off again at the same aim within the minute: the correction, no goto.
    try mount.inject(.runaway(.azimuth, degS: 0.05, seconds: 3))
    try await Task.sleep(for: .milliseconds(3_500))
    #expect(try offAim() > 120)
    #expect(try await session.hold() == .tracked)
    #expect(try mount.status().lastFault == nil)
    try mount.stopTracking()
}
