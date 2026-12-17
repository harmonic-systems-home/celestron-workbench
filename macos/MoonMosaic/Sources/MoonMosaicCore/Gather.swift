import Foundation

/// Find's second half (2026-12-16): the brightest of nine. A sighting can be
/// the tip of a crescent or a sliver of limb, too little for Orient Camera's
/// drift to follow. So the mount visits the sighting and the eight places
/// around it, half a Moon apart, measures how much moonlight each frame
/// holds, and goes to the brightest; if that was an outer one, it does the
/// same around it, up to `maxRounds` times. It needs no knowledge of how
/// the camera is turned or mirrored (Converge, which stepped by where the
/// image said, guessed that and failed on 2026-12-15): the places are the
/// mount's own, and only the brightness is read from the frames. Total
/// light above the sky is kept by blur, so it works before focusing.
extension MosaicSession {
    public struct Gather: Sendable {
        /// Between neighbouring places, arcseconds on the sky: half the
        /// Moon's width, so a sighting on its very edge has its thick part
        /// in reach.
        public var stepArcsec: Double = 900
        /// Then the same at half the step, and half again, down to this
        /// (nil: a third of the frame's short side). A thin crescent is
        /// narrower than the first step: every one of the nine can miss its
        /// lit band (2026-12-16, the find set: a waning crescent ended on
        /// the limb with a tenth of the frame lit).
        public var minStepArcsec: Double?
        /// Rounds at each step.
        public var maxRounds: Int = 3
        /// Enough Moon for Orient Camera: this share of the frame lit when
        /// it's sharp, or `enoughBlurred` when it isn't (blur spreads a
        /// limb's light, so a blurred frame reads more lit than it is). A
        /// frame with enough needs no 3×3 at all, and the 3×3 stops
        /// refining once it has enough (2026-12-16: the operator didn't
        /// want the extra time when the view is already good).
        public var enoughSharp: Double = 0.3
        public var enoughBlurred: Double = 0.45
        /// An outer place must beat the middle by this factor to move to
        /// it: near-equal frames (the Moon filling them all) stay put.
        public var margin: Double = 1.1
        /// The Moon counts as in view at this much light above the sky,
        /// counts per pixel averaged over the frame (a sliver of 2% of the
        /// frame at 100 counts is 2).
        public var minFlux: Double = 0.5
        public init() {}
    }

    public struct GatherOutcome: Sendable {
        /// The brightest frame holds the Moon.
        public let inView: Bool
        public let rounds: Int
        public let moves: Int
        /// Where it ended from the start, arcseconds (x along azimuth, y up).
        public let offsetArcsec: [Int]
        /// Light above the sky at the start and at the end (counts per pixel).
        public let startFlux: Double
        public let flux: Double
        public let atAzAltDeg: [Double]
        /// The end frame's view: lit share, and whether it looked in focus.
        public let view: View
    }

    /// How much of a frame the Moon fills, and whether it looks in focus.
    public struct View: Sendable, Equatable {
        /// Share of the frame lit (above 30% of the way from sky to the top).
        public let lit: Double
        /// Fine detail against the lit level: the frame binned to cells
        /// about 4.7″ across (the ASI482MC's 8×8; Bayer and noise averaged
        /// away), less its 3×3 local mean, over the lit cells. In focus
        /// 0.02–0.06; far out of focus under 0.015 (2026-12-15 orient
        /// frames 0.047, the 2026-12-12 defocused sighting 0.014, the
        /// simulator's sharp and blurred frames). A wrong call costs little:
        /// it only sets how much lit is enough.
        public let detail: Double
        public var sharp: Bool { detail >= 0.018 }
        public func enough(_ g: Gather) -> Bool { lit >= (sharp ? g.enoughSharp : g.enoughBlurred) }
        public var description: String {
            String(format: "%.0f%% lit, %@ (detail %.3f)", lit * 100, sharp ? "sharp" : "blurred", detail)
        }
    }

