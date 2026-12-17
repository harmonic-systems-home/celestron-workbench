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

    let outcome = try await session.searchSpiral(
        stepDeg: 0.3, reachDeg: 2.0,
        found: { ($0?.peak ?? 0) >= 120 && ($0?.brightFraction ?? 0) >= 0.1 })

    #expect(outcome.found)
    #expect(outcome.stops > 1, "must hunt for it, not find it at the start")
    // As the app's Find: then the brightest of nine.
    let gathered = try await session.gatherOnBrightest()
    defer { try? mount.stopTracking() }
    #expect(gathered.inView)
    // Enough Moon for Orient Camera: the frame's middle can be just off the
    // limb with a third of the frame lit (Orient Moon finds the centre).
    #expect(gathered.view.lit >= 0.3, "\(gathered.view.description)")
    let p = camera.pointing
    #expect(hypot(p.x, p.y) < 930 + 300, "ends at the disk: \(p)")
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

/// Once oriented, click-to-recentre and the pan arrows still bring the
/// point to the centre (2026-12-16: they went the wrong way). The camera
/// square to the sky as Orient Camera measures it: a move right shifts the
/// image left, a move up shifts it down.
@Test(.timeLimit(.minutes(2)))
func recentreGoesTheRightWayOnceOriented() async throws {
    let camera = FakeCamera(width: 320, height: 240, scale: 1.0, moonRadiusArcsec: 200)
    let (mount, session) = try await simulatedSession(camera)
    let s = 206.265 * camera.info.pixelSizeUm / 2000
    session.calibration = CameraCalibration(a: -1 / s, b: 0, c: 0, d: 1 / s)
    let p0 = try #require(try mount.status().positionsDeg)
    let o0 = session.offset(of: p0, at: Date())
    try await session.recentre(pixelOffset: PixelOffset(x: 0, y: 200))
    let p1 = try await session.freshPosition()
    let o1 = session.offset(of: p1, at: Date())
    defer { try? mount.stopTracking() }
    let altDelta = wrap180(o1.alt - o0.alt)
    #expect(altDelta < 0, "a point below the centre: the tube goes down (delta \(altDelta))")
    #expect(abs(altDelta + 200 * s / 3600) < 0.005)
}

/// The pan's sky offset for a point is where the plan puts a tile centred
/// on it, for a camera turned and mirrored.
@Test func panAgreesWithThePlanForAnyOrientation() async throws {
    let camera = FakeCamera(width: 320, height: 240, scale: 1.0, moonRadiusArcsec: 200)
    let (_, session) = try await simulatedSession(camera)
    for m in [
        CameraCalibration(a: -1, b: 0, c: 0, d: 1), CameraCalibration(a: 0.3, b: 1.7, c: 1.7, d: -0.3),
        CameraCalibration(a: -0.29, b: 1.69, c: -1.69, d: -0.29),
    ] {
        session.calibration = m
        let c = PixelOffset(x: 120, y: -45)
        let pan = session.panSky(for: c)
        let tile = m.sky(for: PixelOffset(x: -c.x, y: -c.y))
        #expect(abs(pan.x - tile.x) < 1e-9 && abs(pan.y - tile.y) < 1e-9)
        // And the point really is there: it shows at −M·(its sky offset).
        let back = m.image(for: pan)
        #expect(abs(-back.x - c.x) < 1e-9 && abs(-back.y - c.y) < 1e-9)
    }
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


/// Find's brightest of nine (2026-12-16): from a sliver of limb, it moves
/// onto the disk whichever way the camera is turned or mirrored, since it
/// steps by the mount's own places and reads only how bright each frame is.
@Test(.timeLimit(.minutes(4)), arguments: [(false, 0.0), (true, 0.0), (false, 90.0), (true, 88.7)])
func theBrightestOfNineGathersASliverIntoTheFrame(mirrored: Bool, rotationDeg: Double) async throws {
    let (camera, mount, session) = try await sliverSetup(mirrored: mirrored, rotationDeg: rotationDeg)
    var g = MosaicSession.Gather()
    g.stepArcsec = 150  // half this small Moon's width
    g.minStepArcsec = 75
    let outcome = try await session.gatherOnBrightest(g)
    defer { try? mount.stopTracking() }
    #expect(outcome.inView)
    #expect(outcome.flux > 2 * outcome.startFlux, "light \(outcome.startFlux) → \(outcome.flux)")
    // It stops once the view holds enough Moon for its focus (not at the
    // centre): the frame's centre on the disk and a third of it lit.
    let p = camera.pointing
    #expect(hypot(p.x, p.y) < 300 - 30, "ends at \(p), \(hypot(p.x, p.y))″ from the centre")
    #expect(outcome.view.lit >= 0.3, "lit \(outcome.view.lit)")
}

/// No Moon anywhere near: not in view, and back where it started.
@Test(.timeLimit(.minutes(3)))
func theBrightestOfNineReportsNoMoon() async throws {
    let camera = FakeCamera(width: 320, height: 240, scale: 1.0, moonRadiusArcsec: 200)
    let (mount, session) = try await simulatedSession(camera)
    camera.provider = { (1e6, 1e6) }
    let start = try #require(try mount.status().positionsDeg)
    var g = MosaicSession.Gather()
    g.stepArcsec = 150
    let outcome = try await session.gatherOnBrightest(g)
    defer { try? mount.stopTracking() }
    #expect(!outcome.inView)
    #expect(outcome.offsetArcsec == [0, 0])
    let end = try #require(try mount.status().positionsDeg)
    #expect(abs(wrap180(end[0] - start[0])) < 0.02 && abs(end[1] - start[1]) < 0.02)
}

/// The spotting scope's offset: the tube's move between Track and the centre
/// found, less the Moon's own motion meanwhile, in arcminutes on the sky.
@Test func theSpottingOffsetTakesOutTheMoonsMotion() async throws {
    let camera = FakeCamera(width: 320, height: 240, scale: 1.0, moonRadiusArcsec: 200)
    let (_, session) = try await simulatedSession(camera)
    let t0 = Date(timeIntervalSince1970: 1_793_491_200)
    let t1 = t0.addingTimeInterval(600)
    let (m0, m1) = (session.modelMoon(at: t0), session.modelMoon(at: t1))
    let alt = MosaicSession.moonAxes(at: t1, session.settings.site).alt
    // The tube followed the Moon, plus 20′ across and −6′ up.
    let a = MosaicSession.Pointing(time: t0, axesDeg: [100, 30])
    let b = MosaicSession.Pointing(
        time: t1,
        axesDeg: [100 + wrap180(m1.az - m0.az) + 20.0 / 60 / cos(alt * .pi / 180), 30 + (m1.alt - m0.alt) - 6.0 / 60])
    let o = session.spottingOffset(from: a, to: b)
    #expect(abs(o.acrossArcmin - 20) < 0.05, "\(o)")
    #expect(abs(o.upArcmin + 6) < 0.05, "\(o)")
    let m = try #require(SpottingOffset.median([o, SpottingOffset(acrossArcmin: 22, upArcmin: -5), SpottingOffset(acrossArcmin: 19, upArcmin: -7)]))
    #expect(abs(m.offset.acrossArcmin - 20) < 0.1 && abs(m.offset.upArcmin + 6) < 0.1)
}
