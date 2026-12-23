// Rebuilds a run's field preview from its saved tiles, as the app makes it
// at the end of a capture, with and without the light registration, and
// writes both beside each other:
//
//   swift run -c release MoonMosaicReplay <run folder>... [--out DIR] [--frames N]
//
// The plan comes from the session log's first line; each tile's quick stack
// from up to N frames (default 60) spread through its SER. Prints what the
// app would say: how the tiles lined up, and any sunlit Moon left uncovered.
import CoreGraphics
import Foundation
import ImageIO
import MoonMosaicCore

var runs: [URL] = []
var out: URL?
var maxFrames = 60
var useEphemeris = true
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    switch a {
    case "--out": out = args.popFirst().map { URL(fileURLWithPath: $0) }
    case "--frames": maxFrames = Int(args.popFirst() ?? "") ?? maxFrames
    case "--no-ephemeris": useEphemeris = false
    default: runs.append(URL(fileURLWithPath: a))
    }
}
guard !runs.isEmpty else {
    print("usage: MoonMosaicReplay <run folder>... [--out DIR] [--frames N]")
    exit(2)
}

struct Fail: Error, CustomStringConvertible { let description: String }

func capturesFolder(_ run: URL) -> URL {
    let c = run.appendingPathComponent("captures")
    return FileManager.default.fileExists(atPath: c.appendingPathComponent("session.ndjson").path) ? c : run
}

/// The site (config/site.local.toml, found from the working directory up),
/// for the ephemeris's sunlit outline.
func readSite() -> Site? {
    var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    for _ in 0..<6 {
        let f = dir.appendingPathComponent("config/site.local.toml")
        if let text = try? String(contentsOf: f, encoding: .utf8) {
            func value(_ key: String) -> Double? {
                for line in text.split(separator: "\n") {
                    let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if parts.count == 2, parts[0] == key { return Double(parts[1].split(separator: "#")[0].trimmingCharacters(in: .whitespaces)) }
                }
                return nil
            }
            if let lat = value("latitude"), let lon = value("longitude") { return Site(latitudeDeg: lat, longitudeDeg: lon) }
        }
        dir = dir.deletingLastPathComponent()
    }
    return nil
}

/// Toward the Sun in the plan's frame, as the app works it out.
func sunInPlan(_ folder: URL, at date: Date, site: Site) -> (x: Double, y: Double, z: Double)? {
    guard let text = try? String(contentsOf: folder.appendingPathComponent("session.ndjson"), encoding: .utf8),
        let line = text.split(separator: "\n").first,
        let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
        let c = j["calibration"] as? [String: Any]
    else { return nil }
    func num(_ k: String) -> Double { (c[k] as? NSNumber)?.doubleValue ?? 0 }
    let cal = CameraCalibration(a: num("a"), b: num("b"), c: num("c"), d: num("d"))
    return MosaicSession.sunInPlan(phase: Ephemeris.phase(at: date, from: site), calibration: cal)
}

/// When a SER was started (its header's UTC time).
func serStart(_ url: URL) -> Date? {
    guard let h = try? FileHandle(forReadingFrom: url), let head = try? h.read(upToCount: 178), head.count == 178 else { return nil }
    let ticks = head.subdata(in: 170..<178).withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
    guard ticks > 0 else { return nil }
    // .NET ticks (100 ns) from 0001-01-01; 621355968000000000 at 1970.
    return Date(timeIntervalSince1970: Double(ticks - 621_355_968_000_000_000) / 1e7)
}

func readPlan(_ folder: URL) throws -> MosaicPlan {
    let text = try String(contentsOf: folder.appendingPathComponent("session.ndjson"), encoding: .utf8)
    guard let line = text.split(separator: "\n").first,
        let j = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
        let tiles = j["tiles"] as? [[String: Any]]
    else { throw Fail(description: "no plan in the session log") }
    func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
    let ts = tiles.map { t -> Tile in
        let c = t["center"] as? [String: Any] ?? [:]
        let p = t["pointing"] as? [String: Any] ?? [:]
        return Tile(
            id: Int(num(t["id"])), row: Int(num(t["row"])), column: Int(num(t["column"])),
            center: PixelOffset(x: num(c["x"]), y: num(c["y"])), pointing: SkyOffset(x: num(p["x"]), y: num(p["y"])),
            lit: (t["lit"] as? Bool) ?? true)
    }
    return MosaicPlan(
        tiles: ts, overlap: num(j["overlap"]), moonRadiusPixels: num(j["moonRadiusPixels"]),
        frameWidth: Int(num(j["frameWidth"])), frameHeight: Int(num(j["frameHeight"])))
}

/// Up to `n` frames spread through an 8-bit SER.
func readSER(_ url: URL, frames n: Int) throws -> [Frame] {
    let h = try FileHandle(forReadingFrom: url)
    defer { try? h.close() }
    let head = try h.read(upToCount: 178) ?? Data()
    guard head.count == 178 else { throw Fail(description: "\(url.lastPathComponent): short header") }
    func i32(_ o: Int) -> Int { Int(head.subdata(in: o..<(o + 4)).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }) }
    let (w, ht, depth, count) = (i32(26), i32(30), i32(34), i32(38))
    guard depth == 8, w > 0, ht > 0 else { throw Fail(description: "\(url.lastPathComponent): not 8-bit") }
    let size = w * ht
    let total = count > 0 ? count : Int((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0) - 178) / size
    let pick = Set((0..<min(n, total)).map { $0 * total / max(1, min(n, total)) })
    var out: [Frame] = []
    for i in pick.sorted() {
        try h.seek(toOffset: UInt64(178 + i * size))
        guard let d = try h.read(upToCount: size), d.count == size else { break }
        out.append(Frame(width: w, height: ht, pixels: [UInt8](d), time: Date()))
    }
    return out
}

