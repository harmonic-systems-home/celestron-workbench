// Does the field processing cost camera frames? The real camera streams as
// in a capture (each tile's video into memory, every frame's sharpness
// measured, the sharpest share written to a SER while the next "move"
// waits), first alone, then while the app's FieldProcessor stacks, stitches
// and finishes a run captured before, one of its tiles after each video,
// as it would the night's own. No mount is used: it can run indoors, with
// the camera's cap on.
//
//   swift run -c release MoonMosaicSoak <run folder> [--tools DIR] [--out DIR]
//       [--seconds 10] [--gap 6] [--alone 3] [--exposure-us 1500] [--gain 205]
//       [--no-camera]
//
// <run folder> is a Moon Mosaic run (its tile SERs and session.ndjson, in it
// or in captures/); it is only read. --tools holds cwb-moon-stack, -stitch
// and -finish (default: beside this program). Everything written goes in
// --out (default ./soak-<time>): the stacked tiles, the mosaic, soak.txt;
// the test's own videos are deleted once written.
//
// --no-camera puts a stand-in at 90 frames a second in the camera's place,
// to try the test itself on a Mac without one.
//
// A dark frame (cap on, or indoors at Moon settings) costs less to measure
// than the Moon does, so the sharpness is then measured on a Moon frame
// from the old run instead: the work per frame is the night's.
import Foundation
import MoonMosaicCore

var args = CommandLine.arguments.dropFirst()
var runArg: String?
var tools = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
var out: URL?
var seconds = 10.0
var gap = 6.0
var alone = 3
var exposureUs = 1500
var gain = 205
var standIn = false
while let a = args.popFirst() {
    switch a {
    case "--tools": tools = URL(fileURLWithPath: args.popFirst() ?? ".")
    case "--out": out = args.popFirst().map { URL(fileURLWithPath: $0) }
    case "--seconds": seconds = Double(args.popFirst() ?? "") ?? seconds
    case "--gap": gap = Double(args.popFirst() ?? "") ?? gap
    case "--alone": alone = Int(args.popFirst() ?? "") ?? alone
    case "--exposure-us": exposureUs = Int(args.popFirst() ?? "") ?? exposureUs
    case "--gain": gain = Int(args.popFirst() ?? "") ?? gain
    case "--no-camera": standIn = true
    default: runArg = a
    }
}
guard let runArg else {
    print("usage: MoonMosaicSoak <run folder> [--tools DIR] [--out DIR] [--seconds 10] [--gap 6] [--alone 3]")
    exit(2)
}

let fm = FileManager.default
var source = URL(fileURLWithPath: runArg)
if fm.fileExists(atPath: source.appendingPathComponent("captures/session.ndjson").path) {
    source = source.appendingPathComponent("captures")
}
guard let log = try? String(contentsOf: source.appendingPathComponent("session.ndjson"), encoding: .utf8) else {
    print("No session.ndjson in \(source.path).")
    exit(1)
}

/// The old run's tiles, in the order they were shot.
struct OldTile { let id: Int; let file: String; let frames: Int; let captured: Int }
var oldTiles: [OldTile] = []
/// The site (config/site.local.toml, found from the working directory up),
/// for the finished picture's turn; without it the turn may be off, which
/// doesn't matter here.
func readSite() -> Site? {
    var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    for _ in 0..<6 {
        if let text = try? String(contentsOf: dir.appendingPathComponent("config/site.local.toml"), encoding: .utf8) {
            func value(_ key: String) -> Double? {
                for line in text.split(separator: "\n") {
                    let p = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if p.count == 2, p[0] == key {
                        return Double(p[1].split(separator: "#")[0].trimmingCharacters(in: .whitespaces))
                    }
                }
                return nil
            }
            if let lat = value("latitude"), let lon = value("longitude") { return Site(latitudeDeg: lat, longitudeDeg: lon) }
        }
        dir = dir.deletingLastPathComponent()
    }
    return nil
}
let site = readSite() ?? Site(latitudeDeg: 0, longitudeDeg: 0)
for line in log.split(separator: "\n") {
    guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
    guard j["type"] as? String == "tile", j["state"] as? String == "done", let file = j["file"] as? String,
        let id = j["id"] as? Int, fm.fileExists(atPath: source.appendingPathComponent(file).path)
    else { continue }
    let frames = j["frames"] as? Int ?? 0
    oldTiles.removeAll { $0.id == id }
    oldTiles.append(OldTile(id: id, file: file, frames: frames, captured: j["captured"] as? Int ?? frames))
}
guard !oldTiles.isEmpty else {
    print("No captured tiles in \(source.path).")
    exit(1)
}

// The work folder: the old videos linked, not copied.
let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
    .replacingOccurrences(of: ":", with: "-")