    static func view(_ f: Frame, arcsecPerPixel: Double = 0.59) -> View {
        let b = max(2, Int((4.7 / arcsecPerPixel / 2).rounded()) * 2)
        let (w, h) = (f.width / b, f.height / b)
        guard w >= 3, h >= 3 else { return View(lit: 0, detail: 0) }
        var a = [Double](repeating: 0, count: w * h)
        f.pixels.withUnsafeBufferPointer { p in
            for y in 0..<(h * b) {
                let row = y * f.width
                let oy = (y / b) * w
                for x in 0..<(w * b) { a[oy + x / b] += Double(p[row + x]) }
            }
        }
        let n = Double(b * b)
        for i in a.indices { a[i] /= n }
        let sorted = a.sorted()
        let sky = sorted[Int(0.05 * Double(sorted.count - 1))]
        let top = sorted[Int(0.995 * Double(sorted.count - 1))]
        guard top - sky > 4 else { return View(lit: 0, detail: 0) }
        let cut = sky + 0.3 * (top - sky)
        var litCount = 0, cells = 0
        var fine = 0.0, level = 0.0
        for y in 0..<h {
            for x in 0..<w {
                let v = a[y * w + x]
                guard v > cut else { continue }
                litCount += 1
                guard x > 0, y > 0, x < w - 1, y < h - 1 else { continue }
                var m = 0.0
                for dy in -1...1 { for dx in -1...1 { m += a[(y + dy) * w + x + dx] } }
                fine += abs(v - m / 9)
                level += v - sky
                cells += 1
            }
        }
        let lit = Double(litCount) / Double(w * h)
        return View(lit: lit, detail: cells > 0 && level > 0 ? fine / level : 0)
    }

    /// The frame's 256-bin histogram (every pixel: a colour camera's raw
    /// frame is a Bayer mosaic, and skipping pixels would read one colour).
    static func histogram(_ f: Frame) -> [Int] {
        var h = [Int](repeating: 0, count: 256)
        for v in f.pixels { h[Int(v)] += 1 }
        return h
    }

    /// The level below which `fraction` of the pixels lie.
    static func level(_ h: [Int], fraction: Double) -> Int {
        let n = h.reduce(0, +)
        var sum = 0
        for (v, c) in h.enumerated() {
            sum += c
            if Double(sum) >= fraction * Double(n) { return v }
        }
        return 255
    }

    /// Light above `sky` (plus a noise margin), counts per pixel over the
    /// whole frame.
    static func flux(_ h: [Int], sky: Int) -> Double {
        let floor = sky + 4
        let n = h.reduce(0, +)
        guard n > 0 else { return 0 }
        var sum = 0.0
        for v in stride(from: floor + 1, to: 256, by: 1) { sum += Double(h[v] * (v - sky)) }
        return sum / Double(n)
    }

