import Foundation

/// The flow's aimed moves (ADR 0022 amendment 7, steps 4, 7 and 8): to the
/// bright limb for judging exposure, to the terminator for fine focus, and
/// the Recheck after focusing.
extension MosaicSession {
    public enum Feature: String, Sendable {
        /// The bright limb about a quarter of the frame in from one edge, the
        /// rest of the frame Moon: for judging exposure (Auto-set).
        case limb
        /// Where the terminator crosses the axis through the bright limb:
        /// long shadows, the best detail for focusing.
        case terminator
        /// The catalogue's best crater for focusing now (`Craters.best`).
        case crater
        /// The Moon's centre: nothing special to see, but where the plan
        /// and Orient Moon start from.
        case centre
        /// The limb at the top or the bottom of the camera's view, across the
        /// middle of the frame: with Limb and Terminator, a check on all
        /// four sides that the model matches the camera before a capture.
        case top, bottom
    }

    /// The sky offset from the Moon's centre that puts `feature` mid-frame.
    public func featureOffset(_ feature: Feature) throws -> SkyOffset {
        guard let calibration, let here else {
            throw MosaicError(description: "Orient the camera and the Moon first.")
        }
        let phase = Ephemeris.phase(at: clock(), from: settings.site)
        let r = here.moon.diameterDeg / 2 * 3600
        let (lx, ly) = phase.brightLimb
        switch feature {
        case .centre:
            return SkyOffset(x: 0, y: 0)
        case .top, .bottom:
            // A tile at mosaic place C (y down) points at sky(for: −C): the
            // top of the view is sky(for: (0, +1)).
            let d = calibration.sky(for: PixelOffset(x: 0, y: feature == .top ? 1 : -1))
            let n = max(hypot(d.x, d.y), 1e-12)
            return SkyOffset(x: d.x / n * r, y: d.y / n * r)
        case .crater:
            guard let c = Craters.best(at: clock(), from: settings.site) else {
                throw MosaicError(description: "No catalogue crater is sunlit away from the limb now; use Go to Terminator.")
            }
            return SkyOffset(x: c.x * r, y: c.y * r)
        case .terminator:
            // a = −cos(phase angle) along the bright limb's axis.
            let a = -cos(phase.phaseAngleDeg * .pi / 180) * r
            return SkyOffset(x: a * lx, y: a * ly)
        case .limb:
            // How far the frame reaches from its centre along the limb's
            // direction (in the image), then the limb at a quarter of the
            // frame from the edge: half that reach from the centre.
            let u = calibration.image(for: SkyOffset(x: lx, y: ly))
            let n = max(hypot(u.x, u.y), 1e-9)
            let (ux, uy) = (abs(u.x / n), abs(u.y / n))
            let reachPx = min(
                ux > 1e-6 ? Double(camera.info.width) / 2 / ux : .infinity,
                uy > 1e-6 ? Double(camera.info.height) / 2 / uy : .infinity)
            let d = r - 0.5 * reachPx * calibration.arcsecPerPixel
            return SkyOffset(x: d * lx, y: d * ly)
        }
    }

    /// Aims `feature` mid-frame (then the caller tracks on).
    public func goTo(_ feature: Feature) async throws {
        let o = try featureOffset(feature)
        try await goToSky(o)
        let name: String
        switch feature {
        case .centre: name = "the centre"
        case .limb: name = "the bright limb"
        case .terminator: name = "the terminator"
        case .top: name = "the top limb (it should cross the middle of the frame)"
        case .bottom: name = "the bottom limb (it should cross the middle of the frame)"
        case .crater:
            let c = Craters.best(at: clock(), from: settings.site)
            name = c.map { String(format: "%@ (Sun %.0f° up over it)", $0.crater.name, $0.sunAltitudeDeg) } ?? "the crater"
        }
        onEvent(.message(String(format: "At %@: %.0f″, %.0f″ from the Moon's centre.", name, o.x, o.y)))
        if feature == .top || feature == .bottom { try await measureEdgeLimb(feature, at: o) }
    }

