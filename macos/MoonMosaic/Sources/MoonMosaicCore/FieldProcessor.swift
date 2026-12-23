import Foundation
import Observation

/// Stacks each tile as soon as its video is on disk, then stitches and
/// finishes the mosaic once the capture ends (ADR 0028). The work is done by
/// the Rust stacker, stitcher and finisher as separate programs at low
/// priority: the camera comes first, and one that fails can't take the
/// capture down with it. Everything goes into `field/` in the run's folder;
/// the videos are only read.
@MainActor
@Observable
public final class FieldProcessor {
    /// When to stack: beside the capture where the Mac has the memory for
    /// it, always after the capture, or never.
    public enum Mode: String, Sendable { case auto, after, off }

    /// What becomes of a tile's video once its stack is on disk. Each run is
    /// marked with the choice in force when it starts (`field/videos.txt`);
    /// runs from before this have no mark and are never touched.
    public enum VideoKeeping: String, Sendable, CaseIterable {
        /// Kept, unless a later run is set to `.whenShortAll`.
        case keep
        /// Deleted, oldest first, when the space for the next tiles runs
        /// short: only from runs marked so (or `.once`).
        case whenShort
        /// The same, and once those are gone from runs marked `.keep` too.
        case whenShortAll
        /// Deleted as soon as it is stacked.
        case once
    }

    /// How one run's processing stands.
    public enum Phase: Equatable, Sendable {
        case waiting, stacking(tile: Int), stitching, finishing, done
        case failed(String)
    }

    /// What the finished mosaic measures.
    public struct Result: Equatable, Sendable {
        public let picture: URL
        /// How far a point spreads, and the finest detail clear of noise.
        public let blurArcsec: Double?
        public let clearArcsec: Double?
        /// How far apart the overlaps are at the seams (median).
        public let seamPixels: Double?
        public let tilesPlaced: Int
        public let leftOut: [Int]
    }

    struct Video { let id: Int; let url: URL; let share: Double }

    public struct Run: Sendable {
        public let folder: URL
        let site: Site
        /// Tiles the capture set out to shoot.
        public internal(set) var asked: Int
        var pending: [Video] = []
        /// Tiles with a shot stacked, and with a shot that couldn't be (a
        /// tile shot again can be both: every shot is kept, 2026-12-22).
        public internal(set) var stacked: Set<Int> = []
        public internal(set) var failed: Set<Int> = []
        /// Tiles shot again in this capture, counted once.
        var again: Set<Int> = []
        /// The first and last video's time (the session's clock).
        var first: Date?
        var last: Date?
        public internal(set) var capturing = true
        var built = false
        public internal(set) var phase = Phase.waiting
        public internal(set) var result: Result?

        /// Tiles seen so far: no fewer than this will be stacked.
        public var known: Int { stacked.union(failed).union(pending.map(\.id)).count }
        /// Tiles no shot of which could be stacked: left out of the stitch.
        public var leftOut: [Int] { failed.subtracting(stacked).sorted() }
        var out: URL { folder.appendingPathComponent("field") }
    }

    public private(set) var runs: [Run] = []
    public var mode: Mode { didSet { pump() } }
    /// The choice for runs started from now on, and how far deleting reaches.
    public var keeping: VideoKeeping = .keep
    /// Free space to keep, for the videos not yet stacked (set at Start).
    public var reserve: Int64 = 0
    /// Free bytes where a folder lives (a stand-in in tests).
    public var freeSpace: (URL) -> Int64? = { url in
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
    }
    /// Said once a capture: videos are being deleted, or none can be.
    private var saidReaping = false
    private var saidStuck = false
    /// The run on screen: the one being worked on, else the newest.
    public var shown: Run? { runs.first { !$0.built || $0.capturing } ?? runs.last }
    /// There is work left that needs no capture to go on.
    public var busy: Bool { worker != nil || runs.contains { !$0.pending.isEmpty } }
    /// Stacking waits for the capture to end on this Mac (too little memory).
    public var waitsForCapture: Bool { mode == .after || memory < Self.memoryNeeded }