    /// The brightest of nine, from where the mount points now. Leaves the
    /// mount tracking the Moon at the brightest place.
    public func gatherOnBrightest(
        _ g: Gather = Gather(), cancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> GatherOutcome {
        try camera.configure(exposureUs: settings.exposureUs, gain: settings.gain)
        try camera.start()
        defer { camera.stop() }
        // The controller won't arm without a true altitude: before Here, the
        // Moon's computed one (it is in view).
        if try mount.status().altitudeDeg == nil {
            try mount.setAltitudeReference(Self.moonAxes(at: clock(), settings.site).alt)
        }
        try await armForStep()
        let p0 = try await freshPosition()
        let t0 = clock()
        let m0 = modelMoon(at: t0)
        let alt = Self.moonAxes(at: t0, settings.site).alt
        let cosAlt = max(cos(alt * .pi / 180), 0.1)
        let stamp = Self.fileStamp(t0)
        let short = Double(min(camera.info.width, camera.info.height)) * scaleGuessPublic
        let minStep = g.minStepArcsec ?? short / 3

        /// Axis angles for a place (arcseconds from the start) now, riding
        /// on the Moon's motion since the start.
        func aim(_ c: [Int]) -> (az: Double, alt: Double) {
            var d = (az: 0.0, alt: 0.0)
            if searchFollowsMoon {
                let m = modelMoon(at: clock().addingTimeInterval(0.5))
                d = (wrap180(m.az - m0.az), m.alt - m0.alt)
            }
            return (p0[0] + Double(c[0]) / 3600 / cosAlt + d.az, p0[1] + Double(c[1]) / 3600 + d.alt)
        }
        var at = [0, 0]
        var moves = 0
        func go(_ c: [Int]) async throws {
            guard c != at else { return }
            // Twice: the second, short, takes up the Moon's motion during the first.
            for _ in 0..<2 {
                let a = aim(c)
                try await searchGoTo(az: a.az, alt: a.alt)
            }
            at = c
            moves += 1
        }
        var histograms: [[Int]: [Int]] = [:]
        var frames: [[Int]: Frame] = [:]
        var views: [[Int]: View] = [:]
        func measure(_ c: [Int]) async throws {
            guard histograms[c] == nil else { return }
            try await go(c)
            _ = try await grabFrame()  // one that began before the move ended
            let f = try await grabFrame()
            histograms[c] = Self.histogram(f)
            frames[c] = f
            views[c] = Self.view(f, arcsecPerPixel: scaleGuessPublic)
        }
        // The sky: the darkest of all the frames' dark ends, so a frame wholly
        // on the Moon doesn't count its maria as sky.
        func fluxes() -> [[Int]: Double] {
            let sky = histograms.values.map { Self.level($0, fraction: 0.05) }.min() ?? 0
            return histograms.mapValues { Self.flux($0, sky: sky) }
        }
        let ring = [[1, 0], [1, 1], [0, 1], [-1, 1], [-1, 0], [-1, -1], [0, -1], [1, -1]]
        var centre = [0, 0]
        var rounds = 0
        var step = g.stepArcsec
        try await measure(centre)
        if let v = views[centre], v.enough(g) {
            onEvent(.message("Brightest of nine not needed: \(v.description) at the sighting."))
        }
        levels: while step >= minStep * 0.99, !cancelled(), !(views[centre]?.enough(g) ?? false) {
            let k = Int(step.rounded())
            for _ in 0..<g.maxRounds {
                if cancelled() { break levels }
                rounds += 1
                onEvent(.detail(String(format: "Brightest of nine: round %d, %.0f′ apart", rounds, step / 60)))
                for r in ring {
                    if cancelled() { break }
                    try await measure([centre[0] + r[0] * k, centre[1] + r[1] * k])
                }
                let f = fluxes()
                let around = ring.map { [centre[0] + $0[0] * k, centre[1] + $0[1] * k] }
                guard let best = around.max(by: { (f[$0] ?? 0) < (f[$1] ?? 0) }) else { break levels }
                let here = f[centre] ?? 0
                onEvent(
                    .message(
                        String(
                            format: "Brightest of nine, %.0f′ apart: the middle %.1f, the best around it %.1f.",
                            step / 60, here, f[best] ?? 0)))
                if (f[best] ?? 0) <= g.margin * here { break }
                centre = best
                if views[centre]?.enough(g) == true { break levels }
            }
            if let v = views[centre] {
                onEvent(.message("Brightest of nine at \(Int(step / 60))′: \(v.description)."))
            }
            // Nothing anywhere: no finer look will find it.
            if (fluxes().values.max() ?? 0) < g.minFlux { break }
            step /= 2
        }
        try await go(centre)
        let f = fluxes()
        let startFlux = f[[0, 0]] ?? 0
        let endFlux = f[centre] ?? 0
        let inView = endFlux >= g.minFlux
        let pos = try await freshPosition()
        // The frames, for the next day.
        keep(frames.map { ("\(stamp)-nine-\($0.key[0])_\($0.key[1])", $0.value) }, in: "search")
        note(
            "search",
            [
                "kind": "brightestOfNine", "time": stamp, "rounds": rounds, "moves": moves,
                "end": centre, "inView": inView, "minStep": minStep,
                "flux": Dictionary(uniqueKeysWithValues: f.map { ("\($0.key[0]),\($0.key[1])", $0.value) }),
            ])
        if inView { markOnMoon(pos, at: clock()) }
        endStep()
        let r = moonRate(at: clock())
        try? mount.track(azDegS: r.az, altDegS: r.alt)
        onEvent(
            .message(
                inView
                    ? String(
                        format: "Brightest of nine: %@ (light %.1f, from %.1f at the sighting) in %d moves.",
                        centre == [0, 0] ? "the sighting was the best place" : String(format: "moved %.1f′ across, %.1f′ up", Double(centre[0]) / 60, Double(centre[1]) / 60),
                        endFlux, startFlux, moves)
                    : "Brightest of nine: no Moon in any of the frames."))
        return GatherOutcome(
            inView: inView, rounds: rounds, moves: moves, offsetArcsec: centre, startFlux: startFlux,
            flux: endFlux, atAzAltDeg: pos, view: views[centre] ?? View(lit: 0, detail: 0))
    }
}

// MARK: The spotting scope's offset (2026-12-16)

/// How far the main scope's view sits from the spotting scope's crosshair:
/// arcminutes across (along azimuth on the sky) and up, measured when Find
/// centre succeeds against where the mount pointed when Track was pressed
/// with the Moon in the spotting scope. Fixed to the tube, so it holds at
/// any altitude.
public struct SpottingOffset: Sendable, Codable, Equatable {
    public var acrossArcmin: Double
    public var upArcmin: Double
    public init(acrossArcmin: Double, upArcmin: Double) {
        self.acrossArcmin = acrossArcmin
        self.upArcmin = upArcmin
    }
    public var sky: SkyOffset { SkyOffset(x: acrossArcmin * 60, y: upArcmin * 60) }
    public var size: Double { hypot(acrossArcmin, upArcmin) }