func writePNG(_ rgb: [UInt8], _ w: Int, _ h: Int, _ url: URL) throws {
    guard let provider = CGDataProvider(data: Data(rgb) as CFData),
        let img = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: 3 * w,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent),
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
    else { throw Fail(description: "couldn't write \(url.path)") }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw Fail(description: "couldn't write \(url.path)") }
}

/// Grey preview, gaps red, the fitted limb green.
func rgb(_ p: MosaicPreview) -> [UInt8] {
    var o = [UInt8](repeating: 0, count: p.width * p.height * 3)
    for i in 0..<(p.width * p.height) {
        let v = UInt8(max(0, min(255, p.pixels[i] * 255)))
        (o[3 * i], o[3 * i + 1], o[3 * i + 2]) = (v, v, v)
        if p.coverage?.mask[i] == true { (o[3 * i], o[3 * i + 1], o[3 * i + 2]) = (220, 30, 30) }
    }
    if let c = p.coverage {
        for t in stride(from: 0.0, to: 2 * .pi, by: 1 / c.radius) {
            let x = Int((c.centreX + c.radius * cos(t)).rounded()), y = Int((c.centreY + c.radius * sin(t)).rounded())
            guard x >= 0, y >= 0, x < p.width, y < p.height else { continue }
            let i = y * p.width + x
            (o[3 * i], o[3 * i + 1], o[3 * i + 2]) = (40, 200, 60)
        }
    }
    return o
}

for run in runs {
    let name = run.lastPathComponent
    do {
        let folder = capturesFolder(run)
        let plan = try readPlan(folder)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
            $0.hasPrefix("tile-") && $0.hasSuffix(".ser")
        }
        var stacks: [Int: QuickStack] = [:]
        var states: [Int: TileState] = [:]
        let t0 = Date()
        for f in files.sorted() {  // a shot again (…-2.ser) after the first
            guard let id = Int(f.dropFirst(5).prefix(2)) else { continue }
            var s = QuickStack(keep: 8)
            for frame in try readSER(folder.appendingPathComponent(f), frames: maxFrames) { s.offer(frame) }
            stacks[id] = s
            states[id] = .done(file: f, frames: maxFrames, sharpness: s.bestSharpness)
        }
        let t1 = Date()
        let start = files.sorted().first.flatMap { serStart(folder.appendingPathComponent($0)) }
        let outline = useEphemeris ? start.flatMap { d in readSite().flatMap { sunInPlan(folder, at: d, site: $0) } } : nil
        let planned = MosaicPreview.make(plan: plan, stacks: stacks, states: states, register: false)
        let reg = MosaicPreview.make(plan: plan, stacks: stacks, states: states, sun: outline)
        let t2 = Date()
        let dir = out ?? run.appendingPathComponent("processing")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Side by side: as planned (left), lined up (right).
        let (w, h) = (planned.width + reg.width + 10, max(planned.height, reg.height))
        var both = [UInt8](repeating: 40, count: w * h * 3)
        for (img, x0) in [(rgb(planned), 0), (rgb(reg), planned.width + 10)] {
            let pw = x0 == 0 ? planned.width : reg.width
            let ph = x0 == 0 ? planned.height : reg.height
            for y in 0..<ph {
                for x in 0..<pw {
                    for c in 0..<3 { both[3 * (y * w + x0 + x) + c] = img[3 * (y * pw + x) + c] }
                }
            }
        }
        let png = dir.appendingPathComponent("\(name) preview replay.png")
        try writePNG(both, w, h, png)
        let r = reg.registration!
        let used = r.links.filter(\.used)
        let mags = r.offsets.filter { stacks[$0.key] != nil }.map { hypot($0.value.dx, $0.value.dy) }.sorted()
        print("\(name): \(stacks.count) tiles, \(used.count) of \(r.links.count) links used, \(r.placed.count) tiles placed by them, \(r.limbPlaced.count) by the limb")
        print(String(format: "  moved: median %.1f, most %.1f binned px", mags.isEmpty ? 0 : mags[mags.count / 2], mags.last ?? 0))
        if let c = reg.coverage {
            let gaps = c.gaps.prefix(4).map { "\($0.pixels) px near tiles \($0.tiles)" }.joined(separator: "; ")
            print("  sunlit part from \(outline == nil ? "the image" : "the ephemeris")")
            print(String(format: "  limb %@; sunlit Moon uncovered %.2f%%%@", c.limbFitted ? "fitted" : "NOT fitted",
                         100 * c.gapFraction, gaps.isEmpty ? "" : ": " + gaps))
            if let p = planned.coverage { print(String(format: "  (as planned: %.2f%%)", 100 * p.gapFraction)) }
        }
        print(String(format: "  stacks %.1f s, previews %.1f s; %@", t1.timeIntervalSince(t0), t2.timeIntervalSince(t1), png.path))
    } catch {
        print("\(name): \(error)")
    }
}
