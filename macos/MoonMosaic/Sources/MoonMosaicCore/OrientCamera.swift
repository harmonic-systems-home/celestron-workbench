import Foundation

/// Orient Camera (ADR 0022 amendment 7): how the camera sees the sky, from
/// the Moon's own motion. Needs no Here and no focal length.
/// 1. **Drift.** From the Moon held by tracking, tracking pauses and frames
///    follow its drift: the scale, and the camera's turn.
/// 2. **Back.** A goto to where the scope was against the Moon (Undo's move),
///    and tracking again; a hold measures how the image drifts while
///    tracking, which corrects the turn (a mount not level).
/// 3. **One goto across the drift**, a third of the frame, by the motor
///    controllers' gotos. The image moves one way if the camera sees the sky
///    directly and the other way if it is mirrored (a star diagonal): with
///    the drift's way, that settles mirroring. Its own scale and turn, from
///    the encoders, only check the drift's: gear slack gets into them.
/// 4. **Back again**, and tracking on.
extension MosaicSession {
    public struct Orientation: Sendable {
        public let calibration: CameraCalibration
        public let driftArcsecPerPixel: Double
        /// How far the nudge's measured shift was from each prediction (a
        /// fraction of its length): the chosen one must fit and the other not.
        public let errorDirect: Double
        public let errorMirrored: Double
    }

    /// The pointing's change against the Moon between two readings, on the
    /// sky (arcseconds, x along azimuth, y up): the mount's move minus the
    /// Moon's motion meanwhile.
    func skyChange(from a: (Date, [Double]), to b: (Date, [Double])) -> SkyOffset {
        let oa = offset(of: a.1, at: a.0)
        let ob = offset(of: b.1, at: b.0)
        let alt = Self.moonAxes(at: b.0, settings.site).alt
        return SkyOffset(x: wrap180(ob.az - oa.az) * cos(alt * .pi / 180) * 3600, y: wrap180(ob.alt - oa.alt) * 3600)
    }

    /// The drift's image motion with the hold's correction in its direction
    /// only. The Moon's real speed across the sky is known whatever the mount
    /// does, and a mount not level turns the model's motion without changing
    /// its length: so the length stays as measured with the mount stopped,
    /// and what the hold puts along the drift (gear slack, a slow creep) is
    /// left out. On the nights of 2026-12-15 to 12-19 the uncorrected length
    /// gave 0.585–0.592″/px each time; corrected, 0.578–0.605.
    static func turned(_ raw: PixelOffset, toward corrected: PixelOffset) -> PixelOffset {
        let n = hypot(corrected.x, corrected.y)
        guard n > 0 else { return raw }
        let k = hypot(raw.x, raw.y) / n
        return PixelOffset(x: corrected.x * k, y: corrected.y * k)
    }

    /// Which of the drift's steps agree with the rest: the mount is stopped,
    /// so every step moves the image alike for its length. One matched to the
    /// wrong detail would go straight into the scale (the simulator,
    /// 2026-12-20: a few of 21 put it 20% off). Within 12% of the median:
    /// on 2026-12-19 the first steps, the tube still settling, were 8% off.
    static func agreeing(_ steps: [(sky: SkyOffset, px: PixelOffset)]) -> [Bool] {
        // Pixels along and across the step's own way on the sky, per ″.
        let z = steps.map { s -> (x: Double, y: Double) in
            let n = max(s.sky.x * s.sky.x + s.sky.y * s.sky.y, 1e-9)
            return (
                (s.px.x * s.sky.x + s.px.y * s.sky.y) / n, (s.px.y * s.sky.x - s.px.x * s.sky.y) / n
            )
        }
        guard z.count >= 3 else { return z.map { _ in true } }
        let x = z.map(\.x).sorted()[z.count / 2]
        let y = z.map(\.y).sorted()[z.count / 2]
        return z.map { hypot($0.x - x, $0.y - y) <= 0.12 * hypot(x, y) }
    }

    /// Frame pairs across Orient Camera's goto, averaged for the seeing.
    static let gotoPairs = 8

