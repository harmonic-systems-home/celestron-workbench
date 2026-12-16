import Foundation
import Testing

@testable import MoonMosaicCore

/// A thread-safe call counter, to trip `cancelled` after a set number of stops.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// Points the fake camera so the target (at `targetAz`,`targetAlt`, mount
/// degrees) is on the Moon's centre when the mount points there; far off
/// otherwise.
private func aimAt(
    _ mount: MountSession, targetAz: Double, targetAlt: Double
) -> @Sendable () -> (x: Double, y: Double) {
    { [weak mount] in
        guard let p = try? mount?.status().positionsDeg else { return (1e6, 1e6) }
        let dAz = wrap180(p[0] - targetAz) * cos(targetAlt * .pi / 180) * 3600
        let dAlt = (p[1] - targetAlt) * 3600
        return (dAz, dAlt)
    }
}

private func simulatedSession(
    _ camera: FakeCamera, setReference: Bool = true
) async throws -> (MountSession, MosaicSession) {
    let mount = try MountSession(port: "simulate", safety: ["max_goto_deg": 1.0])
    for _ in 0..<60 where (try mount.status().positionsDeg) == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    // The caller ties the altitude encoder to the sky before searching (as the
    // app does from the rough spotting-scope aim); 45° keeps a small search
    // inside the altitude envelope. A search can set it itself instead, which
    // `setReference: false` leaves to it.
    if setReference { try mount.setAltitudeReference(45) }
    var settings = MosaicSettings(site: Site(latitudeDeg: 40, longitudeDeg: -100))
    settings.settleSeconds = 0.02
    let session = MosaicSession(
        mount: mount, camera: camera, settings: settings, clock: { Date() }, onEvent: { _ in })
    return (mount, session)
}

/// The spiral drive hunts down a small bright target on the simulated mount
/// and stops with it centred, then leaves the mount disarmed.
@Test(.timeLimit(.minutes(3)))
func aSpiralSearchFindsABrightTargetOnTheSimulator() async throws {
    // A small target (radius 200″) in a tight field, so it must be hunted.
    let camera = FakeCamera(
        width: 320, height: 240, scale: 1.0, rotationDeg: 0, moonRadiusArcsec: 200)
    let (mount, session) = try await simulatedSession(camera)
    let start = try #require(try mount.status().positionsDeg)
    let targetAz = start[0] + 0.2
    let targetAlt = start[1]
    camera.provider = aimAt(mount, targetAz: targetAz, targetAlt: targetAlt)

    let outcome = try await session.searchSpiral(
        stepDeg: 0.1, reachDeg: 0.3,
        found: { ($0?.peak ?? 0) >= 120 && ($0?.brightFraction ?? 0) > 0.15 })

    #expect(outcome.found)
    #expect(outcome.stops > 1, "should have moved to find it, not found at the start")
    let at = try #require(outcome.atAzAltDeg)
    #expect(abs(wrap180(at[0] - targetAz)) < 0.12, "az \(at[0]) vs \(targetAz)")
    #expect(abs(at[1] - targetAlt) < 0.12, "alt \(at[1]) vs \(targetAlt)")
    // A step arms only for its own moves and disarms after.
    #expect(try mount.status().state == "ConnectedReadOnly")
}

/// "I see it" (the `cancelled` flag) ends the search promptly, between stops.
@Test(.timeLimit(.minutes(2)))
func cancellingStopsTheSearchBetweenStops() async throws {
    // Nothing is ever in view; only the cancel ends it.
    let camera = FakeCamera(width: 320, height: 240, scale: 1.0, moonRadiusArcsec: 200)
    let (_, session) = try await simulatedSession(camera)
    camera.provider = { (1e6, 1e6) }

    let checks = Counter()
    let outcome = try await session.searchSpiral(
        stepDeg: 0.1, reachDeg: 0.5,
        found: { _ in false },
        cancelled: { checks.next() > 2 })  // true on the 3rd check: after 2 stops

    #expect(!outcome.found)
    #expect(outcome.stops == 2, "cancelled after two stops, got \(outcome.stops)")
}