    /// A capture holds up to about 2.7 GB of video and the stacker 2.8 GB
    /// more: beside each other they need a 16 GB Mac.
    static let memoryNeeded: UInt64 = 15_000_000_000

    private let tools: URL?
    private let memory: UInt64
    private let say: @MainActor (String) -> Void
    private let finished: @MainActor (Run) -> Void
    private var worker: Task<Void, Never>?
    private var current: (folder: URL, id: Int?, process: Process)?
    /// The running program was stopped on purpose.
    private var cancelled = false

    /// `tools` holds cwb-moon-stack, cwb-moon-stitch and cwb-moon-finish.
    public init(
        tools: URL?, mode: Mode = .auto, memory: UInt64 = ProcessInfo.processInfo.physicalMemory,
        say: @escaping @MainActor (String) -> Void = { _ in },
        finished: @escaping @MainActor (Run) -> Void = { _ in }
    ) {
        let there = ["stack", "stitch", "finish"].allSatisfy { name in
            tools.map { FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("cwb-moon-\(name)").path) }
                ?? false
        }
        self.tools = there ? tools : nil
        self.mode = mode
        self.memory = memory
        self.say = say
        self.finished = finished
    }

    public var available: Bool { tools != nil }

    // MARK: What the capture tells it

    /// A capture (or a redo into the same folder) starts.
    public func captureStarts(in folder: URL, site: Site, tiles: Int) {
        guard available, mode != .off else { return }
        if let k = index(folder) {
            runs[k].capturing = true
            runs[k].asked = runs[k].known + tiles
            runs[k].again = []
        } else {
            runs.append(Run(folder: folder, site: site, asked: tiles))
        }
        let out = folder.appendingPathComponent("field")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try? Data((keeping.rawValue + "\n").utf8).write(to: out.appendingPathComponent("videos.txt"))
        (saidReaping, saidStuck) = (false, false)
    }

    /// A tile is about to be shot (again). A shot again has a video of its
    /// own (MosaicSession.videoName), so the earlier shots and their stacks
    /// stay: the stitcher chooses between them.
    public func tileStarts(_ id: Int, in folder: URL) {
        guard let k = index(folder) else { return }
        let r = runs[k]
        if r.stacked.contains(id) || r.failed.contains(id) || r.pending.contains(where: { $0.id == id }),
            !r.again.contains(id)
        {
            // Counted already, and again at the capture's start.
            runs[k].again.insert(id)
            runs[k].asked -= 1
        }
        reap(beside: folder)
    }

    /// A tile's video is on disk. `at` is the session's time.
    public func saved(_ id: Int, video: URL, frames: Int, captured: Int, at time: Date) {
        guard let k = index(video.deletingLastPathComponent()) else { return }
        // The sharpest quarter of all that were recorded, of which only the
        // sharper part was saved.
        let share = min(1, 0.25 * Double(max(captured, frames)) / Double(max(frames, 1)))
        runs[k].pending.append(Video(id: id, url: video, share: share))
        runs[k].first = runs[k].first ?? time
        runs[k].last = time
        runs[k].built = false
        pump()
    }

    /// The capture is over, finished or not: the rest needs no scope.
    public func captureEnds(in folder: URL) {
        guard let k = index(folder) else { return }
        runs[k].capturing = false
        runs[k].asked = runs[k].known
        pump()
    }

    /// Ends the running program (the app is quitting).
    public func stop() {
        cancelled = true
        worker?.cancel()
        current?.process.terminate()
    }

    /// Waits until nothing more can be done for now.
    public func settle() async {
        while let w = worker { await w.value }
    }

    // MARK: The work, one program at a time

    private enum Job { case stack(URL, Video), build(URL) }

    private func index(_ folder: URL) -> Int? {
        runs.firstIndex { $0.folder.standardizedFileURL.path == folder.standardizedFileURL.path }
    }

    private var mayWork: Bool {
        guard runs.contains(where: \.capturing) else { return true }
        // A hot laptop slows down, the capture with it: leave it to cool.
        return !waitsForCapture && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    private func next() -> Job? {
        guard mayWork else { return nil }
        for r in runs {
            if let v = r.pending.first {
                return .stack(r.folder, v)
            } else if !r.capturing, !r.built, !r.stacked.isEmpty {
                return .build(r.folder)
            }
        }
        return nil
    }

    private func pump() {
        guard worker == nil, available else { return }
        worker = Task {
            while !Task.isCancelled, let job = next() {
                switch job {
                case .stack(let folder, let video): await stack(video, of: folder)
                case .build(let folder): await build(folder)
                }
            }
            worker = nil
        }
    }

    private func stack(_ v: Video, of folder: URL) async {
        guard let k = index(folder) else { return }
        runs[k].phase = .stacking(tile: v.id)
        let beside = runs.contains(where: \.capturing)
        let tiles = runs[k].out.appendingPathComponent("stacked")
        try? FileManager.default.createDirectory(at: tiles, withIntermediateDirectories: true)
        let out = tiles.appendingPathComponent(v.url.deletingPathExtension().lastPathComponent + ".tif")
        let detail = out.deletingPathExtension().appendingPathExtension("json")
        let began = Date()
        let r = await run(
            "stack",
            [v.url.path, out.path, "--share", String(format: "%.4f", v.share), "--detail", detail.path],
            folder: folder, tile: v.id)
        guard let k = index(folder) else { return }
        // Stopped (the app is quitting): its stack is unfinished.
        let wanted = !r.cancelled && runs[k].pending.contains { $0.url == v.url }
        guard wanted else {
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: detail)
            return
        }
        runs[k].pending.removeAll { $0.url == v.url }
        runs[k].phase = .waiting
        if r.ok {
            runs[k].stacked.insert(v.id)
            if Self.keeping(of: folder) == .once, Self.stackIsOf(v.url) {
                try? FileManager.default.removeItem(at: v.url)
                note("tile \(v.id): video deleted once stacked", in: folder)
            }
            reap(beside: folder)
        } else {
            runs[k].failed.insert(v.id)
            try? FileManager.default.removeItem(at: out)
            say("Tile \(v.id) couldn't be stacked (\(r.text)); its video is safe.")
        }
        note(
            String(
                format: "tile %d: %.1f s, %@, %@: %@", v.id, Date().timeIntervalSince(began),
                beside ? "beside the capture" : "after the capture", Self.heat, r.text), in: folder)
    }

    private func build(_ folder: URL) async {
        guard let k = index(folder) else { return }
        // Marked first: a tile saved meanwhile asks for another.
        runs[k].built = true
        runs[k].phase = .stitching
        // Each mosaic of the run kept under its own name, as each shot of a
        // tile is: Moon_<run>.tif, then Moon_<run>-2.tif after a redo, with
        // stitch-2.json and so on (2026-12-22: the mosaic made before a
        // redo was overwritten by the one after it).
        let out = runs[k].out
        let v = Self.nextVersion(in: out, run: folder.lastPathComponent)
        let tag = v == 1 ? "" : "-\(v)"
        let name = "Moon_\(folder.lastPathComponent)\(tag)"
        let mosaic = out.appendingPathComponent(name + ".tif")
        let report = out.appendingPathComponent("stitch\(tag).json")
        let leftOut = runs[k].leftOut
        let began = Date()
        var args = [
            folder.appendingPathComponent("session.ndjson").path, out.appendingPathComponent("stacked").path,
            mosaic.path, "--report", report.path, "--placement", out.appendingPathComponent("placement\(tag).csv").path,
        ]
        if !leftOut.isEmpty { args += ["--leave-out", leftOut.map(String.init).joined(separator: ",")] }
        let stitched = await run("stitch", args, folder: folder, tile: nil)
        note("stitch: " + stitched.text, in: folder)
        guard stitched.ok else { return fail(folder, "The stitch failed", stitched) }

        guard let k = index(folder) else { return }
        runs[k].phase = .finishing
        // The coverage too: the finished TIFF's sky is black, and without it
        // the Moon's edge can't be told from where no tile reached (2026-12-21).
        args = [
            mosaic.path, "--record", out.appendingPathComponent("finish\(tag).json").path,
            "--coverage", out.appendingPathComponent("coverage\(tag).png").path,
        ]
        if let a = runs[k].first, let b = runs[k].last {
            let sky = Ephemeris.phase(at: a.addingTimeInterval(b.timeIntervalSince(a) / 2), from: runs[k].site)
            args += [
                "--bright-limb", String(format: "%.3f", sky.brightLimbFromZenithDeg), "--phase-angle",
                String(format: "%.3f", sky.phaseAngleDeg),
            ]
        }
        let done = await run("finish", args, folder: folder, tile: nil)
        note("finish: " + done.text, in: folder)
        guard done.ok else { return fail(folder, "Finishing the picture failed", done) }
        note(String(format: "stitched and finished in %.1f s", Date().timeIntervalSince(began)), in: folder)

        guard let k = index(folder) else { return }
        let j = (try? JSONSerialization.jsonObject(with: Data(contentsOf: report))) as? [String: Any] ?? [:]
        runs[k].result = Result(
            picture: out.appendingPathComponent(name + ".jpg"), blurArcsec: j["blur_arcsec"] as? Double,
            clearArcsec: j["clear_detail_arcsec"] as? Double, seamPixels: j["seam_off_median_px"] as? Double,
            tilesPlaced: j["tiles_placed_by_images"] as? Int ?? 0, leftOut: leftOut)
        runs[k].phase = .done
        finished(runs[k])
    }

    private func fail(_ folder: URL, _ what: String, _ r: Outcome) {
        guard !r.cancelled, let k = index(folder) else { return }
        // Another tile on its way: the next try may do.
        guard runs[k].built else { return }
        runs[k].phase = .failed(what)
        say("\(what) (\(r.text)). The tiles are safe.")
    }

    /// The first mosaic number not yet used in `out` (1: no suffix).
    static func nextVersion(in out: URL, run: String) -> Int {
        let fm = FileManager.default
        for v in 1... {
            let tag = v == 1 ? "" : "-\(v)"
            let names = ["Moon_\(run)\(tag).tif", "Moon_\(run)\(tag).jpg", "stitch\(tag).json"]
            if !names.contains(where: { fm.fileExists(atPath: out.appendingPathComponent($0).path) }) { return v }
        }
        return 1
    }

    // MARK: Deleting stacked videos

    /// The choice a run was started with (nil: from before there was one).
    static func keeping(of folder: URL) -> VideoKeeping? {
        let url = folder.appendingPathComponent("field/videos.txt")
        return (try? String(contentsOf: url, encoding: .utf8)).flatMap {
            VideoKeeping(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// The video's stack is on disk, made after the video was saved (a tile
    /// shot again has a newer video than its old stack).
    static func stackIsOf(_ video: URL) -> Bool {
        let stem = video.deletingPathExtension().lastPathComponent
        let tiles = video.deletingLastPathComponent().appendingPathComponent("field/stacked")
        let tif = tiles.appendingPathComponent(stem + ".tif")
        let json = tiles.appendingPathComponent(stem + ".json")
        let fm = FileManager.default
        guard let t = try? fm.attributesOfItem(atPath: tif.path), fm.fileExists(atPath: json.path),
            let v = try? fm.attributesOfItem(atPath: video.path),
            (t[.size] as? Int64 ?? 0) > 0,
            let tm = t[.modificationDate] as? Date, let vm = v[.modificationDate] as? Date
        else { return false }
        return tm >= vm
    }

    /// Videos that may go, in the order they go: the stacked videos of the
    /// runs beside `folder` marked to let them go, oldest first; with `all`,
    /// then those of runs marked `.keep`.
    func deletable(beside folder: URL, all: Bool) -> [(url: URL, bytes: Int64)] {
        let fm = FileManager.default
        let root = folder.deletingLastPathComponent()
        let busy = Set(runs.flatMap { $0.pending.map(\.url.standardizedFileURL.path) })
        var first: [(URL, Int64, Date)] = [], then: [(URL, Int64, Date)] = []
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let k = Self.keeping(of: dir) else { continue }
            let lets = k != .keep
            guard lets || all else { continue }
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                guard f.lastPathComponent.hasPrefix("tile-"), f.pathExtension == "ser",
                    !busy.contains(f.standardizedFileURL.path), Self.stackIsOf(f),
                    let a = try? fm.attributesOfItem(atPath: f.path)
                else { continue }
                let item = (f, a[.size] as? Int64 ?? 0, a[.modificationDate] as? Date ?? .distantPast)
                if lets { first.append(item) } else { then.append(item) }
            }
        }
        return (first.sorted { $0.2 < $1.2 } + then.sorted { $0.2 < $1.2 }).map { ($0.0, $0.1) }
    }

    /// Stacked videos that could go now, in bytes (for the disk check at Start).
    public func deletableBytes(beside folder: URL) -> Int64 {
        guard keeping != .keep else { return 0 }
        return deletable(beside: folder, all: keeping == .whenShortAll).reduce(0) { $0 + $1.bytes }
    }

    /// Deletes stacked videos, oldest first, until `reserve` is free.
    func reap(beside folder: URL) {
        guard keeping != .keep, reserve > 0, var free = freeSpace(folder), free < reserve else { return }
        var gone: [String: Int] = [:]
        for v in deletable(beside: folder, all: keeping == .whenShortAll) where free < reserve {
            guard (try? FileManager.default.removeItem(at: v.url)) != nil else { continue }
            free += v.bytes
            let run = v.url.deletingLastPathComponent()
            note("\(v.url.lastPathComponent): video deleted for space (stacked)", in: run)
            gone[run.lastPathComponent, default: 0] += 1
        }
        if !gone.isEmpty, !saidReaping {
            saidReaping = true
            say("Disk space short: deleting stacked videos, oldest first ("
                + gone.sorted { $0.key < $1.key }.map { "\($0.value) from \($0.key)" }.joined(separator: ", ") + ").")
        } else if gone.isEmpty, free < reserve, !saidStuck, runs.contains(where: \.capturing) {
            saidStuck = true
            say(String(format: "Disk space short (%.1f GB free), and no stacked video can go yet.", Double(free) / 1e9))
        }
    }

    // MARK: Programs

    struct Outcome: Sendable { let ok: Bool; let cancelled: Bool; let text: String }

    private func run(_ tool: String, _ args: [String], folder: URL, tile: Int?) async -> Outcome {
        guard let tools else { return Outcome(ok: false, cancelled: false, text: "not in this build") }
        let p = Process()
        p.executableURL = tools.appendingPathComponent("cwb-moon-\(tool)")
        p.arguments = args
        // Utility, not background: macOS all but stops background work.
        p.qualityOfService = .utility
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        cancelled = false
        do { try p.run() } catch {
            return Outcome(ok: false, cancelled: false, text: error.localizedDescription)
        }
        current = (folder, tile, p)
        let handle = pipe.fileHandleForReading
        let text: String = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .utility).async {
                let d = handle.readDataToEndOfFile()
                c.resume(returning: String(decoding: d, as: UTF8.self))
            }
        }
        p.waitUntilExit()
        current = nil
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return Outcome(ok: p.terminationStatus == 0 && !cancelled, cancelled: cancelled, text: lines.joined(separator: " "))
    }

    /// The run's own account of the work, for timing it afterwards.
    private func note(_ line: String, in folder: URL) {
        let url = folder.appendingPathComponent("field/processing.txt")
        var text = ""
        if !FileManager.default.fileExists(atPath: url.path) {
            let i = ProcessInfo.processInfo
            text = "\(i.activeProcessorCount) cores, \(i.physicalMemory >> 30) GB\n"
        }
        text += "\(Date().formatted(date: .omitted, time: .standard))  \(line)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(text.utf8))
            try? h.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }

    private static var heat: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "cool"
        case .fair: "warm"
        case .serious: "hot"
        default: "very hot"
        }
    }
}