let work = out ?? URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("soak-\(stamp)")
let videos = work.appendingPathComponent("test-videos")
try fm.createDirectory(at: videos, withIntermediateDirectories: true)
try? fm.removeItem(at: work.appendingPathComponent("session.ndjson"))
try fm.copyItem(at: source.appendingPathComponent("session.ndjson"), to: work.appendingPathComponent("session.ndjson"))
for t in oldTiles {
    let link = work.appendingPathComponent(t.file)
    try? fm.removeItem(at: link)
    try fm.createSymbolicLink(at: link, withDestinationURL: source.appendingPathComponent(t.file))
}

var report = ""
@MainActor func say(_ s: String) {
    print(s)
    fflush(stdout)
    report += s + "\n"
}

/// One Moon frame from the middle of an old video (8-bit SER).
func moonFrame(_ url: URL) -> Frame? {
    guard let h = try? FileHandle(forReadingFrom: url), let head = try? h.read(upToCount: 178), head.count == 178
    else { return nil }
    func int(_ at: Int) -> Int { head[at..<at + 4].withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) } }
    let (w, ht, n) = (int(26), int(30), int(38))
    guard int(34) == 8, n > 0 else { return nil }
    try? h.seek(toOffset: UInt64(178 + (n / 2) * w * ht))
    guard let d = try? h.read(upToCount: w * ht), d.count == w * ht else { return nil }
    return Frame(width: w, height: ht, pixels: [UInt8](d), time: Date())
}

/// In the camera's place (--no-camera): dark 1920×1080 frames at 90 a second.
final class StandIn: Camera, @unchecked Sendable {
    let info = CameraInfo(name: "camera stand-in", width: 1920, height: 1080, pixelSizeUm: 5.8, isColor: true, bayerPattern: 0)
    private var next = Date()
    func configure(exposureUs: Int, gain: Int) throws {}
    func start() throws { next = Date() }
    func frame(timeoutMs: Int) throws -> Frame? {
        next = max(next.addingTimeInterval(1 / 90), Date())
        Thread.sleep(until: next)
        return Frame(width: 1920, height: 1080, pixels: [UInt8](repeating: 8, count: 1920 * 1080), time: Date())
    }
    func stop() {}
}

let camera: any Camera
var sdk = "-"
do {
    if standIn {
        camera = StandIn()
    } else {
        let library = try ZWOLibrary()
        sdk = library.sdkVersion
        camera = try ZWOCamera(library: library)
    }
    try camera.configure(exposureUs: exposureUs, gain: gain)
} catch {
    print("The camera: \(error). (Is it plugged in, and Moon Mosaic quit or disconnected?)")
    exit(1)
}
let stand = oldTiles.lazy.compactMap { moonFrame(source.appendingPathComponent($0.file)) }.first
let host = ProcessInfo.processInfo
say("\(camera.info.name), \(exposureUs) µs, gain \(gain); \(Int(seconds)) s a tile, \(Int(gap)) s between")
say("\(host.activeProcessorCount) cores, \(host.physicalMemory >> 30) GB; ZWO library \(sdk)")
say("Old run: \(source.path) (\(oldTiles.count) tiles). Out: \(work.path)")

/// One tile's video, as MosaicSession.capture() records it.
struct Take: Sendable {
    let frames: Int
    let kept: Int
    let fps: Double
    let late: Int
    let worstMs: Double
    let dropped: Int?
    let standIn: Bool
}

final class Writes: @unchecked Sendable {
    var pending: Task<Void, Never>?
}
let writes = Writes()

@MainActor func record(_ n: Int) async throws -> Take {
    // The last video on disk first, as in a capture.
    await writes.pending?.value
    let (camera, stand, seconds) = (camera, stand, seconds)
    let (frames, times, darkCount, dropped) = try await Task.detached(priority: .userInitiated) {
        try camera.start()
        defer { camera.stop() }
        var frames: [(Frame, Double)] = []
        var times: [Double] = []
        var dark = 0
        var stack = QuickStack(keep: 8)
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            guard let f = try camera.frame(timeoutMs: 500) else { continue }
            times.append(f.time.timeIntervalSinceReferenceDate)
            var measure = f
            if let stand, f.pixels[f.pixels.count / 2] < 40, f.pixels[f.pixels.count / 3] < 40 {
                measure = stand
                dark += 1
            }
            let s = QuickStack.sharpness(measure)
            frames.append((f, s))
            stack.offer(measure, sharpness: s)
            await Task.yield()
        }
        return (frames, times, dark, (camera as? ZWOCamera)?.droppedFrames)
    }.value
    let keep = MosaicSession.sharpest(frames.map(\.1), fraction: 0.4).map { frames[$0].0 }
    let steps = zip(times.dropFirst(), times).map { $0 - $1 }.sorted()
    let median = steps.isEmpty ? 0 : steps[steps.count / 2]
    let info = camera.info
    let videos = videos
    let url = videos.appendingPathComponent(String(format: "tile-%02d.ser", n))
    writes.pending = Task.detached(priority: .utility) {
        do {
            let w = try SerWriter(
                url: url, width: info.width, height: info.height, colorID: SerWriter.colorID(for: info),
                instrument: info.name, telescope: "soak test", start: Date())
            for f in keep { try w.append(f) }
            try w.finish()
        } catch {
            print("Couldn't write \(url.lastPathComponent): \(error)")
        }
        try? FileManager.default.removeItem(at: url)
    }
    let span = (times.last ?? 0) - (times.first ?? 0)
    return Take(
        frames: frames.count, kept: keep.count, fps: span > 0 ? Double(frames.count - 1) / span : 0,
        late: steps.filter { $0 > 2 * median }.count, worstMs: (steps.last ?? 0) * 1000, dropped: dropped,
        standIn: darkCount > frames.count / 2)
}