/// The raster drive also finds the target (a wide, short sweep).
@Test(.timeLimit(.minutes(3)))
func aRasterSearchFindsABrightTargetOnTheSimulator() async throws {
    let camera = FakeCamera(
        width: 320, height: 240, scale: 1.0, rotationDeg: 0, moonRadiusArcsec: 200)
    let (mount, session) = try await simulatedSession(camera)
    let start = try #require(try mount.status().positionsDeg)
    let targetAz = start[0] + 0.2
    let targetAlt = start[1]
    camera.provider = aimAt(mount, targetAz: targetAz, targetAlt: targetAlt)

    let outcome = try await session.searchRaster(
        halfWidthDeg: 0.3, halfHeightDeg: 0.1, rowSpacingDeg: 0.1, captureStepDeg: 0.1,
        found: { ($0?.peak ?? 0) >= 120 && ($0?.brightFraction ?? 0) > 0.15 })

    #expect(outcome.found)
    let at = try #require(outcome.atAzAltDeg)
    #expect(abs(wrap180(at[0] - targetAz)) < 0.12, "az \(at[0]) vs \(targetAz)")
}

/// The raster searches from the start outward (track 2, 2b): a target one row
/// above the start is found on the second row swept, not after a trip to the
/// far edge and back up through the box.
@Test(.timeLimit(.minutes(3)))
func theRasterSearchesOutwardFromTheStart() async throws {
    let camera = FakeCamera(
        width: 320, height: 240, scale: 1.0, rotationDeg: 0, moonRadiusArcsec: 200)
    let (mount, session) = try await simulatedSession(camera)
    let start = try #require(try mount.status().positionsDeg)
    let found: @Sendable (Blob.Found?) -> Bool = {
        ($0?.peak ?? 0) >= 120 && ($0?.brightFraction ?? 0) > 0.15
    }

    // A target at the start is found at the very first stop, with no move.
    camera.provider = aimAt(mount, targetAz: start[0], targetAlt: start[1])
    let here = try await session.searchRaster(
        halfWidthDeg: 0.3, halfHeightDeg: 0.3, rowSpacingDeg: 0.1, captureStepDeg: 0.1,
        found: found)
    #expect(here.found && here.stops == 1, "stops \(here.stops)")

    // One row up: the start's row is 7 stops (0, three out to −W, three out
    // to +W), then the row above. The old bottom-up order took 30+.
    let targetAz = start[0] + 0.1
    let targetAlt = start[1] + 0.1
    camera.provider = aimAt(mount, targetAz: targetAz, targetAlt: targetAlt)
    let outcome = try await session.searchRaster(
        halfWidthDeg: 0.3, halfHeightDeg: 0.3, rowSpacingDeg: 0.1, captureStepDeg: 0.1,
        found: found)
    #expect(outcome.found)
    #expect(outcome.stops <= 14, "stops \(outcome.stops)")
    let at = try #require(outcome.atAzAltDeg)
    #expect(abs(at[1] - targetAlt) < 0.06, "alt \(at[1]) vs \(targetAlt)")
}

/// The app's simulate dry-run (ADR 0022): with the large simulate camera and
/// the default search params, an off-centre Moon-sized target — anchored where
/// the app puts it (start + 0.4°, 0.25°) — is still hunted down, so the no-scope
/// UI run actually acquires.
@Test(.timeLimit(.minutes(3)))
func theSimulateDryRunFindsTheOffCentreTarget() async throws {
    let camera = FakeCamera(
        width: 1920, height: 1080, scale: 0.3, rotationDeg: 25, moonRadiusArcsec: 930)
    let (mount, session) = try await simulatedSession(camera)
    let start = try #require(try mount.status().positionsDeg)
    camera.provider = aimAt(mount, targetAz: start[0] + 0.4, targetAlt: start[1] + 0.25)

    // As the app runs it: converging onto the disk after the sighting.
    let outcome = try await session.searchSpiral(
        stepDeg: 0.3, reachDeg: 2.0, converge: MosaicSession.Converge(),
        found: { ($0?.peak ?? 0) >= 120 && ($0?.brightFraction ?? 0) >= 0.1 })

    #expect(outcome.found)
    #expect(outcome.stops > 1, "must hunt for it, not find it at the start")
    #expect(outcome.converged)
    let p = camera.pointing
    #expect(hypot(p.x, p.y) < 930, "ends on the disk: \(p)")
}