    @discardableResult
    public func orientCamera() async throws -> Orientation {
        try camera.configure(exposureUs: settings.exposureUs, gain: settings.gain)
        try camera.start()
        defer { camera.stop() }
        let guess = 206.265 * camera.info.pixelSizeUm / settings.focalLengthMm
        let short = Double(min(camera.info.width, camera.info.height))
        let stamp = Self.fileStamp(clock())

        func trackMoon(extra: SkyOffset = SkyOffset(x: 0, y: 0)) throws {
            if (try? mount.status().state) == "Armed" { endStep() }
            let r = moonRate(at: clock())
            let alt = Self.moonAxes(at: clock(), settings.site).alt
            let e = MosaicPlanner.axes(for: extra, altitudeDeg: alt)
            try mount.track(azDegS: r.az + e.azDeg, altDegS: r.alt + e.altDeg)
        }
        /// The image's drift (pixels per second) and the encoders' (the
        /// pointing against the model's Moon, ″/s) while tracking.
        func holdDrift(seconds: Double) async throws -> (v: PixelOffset, u: SkyOffset, frames: Int, sigma: Double) {
            let ref = try await grabFrame()
            let refT = clock().addingTimeInterval(ref.time.timeIntervalSinceNow)
            let r0 = try await reading()
            var img: [(t: Double, x: Double, y: Double)] = []
            var enc: [(t: Double, x: Double, y: Double)] = []
            let s0 = Date()
            while Date().timeIntervalSince(s0) < seconds {
                try await Task.sleep(for: .milliseconds(200))
                let f = try await grabFrame()
                let t = clock().addingTimeInterval(f.time.timeIntervalSinceNow).timeIntervalSince(refT)
                let sh = Registration.shift(from: ref, to: f)
                if sh.peak > 0.05 { img.append((t, sh.dx, sh.dy)) }
                let r = try await reading()
                let c = skyChange(from: r0, to: r)
                enc.append((r.0.timeIntervalSince(refT), c.x, c.y))
            }
            guard img.count >= 6 else { return (PixelOffset(x: 0, y: 0), SkyOffset(x: 0, y: 0), img.count, .infinity) }
            let i = Self.slope(img)
            let e = Self.slope(enc)
            // The slope's uncertainty (px/s): the scatter over the spread of times.
            let mt = img.map(\.t).reduce(0, +) / Double(img.count)
            let stt = img.map { ($0.t - mt) * ($0.t - mt) }.reduce(0, +)
            let sigma = stt > 0 ? i.scatter / stt.squareRoot() : .infinity
            return (PixelOffset(x: i.x, y: i.y), SkyOffset(x: e.x, y: e.y), img.count, sigma)
        }
        func trackMoon0() { try? trackMoon() }
        func reading() async throws -> (Date, [Double]) {
            let st = try mount.status()
            if let p = st.positionsDeg, let age = st.positionsAgeMs {
                return (clock().addingTimeInterval(-Double(age) / 1000), p)
            }
            return (clock(), try await freshPosition())
        }
        func back(to home: FollowState.Offset) async throws {
            // Tracking all the way, each axis ending the way it tracks.
            try await rateMove(
                aim: { t in
                    let m = self.modelMoon(at: t)
                    return (Ephemeris.normalize(m.az + home.az), m.alt + home.alt)
                }, speedDegS: 1.5, toleranceDeg: 0.005, trackingWay: true)
            try trackMoon()
            // Let the tube stop ringing after the goto. Not shortened when
            // rehearsing faster: the ringing is the tube's, not the mount's
            // (2026-11-20, the test runner: ringing left in the drift's first
            // frames gave a 4% scale error).
            try await Task.sleep(for: .milliseconds(max(1000, Int(settings.settleSeconds * 2000))))
        }

        /// Waits, tracking, until the image moves only as it did in the hold.
        /// After a fast goto the tube can lie across the gears' slack; it
        /// then stands still while the motor takes the slack up, and the
        /// image runs at the tracking rate (2026-12-19: ~10″/s, for 4 s or
        /// more). At most 12 s: an axis hardly tracking never takes it up.
        func slackTakenUp(drift v: PixelOffset, arcsecPerPixel: Double) async throws {
            let began = Date()
            var steady = 0
            var a = try await grabFrame()
            while steady < 2, Date().timeIntervalSince(began) < 12 {
                try await Task.sleep(for: .seconds(1))
                let b = try await grabFrame()
                let dt = b.time.timeIntervalSince(a.time)
                let sh = Registration.shift(from: a, to: b)
                if dt > 0, sh.peak > 0.05 {
                    // A frame's seeing is ~1″, a pair's ~1.5″.
                    let speed = hypot(sh.dx / dt - v.x, sh.dy / dt - v.y) * arcsecPerPixel
                    steady = speed < 4 ? steady + 1 : 0
                }
                a = b
            }
        }

        // The drift needs Moon detail to follow: refuse at once, without
        // moving, when the frame holds only an edge of it (2026-11-22, the
        // simulator: 1% lit, three attempts failed with nothing matched).
        if let f = try? await grabFrame() {
            let lit = Blob.find(f, thresholdFraction: 0.3)?.brightFraction ?? 0
            if lit < 0.1 {
                throw MosaicError(
                    description: String(
                        format:
                            "Too little Moon in view for Orient Camera (%.0f%% of the frame lit). Search again, or nudge the Moon into the frame (the terminator is best), then try again.",
                        lit * 100))
            }
        }

        var why = ""
        for attempt in 1...3 {
            // Held on the Moon, wherever it is now, and still: at least 3 s
            // after the last move, for the tube's ringing (the test runner:
            // ringing left from the search's last move biased the scale 2%).
            try trackMoon()
            let still = max(1.0, 3 - Date().timeIntervalSince(lastMoveEnd))
            try await Task.sleep(for: .seconds(still))
            let start = try await reading()
            let home = offset(of: start.1, at: start.0)

            // 1. Drift.
            try mount.stopTracking()
            let stopped = Date()
            try await Task.sleep(for: .milliseconds(500))
            // A read made after the mount stopped, so every frame's position
            // is the still mount's: a read from while it still tracked, then
            // a fresh one partway through, put a jump of up to the Moon's
            // rate × 2 s into the drift (2026-11-20, the test runner: ±3–4%
            // scale errors, worse with the ASI482MC).
            _ = try await readAfter(stopped.addingTimeInterval(0.2), limit: 4)
            var drift: [(Frame, (Date, [Double]))] = []
            let t0 = Date()
            let step = settings.driftSeconds / Double(settings.driftFrames)
            for n in 0...settings.driftFrames {
                onEvent(
                    .detail(
                        String(
                            format: "Drifting (tracking paused): frame %d of %d, %.0f s left", n + 1,
                            settings.driftFrames + 1, Double(settings.driftFrames - n) * step)))
                let wait = t0.addingTimeInterval(Double(n) * step).timeIntervalSinceNow
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
                let f = try await grabFrame()
                let r = try await reading()
                // The frame's moment, with the (still) mount's position.
                drift.append((f, (clock().addingTimeInterval(f.time.timeIntervalSinceNow), r.1)))
            }
            keep(drift.enumerated().map { ("\(stamp)-o\(attempt)-drift\(String(format: "%02d", $0.offset))", $0.element.0) }, in: "orient")
            var dSky = SkyOffset(x: 0, y: 0)
            var dPx = PixelOffset(x: 0, y: 0)
            var used = 0
            var pairSeconds = 0.0
            var records: [[String: Any]] = []
            // Pairs half the drift apart, each frame in at most two: the
            // scale is the drift's length over its pixels, and a frame's
            // seeing tip-tilt (RMS ~1″, ~3 px) counts against the whole
            // baseline. Pairs ~40 px apart only summed to a few frames' worth
            // of baseline: ±2% scatter, −3.5% at worst (2026-11-22, the test
            // runner). At least ~40 px, clear of the sensor's fixed pattern
            // at zero (one drift in a dozen locked onto noise at ~10 px), and
            // at most a third of the frame, for overlap.
            let perStep = hypot(skyChange(from: drift[0].1, to: drift[1].1).x, skyChange(from: drift[0].1, to: drift[1].1).y) / guess
            let minLag = max(1, Int((40 / max(perStep, 1)).rounded(.up)))
            let maxLag = max(1, Int(0.33 * short / max(perStep, 1)))
            let lag = max(1, min(max(minLag, drift.count / 2), maxLag, drift.count - 1))
            var steps: [(sky: SkyOffset, px: PixelOffset, seconds: Double)] = []
            for i in 0..<max(0, drift.count - lag) {
                let (a, b) = (drift[i], drift[i + lag])
                let sky = skyChange(from: a.1, to: b.1)
                let expected = hypot(sky.x, sky.y) / guess
                let r = Registration.shift(from: a.0, to: b.0, minShift: max(6, 0.4 * expected))
                let ok = r.peak > 0.05
                records.append(["sky": [sky.x, sky.y], "shift": [r.dx, r.dy, r.peak], "used": ok, "lag": lag])
                if ok { steps.append((sky, PixelOffset(x: r.dx, y: r.dy), b.1.0.timeIntervalSince(a.1.0))) }
            }
            let agree = Self.agreeing(steps.map { ($0.sky, $0.px) })
            for s in zip(steps, agree).filter(\.1).map(\.0) {
                dSky = SkyOffset(x: dSky.x + s.sky.x, y: dSky.y + s.sky.y)
                dPx = PixelOffset(x: dPx.x + s.px.x, y: dPx.y + s.px.y)
                pairSeconds += s.seconds
                used += 1
            }
            // 2. Back, tracking, to the drift frame with the most detail both
            // ways: the hold next watches one patch, and a bland mare (or
            // the limb alone, which shows motion across it only) can't show
            // its drift.
            let scores = drift.map { Registration.detail($0.0) }
            let best = scores.indices.max { scores[$0].weak < scores[$1].weak } ?? 0
            let detail = scores.isEmpty ? (strong: 0.0, weak: 0.0) : scores[best]
            let followed = used >= 2 && hypot(dPx.x, dPx.y) > 10
            // A drift that couldn't be followed goes back to where it started:
            // its "most detailed" frame is then only noise, perhaps off the
            // Moon (2026-11-22, the simulator: left beside the limb).
            let spot = drift.isEmpty || !followed ? home : offset(of: drift[best].1.1, at: drift[best].1.0)
            onEvent(.detail(followed ? "Back to the drift's most detailed spot, tracking again" : "Back to the start, tracking again"))
            try await back(to: spot)
            guard followed else {
                why = "the drift couldn't be followed (\(used) of \(settings.driftFrames) steps matched)"
                note("orient", ["time": stamp, "attempt": attempt, "drift": records, "result": why])
                onEvent(.message("Orient camera attempt \(attempt) of 3: \(why); trying again."))
                continue
            }
            // 3. Hold there, tracking: how the image drifts while the mount
            // follows the model's Moon. The real Moon slides against the
            // model (a mount not level: 2026-11-20, first night, 1–2″/s), and
            // that slide is in the drift and the nudge as well: measured
            // here, it comes out of both and becomes the model's correction.
            // Longer where the detail is thin. Its error goes straight into
            // the scale, as a share of the drift's speed (~50 px/s): 8 s at
            // 2.5 frames a second measured it to ±0.5 px/s, the scale then
            // ±1.5% where the drift alone was ±0.4% (2026-11-22, the test
            // runner); 16 s at 5 a second, about four times better.
            onEvent(.detail("Holding on the Moon, tracking, to see how it drifts"))
            let hold = try await holdDrift(seconds: detail.weak < 0.3 ? 32 : 16)
            // The real Moon's slide against the model moved the image too:
            // M·slide = M·u − v (the hold), so the drift's image motion
            // against the model's Moon is dPx + (M·u − v)·t. M·u needs M:
            // first without it, then with that first answer.
            let rawPx = dPx
            dPx = PixelOffset(x: rawPx.x - hold.v.x * pairSeconds, y: rawPx.y - hold.v.y * pairSeconds)
            func firstGuess() -> CameraCalibration {
                let k = hypot(dPx.x, dPx.y) / hypot(dSky.x, dSky.y)
                let phi = atan2(dPx.y, dPx.x) - atan2(dSky.y, dSky.x)
                return CameraCalibration(a: cos(phi) * k, b: -sin(phi) * k, c: sin(phi) * k, d: cos(phi) * k)
            }
            let mu = firstGuess().image(for: hold.u)
            dPx = PixelOffset(x: dPx.x + mu.x * pairSeconds, y: dPx.y + mu.y * pairSeconds)
            dPx = Self.turned(rawPx, toward: dPx)
            let scale = hypot(dSky.x, dSky.y) / hypot(dPx.x, dPx.y)
            // The two maps the drift allows: a turn and a scale, seen directly
            // or mirrored (reflected across the image's x axis, then turned).
            func similarity(_ sky: SkyOffset, _ px: PixelOffset, mirrored: Bool) -> CameraCalibration {
                let k = hypot(px.x, px.y) / hypot(sky.x, sky.y)
                let s = mirrored ? SkyOffset(x: sky.x, y: -sky.y) : sky
                let phi = atan2(px.y, px.x) - atan2(s.y, s.x)
                let (c, sn) = (cos(phi) * k, sin(phi) * k)
                // M = k R(phi) F, F = diag(1, −1) when mirrored.
                let f = mirrored ? -1.0 : 1.0
                return CameraCalibration(a: c, b: -sn * f, c: sn, d: c * f)
            }
            // (Which one is "mirrored" is the map's own determinant: the
            // image's y runs down while the sky's runs up.)
            let candidates = [similarity(dSky, dPx, mirrored: false), similarity(dSky, dPx, mirrored: true)]
            let direct = candidates.first { !$0.mirrored } ?? candidates[0]
            let mirrored = candidates.first { $0.mirrored } ?? candidates[1]

            // 3. One goto across the drift, up to a third of the frame, by the
            // motor controllers' fast gotos: the encoders measure it to a
            // unit (0.08″), and it starts and ends with each axis turning
            // the way it tracks, the gears' slack taken up the same way, so
            // the tube moves nearly as they did. Its image shift tells
            // mirrored from direct, and checks the drift's scale and turn.
            // (From 2026-11-24 to 12-19 the scale and turn were the goto's.
            // On 12-19 the tube ended 44″ from where the altitude encoder
            // said, the gears' slack: 0.672″/px and 93°, where the tiles
            // showed 0.584″ and 102°. See `turned` for the drift's.)
            onEvent(.detail("One goto across the drift, to tell mirrored from direct and check the scale"))
            // A third of the frame, or less if the frame matching's square
            // (a power of two, of the frame binned 2×2, at most 512) would
            // hold too little of both frames: about 300 px on the ASI662's
            // 1080, 77 on the test camera's 360.
            var crop = 1
            while crop * 2 <= min(camera.info.width, camera.info.height) / 2 && crop < 512 { crop *= 2 }
            let size = min(short / 3, 0.6 * Double(crop)) * scale
            let n = hypot(dSky.x, dSky.y)
            var across = SkyOffset(x: -dSky.y / n * size, y: dSky.x / n * size)
            // The way that keeps azimuth turning the way it tracks: the goto
            // needn't go past and back.
            if across.x * moonRate(at: clock()).az < 0 { across = SkyOffset(x: -across.x, y: -across.y) }
            // Several frames at each end, each with the encoders while
            // tracking (which holds the pointing against the model's Moon):
            // a frame's seeing tip-tilt (RMS ~1″, 3–4 px on the scope) would
            // be a few % of the goto's shift from one pair.
            func frames() async throws -> [(Frame, (Date, [Double]))] {
                var out: [(Frame, (Date, [Double]))] = []
                for k in 0..<Self.gotoPairs {
                    if k > 0 { try await Task.sleep(for: .milliseconds(250)) }
                    let f = try await grabFrame()
                    let r = try await reading()
                    out.append((f, (clock().addingTimeInterval(f.time.timeIntervalSinceNow), r.1)))
                }
                return out
            }
            let before = try await frames()
            let r0 = try await reading()
            let from = offset(of: r0.1, at: r0.0)
            let by = MosaicPlanner.axes(for: across, altitudeDeg: Self.moonAxes(at: clock(), settings.site).alt)
            let to = FollowState.Offset(az: from.az + by.azDeg, alt: from.alt + by.altDeg)
            _ = try await gotoAim { t in
                let m = self.modelMoon(at: t)
                return (Ephemeris.normalize(m.az + to.az), m.alt + to.alt)
            }
            try trackMoon()
            // The tube's ringing after the goto (see `back`).
            try await Task.sleep(for: .milliseconds(max(1000, Int(settings.settleSeconds * 2000))))
            try await slackTakenUp(drift: hold.v, arcsecPerPixel: scale)
            let after = try await frames()
            keep([("\(stamp)-o\(attempt)-nudge-0", before[0].0), ("\(stamp)-o\(attempt)-nudge-1", after[0].0)], in: "orient")
            // Each pair less the hold's drift over the time between: the
            // image's (v) from the shift, the encoders' (u) from the move.
            // With the slide s = u − M⁻¹v, the shift is M·(move − s·t), so
            // shift − v·t = M·(move − u·t). Summed over the pairs that match.
            var nSkySum = SkyOffset(x: 0, y: 0)
            var shiftSum = PixelOffset(x: 0, y: 0)
            var encoders = SkyOffset(x: 0, y: 0)
            var peaks: [Double] = []
            var matched = 0
            for (b0, a1) in zip(before, after) {
                let e = skyChange(from: b0.1, to: a1.1)
                let dt = a1.0.time.timeIntervalSince(b0.0.time)
                let sky = SkyOffset(x: e.x - hold.u.x * dt, y: e.y - hold.u.y * dt)
                let r = Registration.shift(from: b0.0, to: a1.0, minShift: max(6, 0.25 * hypot(sky.x, sky.y) / scale))
                peaks.append(r.peak)
                guard r.peak > 0.05 else { continue }
                nSkySum = SkyOffset(x: nSkySum.x + sky.x, y: nSkySum.y + sky.y)
                shiftSum = PixelOffset(x: shiftSum.x + r.dx - hold.v.x * dt, y: shiftSum.y + r.dy - hold.v.y * dt)
                encoders = SkyOffset(x: encoders.x + e.x, y: encoders.y + e.y)
                matched += 1
            }
            let k = Double(max(matched, 1))
            let nSky = SkyOffset(x: nSkySum.x / k, y: nSkySum.y / k)
            encoders = SkyOffset(x: encoders.x / k, y: encoders.y / k)
            let shift = (
                dx: shiftSum.x / k, dy: shiftSum.y / k,
                peak: matched * 2 > before.count ? peaks.sorted()[peaks.count / 2] : 0
            )
            // 4. Back again.
            onEvent(.detail("Back again"))
            try await back(to: spot)
            onEvent(.detail(nil))

            // Mirrored or direct by direction: the drift's map that puts the
            // goto's shift the way it went.
            func angle(_ m: CameraCalibration) -> Double {
                let q = m.image(for: nSky)
                let d = atan2(shift.dy, shift.dx) - atan2(q.y, q.x)
                return abs(atan2(sin(d), cos(d))) * 180 / .pi
            }
            func error(_ m: CameraCalibration) -> Double {
                let q = m.image(for: nSky)
                return hypot(q.x - shift.dx, q.y - shift.dy) / max(1, hypot(q.x, q.y))
            }
            let (eD, eM) = (error(direct), error(mirrored))
            let (aD, aM) = (angle(direct), angle(mirrored))
            let bestAngle = min(aD, aM)
            let drifts = aM < aD ? mirrored : direct
            // The goto's own map, mirrored as the drift's (by its
            // determinant, like `direct` and `mirrored`): the check.
            let shiftPx = PixelOffset(x: shift.dx, y: shift.dy)
            let g = [false, true].map { similarity(nSky, shiftPx, mirrored: $0) }
                .first { $0.mirrored == drifts.mirrored } ?? drifts
            let turnDiff = wrap180(g.rotationDeg - drifts.rotationDeg)
            let ratio = scale / g.arcsecPerPixel
            why = String(
                format: "drift %d steps, %.0f″ → %.0f px (%.4f″/px, turned %.1f°); goto (%.0f″, %.0f″) → (%.0f, %.0f) px, match %.2f (%.4f″/px, turned %.1f°); angle %.0f° direct, %.0f° mirrored",
                used, n, hypot(dPx.x, dPx.y), scale, drifts.rotationDeg, nSky.x, nSky.y, shift.dx, shift.dy, shift.peak,
                g.arcsecPerPixel, g.rotationDeg, aD, aM)
            why += String(
                format: "; the hold (%.2f, %.2f) px/s ± %.2f, %d frames, over %.0f s", hold.v.x, hold.v.y, hold.sigma, hold.frames, pairSeconds)
            note(
                "orient",
                [
                    "time": stamp, "attempt": attempt, "drift": records, "scale": scale,
                    "nudge": [
                        "sky": [nSky.x, nSky.y], "encoders": [encoders.x, encoders.y],
                        "shift": [shift.dx, shift.dy, shift.peak], "arcsecPerPixel": g.arcsecPerPixel,
                        "rotationDeg": g.rotationDeg,
                    ],
                    "driftRotationDeg": drifts.rotationDeg,
                    "hold": ["image": [hold.v.x, hold.v.y], "encoders": [hold.u.x, hold.u.y], "seconds": pairSeconds],
                    "errorDirect": eD, "errorMirrored": eM, "guessArcsecPerPixel": guess,
                ])
            // The goto's against the drift's: the drift is a few % off at
            // worst, and its way within a few degrees; much more is a shift
            // that matched the wrong thing.
            guard shift.peak > 0.05, bestAngle <= 35, max(aD, aM) >= bestAngle + 60, (0.85...1.18).contains(ratio),
                abs(turnDiff) <= 10
            else {
                onEvent(.message("Orient camera attempt \(attempt) of 3 didn't settle (\(why)); trying again."))
                continue
            }
            // Good nights agree within 5% and 4°. A wider gap is measured
            // again (2026-12-19, accepted: 13% and 9°, and the tiles were
            // aimed too far apart); the last attempt takes the drift's, with
            // a warning.
            if !(0.94...1.06).contains(ratio) || abs(turnDiff) > 5 {
                guard attempt == 3 else {
                    onEvent(.message("Orient camera attempt \(attempt) of 3: the goto and the drift disagree (\(why)); trying again."))
                    continue
                }
                onEvent(
                    .message(
                        "WARNING: the camera's scale and turn are uncertain (the goto and the drift disagree three times). Run Orient Camera again before Plan."
                    ))
            }
            let m = drifts
            calibration = m
            // The slide, now the camera is known: u − M⁻¹·v.
            // Applied only when it's measured well: enough frames matched,
            // some detail both ways, and an uncertainty under 0.5″/s.
            let sigma = hold.sigma * m.arcsecPerPixel
            if hold.frames >= 6, detail.weak >= 0.15, sigma < 0.5 {
                let iv = m.sky(for: hold.v)
                let slide = SkyOffset(x: hold.u.x - iv.x, y: hold.u.y - iv.y)
                let alt = Self.moonAxes(at: clock(), settings.site).alt
                self.drift.addRate(
                    (az: slide.x / cos(alt * .pi / 180) / 3600, alt: slide.y / 3600), at: clock())
                trackMoon0()
                onEvent(
                    .message(
                        String(
                            format: "Tracking drift: the Moon slides %.1f ± %.1f″/s against the model (image %.1f″/s while tracking; detail %.2f); corrected from now.",
                            hypot(slide.x, slide.y), sigma, hypot(iv.x, iv.y), detail.weak)))
            } else {
                onEvent(
                    .message(
                        String(
                            format: "Tracking drift not measured well (detail %.2f, %d frames matched, ±%.1f″/s); left uncorrected for the limb check to settle.",
                            detail.weak, hold.frames, sigma.isFinite ? sigma : 99)))
            }
            onEvent(
                .message(
                    String(
                        format: "Camera oriented: %.4f″ per pixel (%+.0f%% against %.3f from the %.0f mm focal length; the goto's %+.1f%%), turned %.1f° (the goto's %+.1f°), %@. (%@)",
                        m.arcsecPerPixel, (m.arcsecPerPixel / guess - 1) * 100, guess, settings.focalLengthMm,
                        (1 / ratio - 1) * 100, m.rotationDeg, turnDiff, m.mirrored ? "mirrored (a diagonal)" : "not mirrored", why)))
            if abs(m.arcsecPerPixel / guess - 1) > 0.25 {
                onEvent(.message("The scale differs from the focal length's by more than 25%: a Barlow or reducer? If not, check the focal length in Settings."))
            }
            return Orientation(calibration: m, driftArcsecPerPixel: scale, errorDirect: eD, errorMirrored: eM)
        }
        throw MosaicError(description: "Orient camera failed 3 times (\(why)). Put Moon detail (the terminator is best) in view and try again.")
    }
}
