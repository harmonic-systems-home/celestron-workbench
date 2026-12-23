import Foundation
import Testing

@testable import MoonMosaicCore

/// Stand-ins for the Rust programs: each notes its call; a video holding
/// "bad" fails, one holding "slow" takes a while.
private func standIns() throws -> (root: URL, tools: URL, run: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("field-\(UUID().uuidString)")
    let (tools, run) = (root.appendingPathComponent("tools"), root.appendingPathComponent("run"))
    for d in [tools, run] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    let calls = root.appendingPathComponent("calls.txt").path
    let scripts = [
        "stack": """
        echo "stack $(basename "$1") $4" >> "\(calls)"
        grep -q slow "$1" && exec sleep 20
        grep -q bad "$1" && { echo "broken video" >&2; exit 1; }
        cp "$1" "$2"; touch "$6"
        """,
        "stitch": """
        echo "stitch ${9:-}" >> "\(calls)"
        echo '{"blur_arcsec": 2.5, "tiles_placed_by_images": 2}' > "$5"; touch "$3"
        """,
        "finish": """
        echo finish >> "\(calls)"; touch "${1%.tif}.jpg"
        [ "$4" = --coverage ] && touch "$5"
        """,
    ]
    for (name, text) in scripts {
        let url = tools.appendingPathComponent("cwb-moon-\(name)")
        try Data("#!/bin/bash\n\(text)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    return (root, tools, run)
}

private func calls(_ root: URL) -> [String] {
    ((try? String(contentsOf: root.appendingPathComponent("calls.txt"), encoding: .utf8)) ?? "")
        .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
}

@MainActor private func save(_ id: Int, _ text: String, in run: URL, _ p: FieldProcessor) throws {
    let url = run.appendingPathComponent("tile-\(id).ser")
    try Data(text.utf8).write(to: url)
    p.saved(id, video: url, frames: 40, captured: 100, at: Date(timeIntervalSince1970: 1_800_000_000))
}

private let site = Site(latitudeDeg: 40, longitudeDeg: -100)

@MainActor @Test(.timeLimit(.minutes(1)))
func tilesAreStackedDuringTheCaptureAndStitchedAfterIt() async throws {
    let (root, tools, run) = try standIns()
    defer { try? FileManager.default.removeItem(at: root) }
    var results: [FieldProcessor.Run] = []
    let p = FieldProcessor(tools: tools, memory: 16 << 30, finished: { results.append($0) })
    p.captureStarts(in: run, site: site, tiles: 3)
    try save(0, "good", in: run, p)
    try save(1, "bad", in: run, p)
    await p.settle()
    // A quarter of the 100 recorded is 0.625 of the 40 saved.
    #expect(calls(root) == ["stack tile-0.ser 0.6250", "stack tile-1.ser 0.6250"])
    #expect(p.runs[0].stacked == [0] && p.runs[0].failed == [1] && p.runs[0].asked == 3)
    try save(2, "good", in: run, p)
    p.captureEnds(in: run)
    await p.settle()
    #expect(calls(root).suffix(2) == ["stitch 1", "finish"])
    #expect(results.count == 1 && results[0].phase == .done && results[0].result?.blurArcsec == 2.5)
    // Kept for placing the craters at home: the finished sky is black.
    #expect(FileManager.default.fileExists(atPath: run.appendingPathComponent("field/coverage.png").path))
    #expect(!p.busy)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func withLittleMemoryStackingWaitsForTheCapture() async throws {
    let (root, tools, run) = try standIns()
    defer { try? FileManager.default.removeItem(at: root) }
    let p = FieldProcessor(tools: tools, memory: 8 << 30)
    p.captureStarts(in: run, site: site, tiles: 1)
    try save(0, "good", in: run, p)
    await p.settle()
    #expect(calls(root).isEmpty && p.waitsForCapture && p.busy)
    p.captureEnds(in: run)
    await p.settle()
    #expect(calls(root).count == 3)
}

@MainActor private func saveShot(_ id: Int, _ name: String, _ text: String, in run: URL, _ p: FieldProcessor) throws {
    let url = run.appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
    p.saved(id, video: url, frames: 40, captured: 100, at: Date(timeIntervalSince1970: 1_800_000_000))
}

@MainActor @Test(.timeLimit(.minutes(1)))
func aTileShotAgainKeepsEveryShotsStack() async throws {
    let (root, tools, run) = try standIns()
    defer { try? FileManager.default.removeItem(at: root) }
    let p = FieldProcessor(tools: tools, memory: 16 << 30)
    p.captureStarts(in: run, site: site, tiles: 1)
    try saveShot(0, "tile-0.ser", "slow", in: run, p)
    while calls(root).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    // Shot again while the first is being stacked: that carries on.
    p.tileStarts(0, in: run)
    try saveShot(0, "tile-0-2.ser", "good", in: run, p)
    p.captureEnds(in: run)
    // Shot again after the mosaic was made: made again, every stack kept.
    await p.settle()
    #expect(p.runs[0].asked == 1 && p.runs[0].stacked == [0])
    p.captureStarts(in: run, site: site, tiles: 1)
    #expect(p.runs[0].asked == 2)
    p.tileStarts(0, in: run)
    p.tileStarts(0, in: run)  // a goto tried again: counted once
    #expect(p.runs[0].asked == 1)
    try saveShot(0, "tile-0-3.ser", "bad", in: run, p)
    p.captureEnds(in: run)
    await p.settle()
    let stacked = run.appendingPathComponent("field/stacked")
    let fm = FileManager.default
    #expect(fm.fileExists(atPath: stacked.appendingPathComponent("tile-0-2.tif").path))
    // A failed shot again doesn't leave the tile out: an earlier one stacked.
    #expect(p.runs[0].leftOut.isEmpty)
    #expect(calls(root).filter { $0 == "finish" }.count == 2 && p.runs[0].phase == .done)
    #expect(calls(root).filter { $0.hasPrefix("stitch") }.last == "stitch")
    // Each mosaic kept: the one before the redo isn't overwritten.
    let field = run.appendingPathComponent("field")
    for f in ["Moon_run.tif", "Moon_run.jpg", "stitch.json", "coverage.png", "Moon_run-2.tif", "Moon_run-2.jpg", "stitch-2.json", "coverage-2.png"] {
        #expect(fm.fileExists(atPath: field.appendingPathComponent(f).path), "\(f)")
    }
    #expect(p.runs[0].result?.picture.lastPathComponent == "Moon_run-2.jpg")
}

@MainActor @Test
func eachShotOfATileHasItsOwnVideo() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shots-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("field/stacked"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tile = Tile(id: 49, row: 6, column: 5, center: .init(x: 0, y: 0), pointing: .init(x: 0, y: 0))
    #expect(MosaicSession.videoName(for: tile, in: dir) == "tile-49-r06-c05.ser")
    try Data().write(to: dir.appendingPathComponent("tile-49-r06-c05.ser"))
    #expect(MosaicSession.videoName(for: tile, in: dir) == "tile-49-r06-c05-2.ser")
    // The second's video deleted for space, its stack kept: still taken.
    try Data().write(to: dir.appendingPathComponent("field/stacked/tile-49-r06-c05-2.tif"))
    #expect(MosaicSession.videoName(for: tile, in: dir) == "tile-49-r06-c05-3.ser")
}

@MainActor @Test(.timeLimit(.minutes(1)))
func deleteOnceStackedTakesEachVideoWhoseStackIsMade() async throws {
    let (root, tools, run) = try standIns()
    defer { try? FileManager.default.removeItem(at: root) }
    let p = FieldProcessor(tools: tools, memory: 16 << 30)
    p.keeping = .once
    p.captureStarts(in: run, site: site, tiles: 2)
    try save(0, "good", in: run, p)
    try save(1, "bad", in: run, p)
    await p.settle()
    let fm = FileManager.default
    #expect(FieldProcessor.keeping(of: run) == .once)
    #expect(!fm.fileExists(atPath: run.appendingPathComponent("tile-0.ser").path))
    #expect(fm.fileExists(atPath: run.appendingPathComponent("field/stacked/tile-0.tif").path))
    // Not stacked: kept.
    #expect(fm.fileExists(atPath: run.appendingPathComponent("tile-1.ser").path))
    p.captureEnds(in: run)
    await p.settle()
    #expect(p.runs[0].phase == .done)
}

@MainActor @Test(.timeLimit(.minutes(1)))
func whenSpaceRunsShortOnlyRunsMarkedSoLoseVideosUnlessKeptRunsToo() async throws {
    let (root, tools, _) = try standIns()
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let (a, b, c) = (root.appendingPathComponent("a"), root.appendingPathComponent("b"), root.appendingPathComponent("c"))
    for d in [a, b, c] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    var free: Int64 = 1_000
    let p = FieldProcessor(tools: tools, memory: 16 << 30)
    p.freeSpace = { _ in free }
    p.reserve = 100
    // A 482 run kept, then two runs that may lose theirs.
    for (folder, k) in [(a, FieldProcessor.VideoKeeping.keep), (b, .whenShort)] {
        p.keeping = k
        p.captureStarts(in: folder, site: site, tiles: 2)
        try save(0, "good", in: folder, p)
        try save(1, "good", in: folder, p)
        p.captureEnds(in: folder)
        await p.settle()
    }
    let videos = { (f: URL) in
        ((try? fm.contentsOfDirectory(atPath: f.path)) ?? []).filter { $0.hasSuffix(".ser") }.sorted()
    }
    // Room enough: nothing goes.
    p.captureStarts(in: c, site: site, tiles: 2)
    p.tileStarts(0, in: c)
    #expect(videos(a).count == 2 && videos(b).count == 2)
    // Short by one video's worth (4 bytes each): b's oldest goes.
    let old = Date().addingTimeInterval(-60)
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: b.appendingPathComponent("tile-1.ser").path)
    free = 97
    p.tileStarts(1, in: c)
    #expect(videos(b) == ["tile-0.ser"] && videos(a).count == 2)
    // Very short: the rest of b, never a.
    free = 0
    p.tileStarts(0, in: c)
    #expect(videos(b).isEmpty && videos(a).count == 2)
    #expect(p.deletableBytes(beside: c) == 0)
    // Kept runs too: now a's go.
    p.keeping = .whenShortAll
    #expect(p.deletableBytes(beside: c) == 8)
    p.tileStarts(0, in: c)
    #expect(videos(a).isEmpty)
    // The stacks stay, and each deletion is noted.
    #expect(fm.fileExists(atPath: a.appendingPathComponent("field/stacked/tile-0.tif").path))
    let notes = try String(contentsOf: b.appendingPathComponent("field/processing.txt"), encoding: .utf8)
    #expect(notes.contains("tile-1.ser: video deleted for space"))
}

@MainActor @Test(.timeLimit(.minutes(1)))
func aVideoNewerThanItsStackIsNeverDeleted() async throws {
    let (root, tools, run) = try standIns()
    defer { try? FileManager.default.removeItem(at: root) }
    let p = FieldProcessor(tools: tools, memory: 16 << 30)
    p.keeping = .whenShort
    p.captureStarts(in: run, site: site, tiles: 1)
    try save(0, "good", in: run, p)
    p.captureEnds(in: run)
    await p.settle()
    // Shot again, the new video not yet stacked: its old stack doesn't count.
    let tif = run.appendingPathComponent("field/stacked/tile-0.tif")
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: tif.path)
    #expect(!FieldProcessor.stackIsOf(run.appendingPathComponent("tile-0.ser")))
    #expect(p.deletableBytes(beside: run) == 0)
}

/// The real programs on a copy of a real run, when asked for:
/// MOON_RUN=<folder with session.ndjson and the videos> MOON_TOOLS=<folder>.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MOON_RUN"] != nil))
func aRealRunIsProcessed() async throws {
    let env = ProcessInfo.processInfo.environment
    let run = URL(fileURLWithPath: env["MOON_RUN"]!)
    let p = FieldProcessor(tools: URL(fileURLWithPath: env["MOON_TOOLS"]!), memory: 16 << 30, say: { print($0) })
    let videos = try FileManager.default.contentsOfDirectory(atPath: run.path).filter { $0.hasSuffix(".ser") }.sorted()
    p.captureStarts(in: run, site: site, tiles: videos.count)
    for v in videos {
        p.saved(
            Int(v.dropFirst(5).prefix(2))!, video: run.appendingPathComponent(v), frames: 365, captured: 912,
            at: Date(timeIntervalSince1970: 1_797_665_200))
    }
    p.captureEnds(in: run)
    await p.settle()
    print(p.runs[0].phase, p.runs[0].result as Any)
    #expect(p.runs[0].phase == .done)
}