/// A search with no altitude reference set yet ties the encoder to the sky
/// from the given reference before arming (the app passes the rough aim), so
/// it can run before Here.
@Test(.timeLimit(.minutes(3)))
func aSearchSetsTheAltitudeReferenceWhenNoneIsSet() async throws {
    let camera = FakeCamera(
        width: 320, height: 240, scale: 1.0, rotationDeg: 0, moonRadiusArcsec: 200)
    let (mount, session) = try await simulatedSession(camera, setReference: false)
    #expect(try mount.status().altitudeDeg == nil, "no reference to begin with")
    let start = try #require(try mount.status().positionsDeg)
    let targetAz = start[0] + 0.2
    camera.provider = aimAt(mount, targetAz: targetAz, targetAlt: start[1])

    let outcome = try await session.searchSpiral(
        stepDeg: 0.1, reachDeg: 0.3, referenceAltitudeDeg: 45,
        found: { ($0?.peak ?? 0) >= 120 && ($0?.brightFraction ?? 0) > 0.15 })

    #expect(outcome.found)
    #expect(try mount.status().altitudeDeg != nil, "the search set the reference")
}

/// Click-to-recentre: a point below the frame's centre (image y down) moves
/// the tube down by the pixel offset at the focal-length scale, azimuth held.
@Test(.timeLimit(.minutes(2)))
func recentreSlewsTheClickedPointTowardTheCentre() async throws {
    let camera = FakeCamera(width: 320, height: 240, scale: 1.0, moonRadiusArcsec: 200)
    let (mount, session) = try await simulatedSession(camera)
    // Against the Moon: the move tracks it all the way (and after).
    let p0 = try #require(try mount.status().positionsDeg)
    let o0 = session.offset(of: p0, at: Date())
    let before = [o0.az, o0.alt]

    try await session.recentre(pixelOffset: PixelOffset(x: 0, y: 200))

    let p1 = try await session.freshPosition()
    let o1 = session.offset(of: p1, at: Date())
    let after = [o1.az, o1.alt]
    defer { try? mount.stopTracking() }
    let arcsecPerPixel = 206.265 * camera.info.pixelSizeUm / 2000  // no calibration yet
    let expectedAltDrop = 200 * arcsecPerPixel / 3600
    // The raw encoder angle wraps (0° → ~360°), so compare the wrapped delta.
    let altDelta = wrap180(after[1] - before[1])
    #expect(altDelta < 0, "altitude should drop: delta \(altDelta)")
    #expect(abs(altDelta + expectedAltDrop) < 0.005, "alt delta \(altDelta) vs -\(expectedAltDrop)")
    #expect(abs(wrap180(after[0] - before[0])) < 0.01, "azimuth should hold")
    #expect(try mount.status().state == "ConnectedReadOnly")
}

// MARK: Converging onto the disk (track 2, 2c)

/// Places the fake Moon's centre at `centre` (arcseconds on the sky from the
/// mount's starting pointing: x along azimuth, y along altitude), with the
/// sky scale the session uses at the 45° reference altitude.
private func moonAt(
    _ mount: MountSession, start: [Double], centre: (x: Double, y: Double)
) -> @Sendable () -> (x: Double, y: Double) {
    { [weak mount] in
        guard let p = try? mount?.status().positionsDeg else { return (1e6, 1e6) }
        let x = wrap180(p[0] - start[0]) * cos(45 * .pi / 180) * 3600
        let y = wrap180(p[1] - start[1]) * 3600
        return (x - centre.x, y - centre.y)
    }
}