    /// The median of recent nights' values, each axis on its own, and their
    /// spread (the largest distance of one from the median).
    public static func median(_ all: [SpottingOffset]) -> (offset: SpottingOffset, spread: Double)? {
        guard !all.isEmpty else { return nil }
        func med(_ v: [Double]) -> Double {
            let s = v.sorted()
            return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        let m = SpottingOffset(acrossArcmin: med(all.map(\.acrossArcmin)), upArcmin: med(all.map(\.upArcmin)))
        let spread = all.map { hypot($0.acrossArcmin - m.acrossArcmin, $0.upArcmin - m.upArcmin) }.max() ?? 0
        return (m, spread)
    }
}

extension MosaicSession {
    /// Where the mount points, and when: kept when Track is pressed.
    public struct Pointing: Sendable {
        public let time: Date
        public let axesDeg: [Double]
    }

    public func pointingNow() async throws -> Pointing {
        Pointing(time: clock(), axesDeg: try await freshPosition())
    }

    /// The offset from `from` (Track, the spotting scope on the Moon) to
    /// `to` (the Moon's centre found), the Moon's own motion between taken
    /// out. The encoder angles are the raw axes (an altitude reference set
    /// in between doesn't change them), so their difference is the tube's
    /// own move.
    public func spottingOffset(from a: Pointing, to b: Pointing) -> SpottingOffset {
        let (ma, mb) = (modelMoon(at: a.time), modelMoon(at: b.time))
        let dAz = wrap180(b.axesDeg[0] - a.axesDeg[0]) - wrap180(mb.az - ma.az)
        let dAlt = wrap180(b.axesDeg[1] - a.axesDeg[1]) - (mb.alt - ma.alt)
        let alt = Self.moonAxes(at: b.time, settings.site).alt
        return SpottingOffset(acrossArcmin: dAz * cos(alt * .pi / 180) * 60, upArcmin: dAlt * 60)
    }

    /// Moves by the spotting scope's offset from where the mount points now
    /// (the Moon in the spotting scope), then tracks the Moon.
    public func applySpottingOffset(_ o: SpottingOffset) async throws {
        if try mount.status().altitudeDeg == nil {
            try mount.setAltitudeReference(Self.moonAxes(at: clock(), settings.site).alt)
        }
        try await armForStep()
        let p = try await freshPosition()
        let alt = Self.moonAxes(at: clock(), settings.site).alt
        let m = MosaicPlanner.axes(for: o.sky, altitudeDeg: alt)
        let t = clock()
        try checkSun(from: p, to: [p[0] + m.azDeg, p[1] + m.altDeg], what: "the spotting scope's offset")
        // Riding on the Moon's motion during the move.
        for _ in 0..<2 {
            let (a, b) = (modelMoon(at: t), modelMoon(at: clock().addingTimeInterval(0.5)))
            let d = (wrap180(b.az - a.az), b.alt - a.alt)
            try await searchGoTo(az: p[0] + m.azDeg + d.0, alt: p[1] + m.altDeg + d.1)
        }
        endStep()
        let r = moonRate(at: clock())
        try mount.track(azDegS: r.az, altDegS: r.alt)
        onEvent(
            .message(
                String(
                    format: "Moved by the spotting scope's offset: %.1f′ across, %.1f′ up.", o.acrossArcmin,
                    o.upArcmin)))
    }
}

extension MosaicSession {
    /// The Moon in the camera's view now, by `found`'s test (a blurred one
    /// too), or nil: Find skips the search when it is.
    public func moonInView(found: @escaping @Sendable (Blob.Found?) -> Bool) async throws -> Blob.Found? {
        try camera.configure(exposureUs: settings.exposureUs, gain: settings.gain)
        try camera.start()
        defer { camera.stop() }
        _ = try await grabFrame()
        let b = Blob.find(try await grabFrame(), thresholdFraction: 0.3, minPeak: Blob.searchMinPeak)
        return found(b) ? b : nil
    }
}