func line(_ label: String, _ t: Take, _ extra: String = "") -> String {
    String(
        format: "%@  %4d frames  %5.1f fps  %3d late  worst %4.0f ms  dropped %@  saved %d%@%@", label, t.frames, t.fps,
        t.late, t.worstMs, t.dropped.map(String.init) ?? "?", t.kept, t.standIn ? "  (Moon stand-in measured)" : "",
        extra)
}

func clock() -> String { Date().formatted(date: .omitted, time: .standard) }

@MainActor
func main() async {
    var aloneTakes: [Take] = []
    var withTakes: [Take] = []
    do {
        say("\n\(clock())  The camera alone")
        for n in 0..<alone {
            let t = try await record(n)
            aloneTakes.append(t)
            say(line(String(format: "  video %2d", n), t))
            try await Task.sleep(for: .seconds(gap))
        }

        say("\n\(clock())  The camera while the old run is stacked")
        let processor = FieldProcessor(tools: tools, mode: .auto, say: { say("  app says: \($0)") })
        guard processor.available else {
            say("No cwb-moon-stack, -stitch and -finish in \(tools.path) (--tools).")
            exit(1)
        }
        if processor.waitsForCapture {
            say("  (This Mac has too little memory: the app would wait for the capture to end.)")
        }
        processor.captureStarts(in: work, site: site, tiles: oldTiles.count)
        for (n, old) in oldTiles.enumerated() {
            let busy = processor.shown.map { "\($0.phase)" } ?? "-"
            let t = try await record(alone + n)
            withTakes.append(t)
            say(line(String(format: "  video %2d", alone + n), t, "  (stacker: \(busy))"))
            // The old tile is "saved" now, as the night's own would be.
            processor.saved(
                old.id, video: work.appendingPathComponent(old.file), frames: old.frames, captured: old.captured,
                at: Date())
            try await Task.sleep(for: .seconds(gap))
        }
        await writes.pending?.value
        processor.captureEnds(in: work)
        say("\n\(clock())  Capture over; the rest of the stacking, the stitch and the finish")
        await processor.settle()
        // settle() returns between jobs only when the queue is empty.
        while processor.busy || processor.shown.map({ !$0.capturing && $0.phase != .done && !isFailed($0.phase) }) == true {
            try await Task.sleep(for: .seconds(1))
            await processor.settle()
        }
        if let r = processor.shown?.result {
            say(
                String(
                    format: "  mosaic %@: blur %.2f″, clear detail %.2f″, seams %.2f px, %d tiles placed by images",
                    r.picture.lastPathComponent, r.blurArcsec ?? .nan, r.clearArcsec ?? .nan, r.seamPixels ?? .nan,
                    r.tilesPlaced))
        } else {
            say("  no mosaic: \(processor.shown.map { "\($0.phase)" } ?? "nothing ran")")
        }
    } catch {
        say("Stopped: \(error)")
    }

    func sum(_ ts: [Take]) -> String {
        guard !ts.isEmpty else { return "none" }
        let frames = ts.map(\.frames)
        let d = ts.compactMap(\.dropped)
        return String(
            format: "%d videos, %d-%d frames (mean %.0f), %d late reads, worst %.0f ms, %@ dropped by the camera",
            ts.count, frames.min()!, frames.max()!, Double(frames.reduce(0, +)) / Double(ts.count),
            ts.map(\.late).reduce(0, +), ts.map(\.worstMs).max()!,
            d.count == ts.count ? String(d.reduce(0, +)) : "?")
    }
    say("\nAlone:           " + sum(aloneTakes))
    say("While stacking:  " + sum(withTakes))
    if let text = try? String(contentsOf: work.appendingPathComponent("field/processing.txt"), encoding: .utf8) {
        say("\nfield/processing.txt:\n" + text)
    }
    try? report.write(to: work.appendingPathComponent("soak.txt"), atomically: true, encoding: .utf8)
    try? fm.removeItem(at: videos)
    exit(0)
}

func isFailed(_ p: FieldProcessor.Phase) -> Bool {
    if case .failed = p { return true }
    return false
}

Task { await main() }
dispatchMain()