/// A Moon bigger than the frame, its limb just inside the frame's right edge
/// at the start: the first frame is only a sliver. The scale matches the
/// session's focal-length guess (0.3″/px), as on the real rig.
private func sliverSetup(mirrored: Bool, rotationDeg: Double = 0) async throws -> (FakeCamera, MountSession, MosaicSession) {
    let camera = FakeCamera(
        width: 640, height: 360, scale: 0.3, rotationDeg: rotationDeg, moonRadiusArcsec: 300,
        mirrored: mirrored)
    let (mount, session) = try await simulatedSession(camera)
    let start = try #require(try mount.status().positionsDeg)
    // Frame half-width 96″: the limb 40″ inside the edge, about a fifth lit.
    camera.provider = moonAt(mount, start: start, centre: (x: 300 + 96 - 40, y: 20))
    return (camera, mount, session)
}

private let appFound: @Sendable (Blob.Found?) -> Bool = {
    ($0?.peak ?? 0) >= 120 && ($0?.brightFraction ?? 0) >= 0.1
}

/// Without converging, a sliver passes `found` and the search stops off the
/// disk — the 2026-11-17 failure; with it, the search ends on the disk.
@Test(.timeLimit(.minutes(3)))
func aSearchConvergesFromALimbSliverOntoTheDisk() async throws {
    let (camera, mount, session) = try await sliverSetup(mirrored: false)

    let plain = try await session.searchSpiral(stepDeg: 0.05, reachDeg: 0.1, found: appFound)
    #expect(plain.found)
    let sliver = try #require(plain.blob)
    #expect(sliver.brightFraction < 0.5, "starts on a sliver: \(sliver.brightFraction)")
    #expect(hypot(camera.pointing.x, camera.pointing.y) > 300, "a plain search stops off the disk")

    let outcome = try await session.searchSpiral(
        stepDeg: 0.05, reachDeg: 0.1, converge: MosaicSession.Converge(), found: appFound)
    #expect(outcome.found)
    #expect(outcome.converged)
    #expect(outcome.convergeSteps > 0)
    // The fake Moon's craters are denser and darker than the real Moon's: a
    // frame dead centre on it reads ~72% lit (2026-11-17 frames on the disk
    // read 95–100%), so here it ends on the "centred and over half lit" rule.
    #expect((outcome.blob?.brightFraction ?? 0) >= 0.5, "lit \(outcome.blob?.brightFraction ?? 0)")
    // The frame's centre is well inside the disk (radius 300″).
    let p = camera.pointing
    #expect(hypot(p.x, p.y) < 300 - 50, "ends at \(p), \(hypot(p.x, p.y))″ from the centre")
    #expect(session.searchOrientation == .asGuessed)
    #expect(try mount.status().state == "ConnectedReadOnly")
}

/// Through a star diagonal the image is mirrored, so the guessed direction
/// walks away from the Moon; converging notices, undoes the step, tries the
/// mirrored orientation, and keeps it.
@Test(.timeLimit(.minutes(3)))
func convergingLearnsAMirroredImage() async throws {
    let (camera, _, session) = try await sliverSetup(mirrored: true)

    let outcome = try await session.searchSpiral(
        stepDeg: 0.05, reachDeg: 0.1, converge: MosaicSession.Converge(), found: appFound)
    #expect(outcome.converged)
    let p = camera.pointing
    #expect(hypot(p.x, p.y) < 300 - 50, "ends at \(p)")
    #expect(session.searchOrientation == .mirroredLeftRight)
}


/// 2026-12-15: the camera sat about a quarter turn round in the diagonal, so
/// no flip of the guess fitted and every converge step lost ground. The
/// quarter turns are tried too, and the search still ends on the disk.
@Test(.timeLimit(.minutes(4)))
func convergingLearnsAQuarterTurnedImage() async throws {
    let (camera, _, session) = try await sliverSetup(mirrored: false, rotationDeg: 90)

    let outcome = try await session.searchSpiral(
        stepDeg: 0.05, reachDeg: 0.1, converge: MosaicSession.Converge(), found: appFound)
    #expect(outcome.converged)
    let p = camera.pointing
    #expect(hypot(p.x, p.y) < 300 - 50, "ends at \(p)")
}