    /// Where the limb in view lies from the model's centre, along `aim`'s
    /// way, from its sharp edge (`LimbEdge`) and the encoders. Top and
    /// Bottom together measure the Moon's diameter, which the ephemeris
    /// knows to 0.1%: the encoders' distance between the two, plus the
    /// limbs' places in the frames through the camera's scale, plus the
    /// model's drift in the minutes between. A check on the lot; logged.
    func measureEdgeLimb(_ feature: Feature, at aim: SkyOffset) async throws {
        guard let calibration, let here else { return }
        try camera.configure(exposureUs: settings.exposureUs, gain: settings.gain)
        try camera.start()
        defer { camera.stop() }
        let r = here.moon.diameterDeg / 2 * 3600
        let n = max(hypot(aim.x, aim.y), 1e-9)
        let out = SkyOffset(x: aim.x / n, y: aim.y / n)
        let origin = (here.time, [here.azimuthDeg, here.altitudeDeg])
        var shifts: [Double] = []
        for _ in 0..<3 {
            let f = try await grabFrame()
            let read = try await readAfter(Date().addingTimeInterval(-0.3), limit: 2)
            // Carried to the frame's moment at the tracking rate.
            let rate = ((try? mount.status().tracking) ?? nil) ?? [0, 0]
            let ahead = f.time.timeIntervalSince(read.wall)
            let p = [read.p[0] + rate[0] * ahead, read.p[1] + rate[1] * ahead]
            let pointing = relativeMove(from: origin, to: (clock().addingTimeInterval(f.time.timeIntervalSinceNow), p))
            // Each edge point on a circle of the Moon's radius: how far its
            // centre then sits out along the way (the arc's curve taken out).
            for pt in LimbEdge.points(f, pointing: pointing, calibration: calibration, outward: out) {
                let a = pt.sky.x * out.x + pt.sky.y * out.y
                let b = pt.sky.y * out.x - pt.sky.x * out.y
                guard abs(b) < 0.9 * r else { continue }
                shifts.append(a - (r * r - b * b).squareRoot())
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        let which = feature == .top ? "Top" : "Bottom"
        guard shifts.count >= 30 else {
            onEvent(.message("\(which): the limb wasn't sharp in view (\(shifts.count) edge points); not measured."))
            return
        }
        shifts.sort()
        let shift = shifts[shifts.count / 2]
        let spread = shifts[shifts.count * 3 / 4] - shifts[shifts.count / 4]
        let now = clock()
        edgeLimbs[feature] = (now, r + shift)
        var record: [String: Any] = [
            "time": Self.fileStamp(now), "feature": feature.rawValue, "way": [out.x, out.y], "radius": r,
            "distance": r + shift, "points": shifts.count, "spread": spread,
            "arcsecPerPixel": calibration.arcsecPerPixel,
        ]
        var text = String(
            format: "%@ limb %.0f″ from the model's centre against the Moon's radius of %.0f″ (%+.0f″; %d edge points)",
            which, r + shift, r, shift, shifts.count)
        let other: Feature = feature == .top ? .bottom : .top
        if let o = edgeLimbs[other], now.timeIntervalSince(o.time) < 20 * 60 {
            let d = r + shift + o.distance
            let minutes = now.timeIntervalSince(o.time) / 60
            record["diameter"] = d
            record["minutesApart"] = minutes
            text += String(
                format: ". With %@'s: the diameter measures %.0f″ against %.0f″ (%+.0f″, %+.1f%%; %.1f min apart, any drift of the model meanwhile counts too)",
                other == .top ? "Top" : "Bottom", d, 2 * r, d - 2 * r, (d / (2 * r) - 1) * 100, minutes)
        }
        note("edge", record)
        onEvent(.message(text + "."))
    }

    /// Recheck (step 8): an SCT focuses by moving its main mirror, which
    /// changes the scale and shifts the image. A drift re-measures the scale
    /// (Orient Camera), then the survey re-measures the centre (Orient Moon).
    public func recheck() async throws {
        let before = calibration
        try await orientCamera()
        let fit = try await findCentre()
        if let before, let after = calibration {
            onEvent(
                .message(
                    String(
                        format: "Recheck: scale %.4f → %.4f″ per pixel (%+.2f%%); turned %.1f° → %.1f°; centre moved %.0f″.",
                        before.arcsecPerPixel, after.arcsecPerPixel, (after.arcsecPerPixel / before.arcsecPerPixel - 1) * 100,
                        before.rotationDeg, after.rotationDeg, hypot(fit.centre.x, fit.centre.y))))
        }
    }
}
