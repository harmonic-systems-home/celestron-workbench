import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Observation
import MoonMosaicCore

/// Everything the window shows and does (ADR 0019). Long operations run off
/// the main thread; their results come back here.
@MainActor
@Observable
final class AppModel {
    // Settings, kept between launches.
    var latitude: Double { didSet { save() } }
    var longitude: Double { didSet { save() } }
    var focalLengthMm: Double { didSet { save() } }
    var overlap: Double { didSet { save() } }
    /// The share of each tile's frames saved (the sharpest).
    var keepFraction: Double {
        didSet {
            save()
            session?.setKeepFraction(keepFraction)
        }
    }
    var videoSeconds: Double {
        didSet {
            save()
            // Until 2026-11-28 a change waited for the next Connect.
            session?.setVideoSeconds(videoSeconds)
        }
    }
    var exposureMs: Double {
        didSet {
            save()
            applyCamera()
        }
    }
    var gain: Int {
        didSet {
            save()
            applyCamera()
        }
    }
    /// Stacking on this Mac (FieldProcessor.Mode): auto, after or off.
    var stackingMode: String {
        didSet {
            save()
            processor?.mode = FieldProcessor.Mode(rawValue: stackingMode) ?? .auto
        }
    }
    /// What becomes of a video once stacked (FieldProcessor.VideoKeeping):
    /// keep, whenShort, whenShortAll or once. Marks each run as it starts.
    var videoKeeping: String {
        didSet {
            save()
            processor?.keeping = FieldProcessor.VideoKeeping(rawValue: videoKeeping) ?? .keep
        }
    }
    /// Stacks and stitches beside the capture (ADR 0028); it outlives the
    /// connection, so the scope can go in while it works.
    private(set) var processor: FieldProcessor?
    private(set) var mosaicImage: CGImage?
    /// Asks the main window to show the finished mosaic.
    private(set) var mosaicReady = 0
    private let processingAwake = KeepAwake(reason: "Stacking the mosaic")
    /// The survey that finds the Moon's centre (ADR 0019, amendment 1).
    var surveyExposureMs: Double {
        didSet {
            save()
            applySurvey()
        }
    }
    var surveyGain: Int {
        didSet {
            save()
            applySurvey()
        }
    }
    var simulate: Bool { didSet { save() } }
    /// The simulated camera with the real mount (ADR 0022 amendment 7): the
    /// encoders point the simulated camera, so tracking, nudges and moves are
    /// tested for real, in daylight or cloud.
    var simulatedCamera: Bool { didSet { save() } }
    /// The simulator's controls (its own window).
    let simulator = SimulatorModel()
    /// Send this Mac's time and the site to the hand controller on connect.
    var setHandController: Bool { didSet { save() } }
    /// "auto" (red from civil dusk to dawn at the site), "day" or "night".
    var paletteMode: String {
        didSet {
            save()
            updatePalette()
        }
    }
    var folder: URL { didSet { save() } }
    /// Search (ADR 0022): the pattern to run, and its coarseness. The step can
    /// be wider than the frame — the Moon's glow shows before its disk.
    var searchPattern: SearchPattern { didSet { save() } }
    var searchStepDeg: Double { didSet { save() } }
    var searchReachDeg: Double { didSet { save() } }
    /// Test mode (ADR 0022): find a fixed target (the drainpipe) to exercise
    /// the search patterns and focus with no tracking. The reference altitude
    /// ties the encoder to the sky for the envelope, since there's no Moon to
    /// take it from — set the tube roughly there first.
    var testMode: Bool {
        didSet {
            save()
            // Swap the simulated target (drifting Moon ↔ fixed drainpipe) so
            // the toggle dry-runs too.
            if connected, simulate { installSimProvider() }
        }
    }
    var testAltitudeDeg: Double { didSet { save() } }
    /// The dark side's tiles (DarkTiles raw value): auto, include or omit.
    /// The glow beyond the sunlit limb the plan covers (″, 0 for none).
    var glowArcsec: Double {
        didSet {
            save()
            session?.setGlow(glowArcsec)
        }
    }
    var darkTilesMode: String {
        didSet {
            save()
            session?.setDarkTiles(DarkTiles(rawValue: darkTilesMode) ?? .auto)
        }
    }
    /// How a capture moves between tiles: "goto" or "rate".
    var tileMovesMode: String {
        didSet {
            save()
            session?.setTileMoves(TileMoves(rawValue: tileMovesMode) ?? .goto)
        }
    }
    /// Sun avoidance (ADR 0022 amendment 7): the scope keeps at least this
    /// far from the Sun while it is up.
    var sunMinSeparationDeg: Double {
        didSet {
            save()
            session?.setSunLimit(sunMinSeparationDeg)
        }
    }
    /// The sunrise/sunset override, for this run of the app only (never
    /// saved): a lower separation, 0 for off, nil for none.
    var sunOverrideDeg: Double? {
        didSet {
            session?.sun.overrideDeg = sunOverrideDeg
            guard sunOverrideDeg != oldValue else { return }
            say(
                sunOverrideDeg.map {
                    $0 == 0
                        ? "Sun avoidance OFF for this session (override). It comes back when the app restarts."
                        : String(format: "Sun avoidance lowered to %.0f° for this session (override).", $0)
                } ?? String(format: "Sun avoidance back to %.0f°.", sunMinSeparationDeg))
        }
    }
    /// The sky the search looks against ("auto": day while the Sun is up,
    /// else a clear night); each has its own trigger (Blob.Sky).
    var searchSky: String { didSet { save() } }
    /// Track moves by the spotting scope's measured offset first, so Find
    /// starts on the Moon (2026-12-16). Off after re-mounting the spotting
    /// scope until Forget, or a new night's value, takes over.
    var useSpottingOffset: Bool { didSet { save() } }
    /// Each camera's spotting-scope offsets from recent nights, oldest
    /// first: [across′, up′].
    private(set) var spottingOffsets: [String: [[Double]]] { didSet { save() } }
    /// Each camera's orientation from its last Orient Camera ([a, b, c, d]),
    /// used until tonight's is measured. The camera sits in a clamp set
    /// only by eye, so it can be a few degrees out.
    private var cameraOrientations: [String: [Double]] { didSet { save() } }
    /// Where the mount pointed when Track was pressed before Find (the
    /// spotting scope on the Moon): Orient Moon's centre against it is the
    /// spotting scope's offset.
    private var trackPointing: MosaicSession.Pointing?

    /// The camera's spotting-scope offset: the median of recent nights.
    var spottingOffset: (offset: SpottingOffset, spread: Double, nights: Int)? {
        guard let name = session?.camera.info.name ?? lastCameraName, let list = spottingOffsets[name] else { return nil }
        let all = list.filter { $0.count == 2 }.map { SpottingOffset(acrossArcmin: $0[0], upArcmin: $0[1]) }
        return SpottingOffset.median(all).map { ($0.offset, $0.spread, all.count) }
    }
    /// The last camera connected, for Settings while disconnected.
    private var lastCameraName: String? { spottingOffsets.keys.sorted().last }

    func forgetSpottingOffset() {
        guard let name = session?.camera.info.name ?? lastCameraName else { return }
        spottingOffsets[name] = nil
        say("Spotting scope offset forgotten for \(name); the next Orient Moon after Track measures it again.")
    }
    /// The session's site: a rehearsal of a scene taken elsewhere uses the
    /// scene's (whole-degree) place, so its Sun and Moon match the photo.
    var sessionSite: Site { session?.settings.site ?? Site(latitudeDeg: latitude, longitudeDeg: longitude) }

    var effectiveSky: Blob.Sky {
        if let s = Blob.Sky(rawValue: searchSky) { return s }
        let site = sessionSite
        let t = sessionNow
        let sunAlt = Ephemeris.horizontal(Ephemeris.sun(at: t), at: t, from: site).altDeg
        return sunAlt > -6 ? .day : .clearNight
    }

    // State.
    /// The red night palette is showing.
    private(set) var isNight = true
    private var paletteCheckedAt = Date.distantPast
    private(set) var connected = false {
        didSet { keepAwake.isOn = connected }
    }
    private let keepAwake = KeepAwake(reason: "Connected to the mount")
    private(set) var mountState = "Not connected"
    private(set) var altitude: Double?
    private(set) var battery: MountSession.Battery?
    /// "~60%, about 3 h left", or "Charging, 10.17 V".
    private(set) var batterySummary: String?
    /// Kept across reconnects, so the projection keeps its history.
    private var gauge = BatteryGauge()
    private var lastBatteryReadAt: Date?
    /// Why the mount is latched, while it is: the app then stops any motion,
    /// the keys' included, until Reset.
    private(set) var latchedReason: String?
    private(set) var busy: String?
    private(set) var log: [String] = []
    private(set) var plan: MosaicPlan?
    /// The sunlit part's outline over the plan (plan pixels).
    private(set) var planOutline: [PixelOffset] = []
    private(set) var tileStates: [Int: TileState] = [:]
    private(set) var preview: MosaicPreview?
    private(set) var previewImage: CGImage?
    private(set) var liveImage: CGImage?
    /// The live frame's brightness: peak, mean, clipped, lit, Moon in view.
    private(set) var frameStats: FrameStats?
    /// The running (or last) search's pattern and progress, for its map.
    private(set) var searchProgress: SearchProgress?
    /// What the running step is doing right now (its phase), if it says.
    private(set) var stepDetail: String?
    /// The mount's axis positions (degrees), as last read.
    private(set) var positionDeg: [Double]?
    /// A long goto in progress: done fraction, seconds left, size, axis.
    private(set) var moveProgress: (fraction: Double, eta: Double?, degrees: Double, axis: String)?
    /// Frames going to disk now: what for, whether it's the product, how many.
    private(set) var savingNow: (text: String, product: Bool, frames: Int)?
    /// The mount's tracking rates while it tracks (deg/s), else nil.
    private(set) var mountTrackingRates: [Double]?

    /// What the mount is doing about the sky, for the status line:
    /// tracking, drifting (tracking paused on purpose), moving, or not.
    var trackingStatus: (symbol: String, text: String, kind: Int) {
        if mountState == "Moving" || mountState == "Stopping" { return ("arrow.up.and.down.and.arrow.left.and.right", "Moving", 2) }
        if let r = mountTrackingRates {
            let rate = hypot(r[0], r[1]) * 3600
            // The Moon tracks at about 15″/s; far faster is a rate move (a
            // survey or limb probe), not tracking.
            if rate > 60 { return ("arrow.up.and.down.and.arrow.left.and.right", String(format: "Moving (%.0f″/s)", rate), 2) }
            return ("scope", following ? String(format: "Tracking, following (%.0f″/s)", rate) : String(format: "Tracking (%.0f″/s)", rate), 0)
        }
        if busy == "Orienting the camera" { return ("wind", "Drifting: tracking paused to measure", 1) }
        return ("pause.circle", "Not tracking", 3)
    }
    /// The frame's middle at full resolution, its sharpness (averaged over
    /// the last few frames), and the best seen since the last reset.
    private(set) var focusImage: CGImage?
    private(set) var focusSharpness: Double?
    private(set) var bestFocus: Double = 0
    /// A rolling sharpness trace for the focus line graph (ADR 0022), and
    /// whether the image has settled (touch-shake gone, only seeing left).
    private(set) var focusHistory: [FocusAssist.Sample] = []
    private(set) var focusSettled = false
    /// Where the camera points on the Moon, for the Moon map: from Here on.
    private(set) var moonMap: MoonMap?
    /// The aim's path over the last minute on the sky (″ from the Moon's
    /// centre), with when each point was passed.
    private var aimTrail: [SkyOffset] = []
    private var aimTrailTimes: [Date] = []
    /// The Here the trail is measured from (a new Here starts a new trail).
    private var aimTrailHere: Date?
    private var lastTruth: SkyOffset?
    private var lastModelMoon: PixelOffset?
    private(set) var hereSet = false
    private(set) var calibrated = false
    private(set) var centreFound = false
    private(set) var darkTiles = 0
    /// Capture progress: tiles finished of those asked for, and when the
    /// rest should be done (re-estimated as each tile finishes).
    private(set) var captureDone = 0
    private(set) var captureTotal = 0
    private(set) var finishAt: Date?
    private var captureStarted = Date()
    /// Re-aiming at the Moon's centre every few seconds, to hold it in view
    /// (for focusing) when the mount isn't tracking.
    private(set) var holding = false
    private var holdTask: Task<Void, Never>?
    /// Follow mode (ADR 0022 amendment 7): tracking from Track on, nudges
    /// stay, Undo goes back.
    private(set) var following = false {
        didSet { if following != oldValue { runRecord?.tracking(following) } }
    }
    private(set) var undoDepth = 0
    private var followTask: Task<Void, Never>?
    private var followStop: Flag?
    /// The guided flow's steps: which are done, which is running, and each
    /// automated step's time against its estimate.
    private(set) var flowDone: Set<FlowStep> = []
    private(set) var flowActive: FlowStep?
    /// Asks the main window to show the mosaic preview (after a capture).
    var showPreviewRequest = 0
    private var holdStop: Flag?
    /// The hand controller has stopped answering (or answers slowly): it
    /// may have hung with a motor still running, which only cutting the
    /// mount's power stops. Beeps until silenced.
    private(set) var linkAlarm: LinkAlarm?
    private var alarmBeeps: Timer? { didSet { alarmSounding = alarmBeeps != nil } }
    private(set) var alarmSounding = false
    var selected: Set<Int> = []
    var showSettings = false

    private var mount: MountSession?
    private var camera: SharedCamera?
    private var session: MosaicSession?
    /// This connection's setup folder: the whole log, calibration and survey frames.
    private var setupFolder: URL?
    /// This session's record (RunRecord), kept up to date after each step.
    private var runRecord: RunRecord?

    private func recordStep(_ name: String, started: Date, ok: Bool, estimate: Double?) {
        guard var r = runRecord else { return }
        r.add(RunRecord.Step(name: name, started: started, seconds: Date().timeIntervalSince(started), estimateSeconds: estimate, ok: ok))
        r.touch()
        runRecord = r
        saveRunRecord()
    }

    private func saveRunRecord() {
        guard var r = runRecord else { return }
        r.touch()
        runRecord = r
        r.write(to: [setupFolder, openRunFolder].compactMap { $0 })
    }
    private var runFolder: URL?
    /// The run folder takes the log's lines and the record from its plan to
    /// the end of its capture (and again for a Redo or Earthshine pass into
    /// it), not the steps after (2026-11-25: 20-37's log and record went on
    /// into the Orient Moon and Auto-set made for the next run).
    private var runFolderOpen = false
    private var openRunFolder: URL? { runFolderOpen ? runFolder : nil }
    private let paused = Flag()
    /// Per-frame sharpness, shake state and history for the focus assist
    /// (ADR 0022). Fed from the live loop, read by the focus line graph.
    private let focusAid = FocusAssist()
    private var liveTask: Task<Void, Never>?
    private var pollTimer: Timer?
    private var mapTimer: Timer?
    /// Simulate-only fake-sky anchor (ADR 0022 dry-run): where the tube
    /// started, when it connected, and the rehearsal clock. The live view's
    /// target sits off this, so the search has something to hunt for.
    private var simStart: [Double]?
    private var simConnect: Date?
    private var simClock: (@Sendable () -> Date)?

    /// One settings file however the app is started (as Moon Mosaic.app or
    /// from the build folder, which macOS would give separate preferences).
    private static let support = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MoonMosaic")
    private static let settingsFile = support.appendingPathComponent("settings.json")

    init() {
        // The file, or the preferences this app kept before it.
        let d =
            (try? Data(contentsOf: Self.settingsFile)).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            } ?? UserDefaults.standard.dictionaryRepresentation()
        latitude = d["latitude"] as? Double ?? 0
        longitude = d["longitude"] as? Double ?? 0
        focalLengthMm = d["focalLengthMm"] as? Double ?? 2000
        overlap = d["overlap"] as? Double ?? 0.25
        videoSeconds = d["videoSeconds"] as? Double ?? 3
        keepFraction = d["keepFraction"] as? Double ?? 0.4
        exposureMs = d["exposureMs"] as? Double ?? 2
        gain = d["gain"] as? Int ?? 100
        stackingMode = d["stackingMode"] as? String ?? "auto"
        videoKeeping = d["videoKeeping"] as? String ?? "keep"
        surveyExposureMs = d["surveyExposureMs"] as? Double ?? 100
        surveyGain = d["surveyGain"] as? Int ?? 300
        simulate = d["simulate"] as? Bool ?? false
        simulatedCamera = d["simulatedCamera"] as? Bool ?? false
        setHandController = d["setHandController"] as? Bool ?? true
        paletteMode = d["paletteMode"] as? String ?? "auto"
        folder =
            (d["folder"] as? String).map { URL(fileURLWithPath: $0) }
            ?? Self.support.appendingPathComponent("sessions")
        searchPattern = SearchPattern(rawValue: d["searchPattern"] as? String ?? "") ?? .spiral
        searchStepDeg = d["searchStepDeg"] as? Double ?? 0.3
        searchReachDeg = d["searchReachDeg"] as? Double ?? 2.0
        testMode = d["testMode"] as? Bool ?? false
        testAltitudeDeg = d["testAltitudeDeg"] as? Double ?? 10
        searchSky = d["searchSky"] as? String ?? "auto"
        useSpottingOffset = d["useSpottingOffset"] as? Bool ?? true
        spottingOffsets = d["spottingOffsets"] as? [String: [[Double]]] ?? [:]
        cameraOrientations = d["cameraOrientations"] as? [String: [Double]] ?? [:]
        sunMinSeparationDeg = d["sunMinSeparationDeg"] as? Double ?? 40
        darkTilesMode = d["darkTilesMode"] as? String ?? "auto"
        tileMovesMode = d["tileMovesMode"] as? String ?? "goto"
        glowArcsec = d["glowArcsec"] as? Double ?? 240
        sunOverrideDeg = nil
        save()
        updatePalette()
        let processor = FieldProcessor(
            tools: Bundle.main.executableURL?.deletingLastPathComponent(),
            mode: FieldProcessor.Mode(rawValue: stackingMode) ?? .auto,
            say: { [weak self] in self?.say($0) }, finished: { [weak self] in self?.mosaicFinished($0) })
        processor.keeping = FieldProcessor.VideoKeeping(rawValue: videoKeeping) ?? .keep
        self.processor = processor
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { processor.stop() } }
        simulator.onSkyChanged = { [weak self] in self?.reinstallSimulatedSky() }
        simulator.onSpeedChanged = { [weak self] k in self?.applySimSpeed(k) }
        simulator.onMountFault = { [weak self] f in self?.injectMountFault(f) }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // The Moon map follows the camera's frame ten times a second; only
        // the pointing panel redraws for it.
        mapTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMoonMap() }
        }
    }

    private func save() {
        let d: [String: Any] = [
            "latitude": latitude, "longitude": longitude, "focalLengthMm": focalLengthMm,
            "overlap": overlap, "videoSeconds": videoSeconds, "keepFraction": keepFraction, "exposureMs": exposureMs,
            "gain": gain, "stackingMode": stackingMode, "videoKeeping": videoKeeping, "surveyExposureMs": surveyExposureMs, "surveyGain": surveyGain,
            "simulate": simulate, "simulatedCamera": simulatedCamera, "setHandController": setHandController, "paletteMode": paletteMode, "folder": folder.path,
            "searchPattern": searchPattern.rawValue, "searchStepDeg": searchStepDeg,
            "searchReachDeg": searchReachDeg, "testMode": testMode, "testAltitudeDeg": testAltitudeDeg, "searchSky": searchSky,
            "sunMinSeparationDeg": sunMinSeparationDeg, "darkTilesMode": darkTilesMode, "tileMovesMode": tileMovesMode,
            "glowArcsec": glowArcsec, "useSpottingOffset": useSpottingOffset,
            "spottingOffsets": spottingOffsets, "cameraOrientations": cameraOrientations,
        ]
        do {
            try FileManager.default.createDirectory(
                at: Self.support, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(
                withJSONObject: d, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: Self.settingsFile, options: .atomic)
        } catch {
            say("Couldn't save settings: \(error.localizedDescription)")
        }
    }

    var siteSet: Bool { latitude != 0 || longitude != 0 }

    /// Night from civil dusk (Sun 6° below the horizon) to dawn at the
    /// site, in auto; with no site yet, night from 19:00 to 07:00.
    private func updatePalette() {
        paletteCheckedAt = Date()
        let night: Bool
        switch paletteMode {
        case "day": night = false
        case "night": night = true
        default:
            let now = Date()
            if siteSet {
                let site = Site(latitudeDeg: latitude, longitudeDeg: longitude)
                night = Ephemeris.horizontal(Ephemeris.sun(at: now), at: now, from: site).altDeg < -6
            } else {
                let hour = Calendar.current.component(.hour, from: now)
                night = hour >= 19 || hour < 7
            }
        }
        if night != isNight { isNight = night }
    }

    /// This launch's log file, named when the app first speaks (local
    /// time, sortable).
    private var launchLogName: String?

    func say(_ text: String) {
        let stamp = Self.clock.string(from: Date())
        log.append("\(stamp)  \(text)")
        if log.count > 300 { log.removeFirst(log.count - 300) }
        let line = Data("\(stamp)  \(text)\n".utf8)
        // Every on-screen message also goes to this launch's log, from the
        // moment the app opens, connected or not.
        let logs = folder.appendingPathComponent("logs")
        if launchLogName == nil { launchLogName = stampedName(in: logs) { "\($0).txt" } }
        let launchLog = logs.appendingPathComponent(launchLogName!)
        try? FileManager.default.createDirectory(
            at: launchLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        for url in [openRunFolder, setupFolder].compactMap({ $0?.appendingPathComponent("log.txt") }) + [launchLog] {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(line)
                try? h.close()
            } else {
                try? line.write(to: url)
            }
        }
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: - Connecting

    func connect() {
        guard !connected else { return }
        guard siteSet else {
            say("Set your site's latitude and longitude in Settings first.")
            showSettings = true
            return
        }
        let simulate = self.simulate
        let simCamera = simulate || simulatedCamera
        let setup = setHandController ? (latitudeDeg: latitude, longitudeDeg: longitude) : nil
        let traces = folder.appendingPathComponent("mount-traces")
        let trace = traces.appendingPathComponent(stampedName(in: traces) { "\($0).ndjson" })
        busy = "Connecting"
        Task.detached {
            do {
                let port: String
                if simulate {
                    port = "simulate"
                } else {
                    guard let p = serialPorts(vendorID: prolificVendorID).first else {
                        throw MosaicError(
                            description:
                                "No hand controller on USB. Plug it in (re-plug after a mount power cycle)."
                        )
                    }
                    port = p
                }
                let mount = try MountSession(
                    port: port, safety: attendedSafety, trace: trace, setup: setup)
                let camera = SharedCamera(
                    simCamera
                        ? SimCamera(optics: .sct8, scene: MoonScene.synthetic(size: 1024))
                        : try ZWOCamera(library: ZWOLibrary()))
                await MainActor.run {
                    self.connected(mount: mount, camera: camera, port: port)
                    self.say("Mount trace: \(trace.lastPathComponent)")
                }
            } catch {
                await MainActor.run {
                    self.busy = nil
                    self.say("Couldn't connect: \(error)")
                }
            }
        }
    }

    private func connected(mount: MountSession, camera: SharedCamera, port: String) {
        self.mount = mount
        self.camera = camera
        let site = Site(latitudeDeg: latitude, longitudeDeg: longitude)
        var settings = MosaicSettings(site: site)
        settings.focalLengthMm = focalLengthMm
        settings.overlap = overlap
        settings.videoSeconds = videoSeconds
        settings.keepFraction = keepFraction
        settings.exposureUs = Int(exposureMs * 1000)
        settings.gain = gain
        settings.surveyExposureUs = Int(surveyExposureMs * 1000)
        settings.surveyGain = surveyGain
        settings.minSunSeparationDeg = sunMinSeparationDeg
        settings.darkTiles = DarkTiles(rawValue: darkTilesMode) ?? .auto
        settings.tileMoves = TileMoves(rawValue: tileMovesMode) ?? .goto
        settings.glowArcsec = glowArcsec
        // Rehearsing: the clock runs from the next time the Moon is high here.
        let realTime: @Sendable () -> Date = { Date() }
        // Rehearsing: from the chosen scene's moment if it has one (the sky
        // then matches the image), else the next time the Moon is high here.
        let moment = simulate && simulator.rehearseAt == .scene ? simulator.sceneMoment : nil
        let simSite = moment?.site ?? site
        let clock: @Sendable () -> Date
        if !simulate {
            clock = realTime
        } else if let moment {
            // A scene without its place rehearses from this site, where the
            // Moon may be down at the scene's moment (2026-11-23: Orient Moon
            // failed with the Moon below 5°); then the nearest time within
            // half a day that it is high here, so the phase barely changes.
            let here = Ephemeris.moon(at: moment.time, from: site).horizontal.altDeg
            if moment.site == nil, here < 15 {
                let t = Self.nearestMoonHigh(to: moment.time, site: site)
                clock = Self.clock(from: t)
                let hours = t.timeIntervalSince(moment.time) / 3600
                let then = moment.time.formatted(date: .abbreviated, time: .shortened)
                let alt = Ephemeris.moon(at: t, from: site).horizontal.altDeg
                say(String(
                    format: "The Moon is %.0f° up here at the scene's moment (%@); rehearsing %.1f h %@, with the Moon %.0f° up.",
                    here, then, abs(hours), hours < 0 ? "earlier" : "later", alt))
            } else {
                clock = Self.clock(from: moment.time)
                say("Rehearsing at the scene's moment: \(moment.time.formatted(date: .abbreviated, time: .shortened))\(moment.site == nil ? " from this site" : "").")
            }
        } else {
            switch simulator.rehearseAt {
            case .now: clock = realTime
            case .daylight: clock = Self.clock(from: Self.nextDaylightMoon(site: site) ?? Date())
            default: clock = Self.rehearsalClock(site: site)
            }
            say("Rehearsing at \(clock().formatted(date: .abbreviated, time: .shortened)) (\(simulator.rehearseAt.rawValue.lowercased())).")
        }
        if simulate {
            // A daytime or twilight rehearsal gets a bright sky to match (the
            // Sky slider in the simulator window changes it).
            let t = clock()
            let sunAlt = Ephemeris.horizontal(Ephemeris.sun(at: t), at: t, from: simSite).altDeg
            let level = sunAlt > 10 ? 0.25 : sunAlt > 0 ? 0.12 : sunAlt > -6 ? 0.03 : 0
            if level != simulator.skyLevel {
                simulator.skyLevel = level
                say(String(format: "Simulated sky set to %.2f for the Sun at %.0f°.", level, sunAlt))
            }
        }
        if simulate, simSite != site {
            settings.site = simSite
            say("Rehearsing from the scene's place (\(simulator.sceneMomentPlace ?? "its sidecar"), to whole degrees).")
        }
        let session = MosaicSession(
            mount: mount, camera: camera, settings: settings, clock: clock,
            onEvent: { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            })
        // Everything from connect on: the log and the calibration and survey
        // frames, so a failed setup can be studied later.
        let simulatedSetup = camera.camera is SimCamera || mount.opened.simulated
        let setup = folder.appendingPathComponent(
            stampedName(in: folder) { simulatedSetup ? "setup-\($0)-simulated" : "setup-\($0)" })
        try? FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        session.diagnostics = setup
        session.sun.overrideDeg = sunOverrideDeg
        setupFolder = setup
        // A new connection ends the last run: its log and record stay its
        // own (2026-11-25: the next setup's lines went into 20-11's log, and
        // its record was overwritten with the new camera's).
        runFolder = nil
        runFolderOpen = false
        say(RunRecord.versionLine)
        let simCam = camera.camera as? SimCamera
        runRecord = RunRecord(
            build: RunRecord.buildDate, started: Date(), updated: Date(),
            simulated: mount.opened.simulated || simCam != nil,
            mount: mount.opened.simulated ? "simulated" : (mount.opened.model ?? "real"),
            camera: camera.info.name, scene: simCam?.scene.name)
        saveRunRecord()
        self.session = session
        trackPointing = nil
        if let o = cameraOrientations[camera.info.name], o.count == 4 {
            let m = CameraCalibration(a: o[0], b: o[1], c: o[2], d: o[3])
            session.priorCalibration = m
            say(
                String(
                    format: "This camera's orientation last time: turned %.1f°, %@, %.3f″/px. Orient Camera measures it again tonight.",
                    m.rotationDeg, m.mirrored ? "mirrored" : "not mirrored", m.arcsecPerPixel))
        }
        if camera.camera is SimCamera {
            // The fake sky keys off the real mount position with an off-centre
            // target, so the whole search dry-runs with no scope (ADR 0022).
            simStart = mount.opened.positionsDeg
            simConnect = clock()
            simClock = clock
            installSimProvider()
        }
        connected = true
        flowDone = [.connect]
        busy = nil
        let o = mount.opened
        say(
            "Connected\(o.simulated ? " (SIMULATED)" : "") to \(o.model ?? "?") on \(port); camera \(camera.info.name), \(camera.info.width)×\(camera.info.height)."
        )
        if let s = o.setup {
            say("Hand controller time: \(s.time); site: \(s.location).")
        }
        startLive()
    }

    /// A clock running from `start`.
    static func clock(from start: Date) -> @Sendable () -> Date {
        let started = Date()
        return { start.addingTimeInterval(Date().timeIntervalSince(started)) }
    }

    /// The next moment from now with the Sun up (above 5°) and the Moon at
    /// least 15° up, within a month.
    static func nextDaylightMoon(site: Site) -> Date? {
        var t = Date()
        for _ in 0..<(24 * 4 * 30) {
            let sun = Ephemeris.horizontal(Ephemeris.sun(at: t), at: t, from: site).altDeg
            if sun > 5, Ephemeris.moon(at: t, from: site).horizontal.altDeg > 15 { return t }
            t.addTimeInterval(900)
        }
        return nil
    }

    /// The time within 12 hours of `t` nearest to it with the Moon at least
    /// 30° up here, else the time in that span with the Moon highest.
    static func nearestMoonHigh(to t: Date, site: Site) -> Date {
        var offsets: [Double] = [0]
        for k in 1...48 { offsets += [Double(k) * 900, -Double(k) * 900] }
        var best = (t, -90.0)
        for dt in offsets {
            let c = t.addingTimeInterval(dt)
            let alt = Ephemeris.moon(at: c, from: site).horizontal.altDeg
            if alt >= 30 { return c }
            if alt > best.1 { best = (c, alt) }
        }
        return best.0
    }

    static func rehearsalClock(site: Site) -> @Sendable () -> Date {
        var t = Date()
        for _ in 0..<(24 * 30) {
            let moon = Ephemeris.moon(at: t, from: site).horizontal
            let sep = Ephemeris.separationDeg(
                Ephemeris.sun(at: t), Ephemeris.moon(at: t).equatorial)
            if moon.altDeg > 30, sep > 60 { break }
            t.addTimeInterval(3600)
        }
        let started = Date()
        let epoch = t
        return { epoch.addingTimeInterval(Date().timeIntervalSince(started)) }
    }

    func disconnect() {
        trackingWanted = false
        runRecord?.tracking(false)
        saveRunRecord()
        runRecord = nil
        silenceAlarm()
        linkAlarm = nil
        searchStop.value = true
        searching = false
        searchTask = nil
        stepDetail = nil
        stopHold()
        stopLive()
        try? mount?.stop()
        simStart = nil
        simConnect = nil
        simClock = nil
        simulator.detach()
        pauseFollow()
        followTask = nil
        flowDone = []
        flowActive = nil
        session = nil
        camera = nil
        mount = nil
        connected = false
        hereSet = false
        calibrated = false
        centreFound = false
        darkTiles = 0
        mountState = "Not connected"
        battery = nil
        batterySummary = nil
        latchedReason = nil
        say("Disconnected.")
    }

    // MARK: - Live view

    private func startLive() {
        guard liveTask == nil, let camera else { return }
        let exposure = Int(exposureMs * 1000)
        let gain = self.gain
        liveTask = Task.detached { [weak self] in
            do {
                try camera.configure(exposureUs: exposure, gain: gain)
                try camera.start()
            } catch {
                await MainActor.run { self?.say("Live view: \(error)") }
                return
            }
            let color = camera.info.isColor
            while !Task.isCancelled {
                // The session's frames while it is reading (a goto's
                // check, a tile's video); otherwise one of our own.
                let recent = camera.latest.map { Date().timeIntervalSince($0.time) < 0.5 }
                if let frame = recent == true ? camera.latest : try? camera.frame(timeoutMs: 500) {
                    let image =
                        color
                        ? Imaging.colourImage(fromFrame: frame, bayerPattern: camera.info.bayerPattern)
                        : Imaging.image(fromFrame: frame)
                    let focus = Imaging.image(crop: Focus.crop(frame), binned: color)
                    let sky = await MainActor.run { self?.effectiveSky ?? .clearNight }
                    let stats = FrameStats(frame, sky: sky)
                    await MainActor.run {
                        guard let self else { return }
                        self.frameStats = stats
                        // Score, shake-gate and record this frame (ADR 0022).
                        let sample = self.focusAid.add(frame)
                        self.liveImage = image
                        self.focusImage = focus
                        self.focusSharpness = sample.sharpness
                        self.focusSettled = sample.settled
                        self.focusHistory = self.focusAid.history
                        self.bestFocus = self.focusAid.settledBest?.sharpness ?? self.bestFocus
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
            camera.stop()
        }
    }

    private func stopLive() {
        liveTask?.cancel()
        liveTask = nil
    }

    /// Installs the fake sky the live view renders in simulate mode (ADR 0022
    /// dry-run). The target sits off where the tube started — far enough to be
    /// out of frame — so the search must hunt and click-to-recentre visibly
    /// walks it in. For the Moon it drifts with the ephemeris, so Here,
    /// calibrate and the mosaic rehearse exactly as before; the test-mode
    /// "drainpipe" is a fixed terrestrial target that doesn't drift.
    private func installSimProvider() {
        let fake = camera?.camera as? FakeCamera
        let sim = camera?.camera as? SimCamera
        guard fake != nil || sim != nil,
            let start = simStart, let connect = simConnect, let clock = simClock,
            let mount
        else { return }
        let site = sessionSite
        let test = testMode
        let fixedAlt = testAltitudeDeg
        // Off-centre at connect, within the search reach and out of frame
        // (the simulator window can move it, or pick it at random).
        let offset = simulator.moonOffsetDeg
        let anchorAz = start[0] + offset.az
        let anchorAlt = start[1] + offset.alt
        if let sim {
            // Tonight's Moon size (the simulator window sets the scene).
            sim.moonRadiusArcsec = Ephemeris.moon(at: clock(), from: site).diameterDeg * 1800
        }
        let truth = simulator.truth
        let provider: @Sendable () -> (x: Double, y: Double) = { [weak mount] in
            guard let st = try? mount?.status(), var p = st.positionsDeg else { return (1e6, 1e6) }
            // The camera sees where the mount is now, not where it was at the
            // last read: carry a tracking mount forward by the read's age (a
            // sweep at 1.3°/s moves 0.3° between reads).
            if let r = st.tracking, let age = st.positionsAgeMs, r.count == 2 {
                p = [p[0] + r[0] * Double(age) / 1000, p[1] + r[1] * Double(age) / 1000]
            }
            var targetAz = anchorAz
            var targetAlt = anchorAlt
            let altForCos: Double
            if test {
                altForCos = fixedAlt
            } else {
                let now = clock()
                let m0 = Ephemeris.moon(at: connect, from: site).horizontal
                let mNow = Ephemeris.moon(at: now, from: site).horizontal
                targetAz += wrap180app(mNow.azDeg - m0.azDeg)
                targetAlt += mNow.altDeg - m0.altDeg
                altForCos = mNow.altDeg
            }
            // The real Moon sliding against the ephemeris (the simulator's
            // tracking drift), with the sky's clock.
            let slid = truth.slidOffset(at: Date())
            let dAz = wrap180app(p[0] - targetAz) * cos(altForCos * .pi / 180) * 3600 - slid.x
            let dAlt = wrap180app(p[1] - targetAlt) * 3600 - slid.y
            truth.set(mount: p, moon: [targetAz, targetAlt], pointing: (dAz, dAlt))
            return (dAz, dAlt)
        }
        fake?.provider = provider
        sim?.provider = provider
        if let sim { simulator.attach(sim, site: site, clock: clock, reachDeg: searchReachDeg) }
        if simulate, simulator.speed != 1 { applySimSpeed(simulator.speed) }
    }

    /// The session's time (the rehearsal clock when simulating).
    var sessionNow: Date { session?.now ?? Date() }

    /// Rehearsal speed (simulated mount only).
    /// A fault on the simulated mount, logged so the run shows it was injected.
    func injectMountFault(_ f: MountSession.SimFault) {
        guard simulate, let mount else {
            say("Faults need the simulated mount.")
            return
        }
        do {
            try mount.inject(f)
            say("SIMULATOR: injected \(f).")
        } catch {
            say("Couldn't inject the fault: \(error)")
        }
    }

    func applySimSpeed(_ k: Double) {
        guard simulate, let mount else { return }
        do {
            try mount.setSimSpeed(k)
            session?.setTimeScale(k)
        } catch {
            say("Couldn't set the simulation speed: \(error)")
        }
    }

    /// Re-aims the simulated Moon (after the simulator window changes it).
    func reinstallSimulatedSky() {
        if connected, camera?.camera is SimCamera { installSimProvider() }
    }

    // MARK: - Steps

    /// Runs an operation off the main thread; the live view carries on.
    /// With `resumeHold`, a Hold that was on before the step comes back on
    /// after it succeeds, so the Moon isn't left to drift out of the frame.
    /// With `holdAfter`, Hold starts after it succeeds either way.
    private func perform(
        _ name: String, step: FlowStep? = nil, resumeHold: Bool = false, holdAfter: Bool = false,
        _ body: @escaping @Sendable (MosaicSession) async throws -> Void
    ) {
        guard let session, busy == nil else { return }
        busy = name
        // A step takes over the mount: Hold and Follow end, after any move
        // in progress; Follow comes back afterwards.
        let hold = holdTask
        let wasHolding = holding
        stopHold()
        let follow = followTask
        let wasFollowing = following
        pauseFollow()
        let started = Date()
        if let step { flowActive = step }
        Task.detached { [weak self] in
            await hold?.value
            await follow?.value
            var ok = true
            do {
                try await body(session)
            } catch {
                ok = false
                await MainActor.run { self?.say("\(name) failed: \(error)") }
            }
            await MainActor.run {
                guard let self else { return }
                self.busy = nil
                self.stepDetail = nil
                self.finishAt = nil
                self.sync()
                if let step {
                    if self.flowActive == step { self.flowActive = nil }
                    if ok { self.flowDone.insert(step) }
                    self.logStepTime(step, Date().timeIntervalSince(started), ok: ok)
                }
                self.recordStep(step?.title ?? name, started: started, ok: ok, estimate: step?.estimateSeconds)
                // The capture's lines (its failure and its time too) are in
                // the run's log and record; the Hold after isn't the run's.
                if step == .start {
                    self.runFolderOpen = false
                    if let folder = self.runFolder { self.captureOver(folder) }
                }
                if ok && ((resumeHold && wasHolding) || holdAfter) && !self.holding {
                    self.toggleHold()
                }
                if (wasFollowing || self.trackingWanted) && !self.holding && !self.following && self.connected {
                    self.startFollow()
                }
            }
        }
    }

    /// Each step's time against its designed estimate (amendment 7's time
    /// budget), in the log, so the estimates can be checked.
    private func logStepTime(_ step: FlowStep, _ seconds: Double, ok: Bool) {
        guard let estimate = step.estimateSeconds else { return }
        let d = seconds - estimate
        say(
            String(
                format: "%@ %@ in %.0f s (estimate %.0f s, %@%.0f s).", step.title, ok ? "done" : "stopped",
                seconds, estimate, d >= 0 ? "+" : "−", abs(d)))
    }

    // MARK: - Follow (ADR 0022 amendment 7)

    /// Track / Stop Tracking.
    /// Tracking is the baseline (amendment 7): once Track is pressed, every
    /// step ends tracking the Moon again, until Stop Tracking. (2026-11-20:
    /// after a stopped capture, Auto-set and Go to Limb left the mount
    /// still and the Moon drifted out.)
    private var trackingWanted = false

    func toggleTrack() {
        if following || followTask != nil {
            trackingWanted = false
            stopFollow()
        } else {
            guard connected, busy == nil, !testMode, let session else { return }
            trackingWanted = true
            stopHold()
            let hold = holdTask
            // Before Find, Track is pressed with the Moon in the spotting
            // scope: keep where that is, and move by the spotting scope's
            // offset if it's known.
            let beforeFind = !flowDone.contains(.find)
            let offset = beforeFind && useSpottingOffset ? spottingOffset : nil
            if offset != nil { busy = "Spotting scope offset" }
            Task { @MainActor [weak self] in
                await hold?.value
                if beforeFind { self?.trackPointing = try? await session.pointingNow() }
                if let offset {
                    do {
                        try await session.applySpottingOffset(offset.offset)
                    } catch {
                        self?.say("Couldn't move by the spotting scope's offset: \(error)")
                    }
                    self?.busy = nil
                }
                self?.startFollow()
                self?.say("Tracking the Moon. Nudge with the arrows or the hand controller; Undo goes back.")
            }
        }
    }

    private func startFollow() {
        guard let session, followTask == nil else { return }
        // Before any search or Here, the encoder's altitude is tied to the
        // sky from the Moon's computed altitude: the spotting scope is on it.
        if let mount, (try? mount.status().altitudeDeg) == nil {
            let alt = Ephemeris.moon(at: session.now, from: sessionSite)
                .horizontal.altDeg
            try? mount.setAltitudeReference(alt)
        }
        following = true
        flowDone.insert(.track)
        let stop = Flag()
        followStop = stop
        followTask = Task.detached { [weak self] in
            do {
                try await session.runFollow(cancelled: { stop.value })
            } catch {
                await MainActor.run { self?.say("Tracking stopped: \(error)") }
            }
            await MainActor.run {
                guard let self else { return }
                self.followTask = nil
                if self.followStop === stop { self.following = false }
            }
        }
    }

    /// Ends the follow loop but leaves the mount tracking (a step takes over).
    private func pauseFollow() {
        followStop?.value = true
        following = false
    }

    /// Stop Tracking: the loop ends, then the mount stops.
    private func stopFollow() {
        pauseFollow()
        let task = followTask
        let mount = self.mount
        Task.detached {
            await task?.value
            try? mount?.stopTracking()
        }
        say("Tracking stopped.")
    }

    /// Ends a nudge (app or hand controller); tracking carries on.
    func stopNudge() {
        guard following, let session else { return }
        session.followStop()
    }

    /// Back to where the scope was against the Moon before the last nudge.
    func undo() {
        guard following, let session else { return }
        session.followUndo()
        runRecord?.undos += 1
    }

    /// The operator marks a by-hand step (camera settings, focus) done.
    func markDone(_ step: FlowStep) {
        if flowDone.contains(step) { flowDone.remove(step) } else { flowDone.insert(step) }
    }

    func resetBestFocus() {
        focusAid.reset()
        focusHistory = []
        focusSettled = false
        bestFocus = 0
    }

    // MARK: - Search (ADR 0022)

    /// The operator has the target in view ("I see it"), to end the search
    /// where it is; and a plain stop. Either ends it between stops.
    private let sawTarget = Flag()
    private let searchStop = Flag()
    private(set) var searching = false
    private var searchTask: Task<Void, Never>?
    /// A recentre is taking over from a search: it keeps `busy` while the old
    /// search winds down, so no other step slips in during the slew.
    private var recentring = false

    /// Runs the chosen search (ADR 0022): an expanding square spiral, or a
    /// serpentine raster, of short self-terminating gotos from where the
    /// spotting scope left the mount, watching each frame's brightest blob.
    /// Attended and minimal — one goto per stop, no latched-runaway path. It
    /// ends at a bright target, at "I see it", at Stop, or at the pattern's
    /// end. In test mode nothing stops it automatically (a daytime drainpipe
    /// isn't a bright blob): the operator flags it with "I see it".
    func startSearch() {
        guard let session, connected, busy == nil, !searching else { return }
        let pattern = searchPattern
        let test = testMode
        let (step, reach) = (max(searchStepDeg, 0.02), max(searchReachDeg, searchStepDeg))
        // The reference altitude for the envelope: the Moon's computed altitude
        // (the spotting scope is on it), or the test target's rough altitude.
        let refAlt =
            test
            ? testAltitudeDeg
            : Ephemeris.moon(
                at: session.now, from: sessionSite
            ).horizontal.altDeg
        searchStop.value = false
        sawTarget.value = false
        searching = true
        busy = "Searching"
        say(
            test
                ? "Test search (\(pattern.rawValue)): finding the target; tracking off. Use “I see it”."
                : "\(pattern.rawValue.capitalized) search: hunting for the Moon; \(step)° step, \(reach)° reach."
        )
        runSearch(session, pattern: pattern, test: test, step: step, reach: reach, refAlt: refAlt)
    }

    /// Drives one search off the main thread, then reports and tidies up.
    private func runSearch(
        _ session: MosaicSession, pattern: SearchPattern, test: Bool,
        step: Double, reach: Double, refAlt: Double
    ) {
        let (stop, saw) = (searchStop, sawTarget)
        // "I see it" isn't a stop: the search goes back to where the target
        // was seen (MosaicSession.backtrack).
        let cancelled: @Sendable () -> Bool = { stop.value }
        let sighted: @Sendable () -> Bool = { saw.value }
        // Automatic acquisition: a clearly bright region against dark sky.
        // Off in test mode, where the operator flags the target by eye.
        let found: @Sendable (Blob.Found?) -> Bool
        if test {
            found = { _ in false }
        } else {
            let sky = effectiveSky
            found = { Blob.looksLikeMoon($0, sky: sky) }
        }
        let hold = holdTask
        stopHold()
        // The search moves the mount itself: Follow pauses and comes back
        // after it. With the Moon, the pattern rides on its motion.
        let follow = followTask
        if following { resumeFollowAfterSearch = true }
        pauseFollow()
        session.searchFollowsMoon = !test
        searchStarted = Date()
        flowActive = .find
        searchTask = Task.detached { [weak self] in
            await hold?.value
            await follow?.value
            do {
                // Find (2026-12-16): no search if the Moon is in view already
                // (blurred counts); then the brightest of nine gathers it
                // into the frame for Orient Camera.
                let inView = test ? nil : try await session.moonInView(found: found)
                var outcome: MosaicSession.SearchOutcome?
                if inView == nil {
                switch pattern {
                case .spiral:
                    outcome = try await session.searchSpiral(
                        stepDeg: step, reachDeg: reach, referenceAltitudeDeg: refAlt,
                        found: found, cancelled: cancelled, sighted: sighted)
                case .raster where !test:
                    // Rows as single moves, the video watched (amendment 7).
                    outcome = try await session.searchSweep(
                        halfWidthDeg: reach, halfHeightDeg: reach * 0.6, rowSpacingDeg: 0.4,
                        found: found, cancelled: cancelled, sighted: sighted)
                case .raster:
                    // A fixed test target: stop-and-shoot, no tracking.
                    outcome = try await session.searchRaster(
                        halfWidthDeg: reach, halfHeightDeg: reach * 0.6, rowSpacingDeg: step,
                        captureStepDeg: step, referenceAltitudeDeg: refAlt,
                        found: found, cancelled: cancelled, sighted: sighted)
                }
                }
                var gathered: MosaicSession.GatherOutcome?
                if !test, !stop.value, inView != nil || outcome?.found == true {
                    gathered = try await session.gatherOnBrightest(cancelled: cancelled)
                }
                await MainActor.run {
                    self?.searchFinished(outcome, inViewAtStart: inView != nil, gathered: gathered, byOperator: saw.value)
                }
            } catch {
                await MainActor.run {
                    self?.say("Search failed: \(error)")
                    self?.searchEnded()
                }
            }
        }
    }

    private func searchFinished(
        _ outcome: MosaicSession.SearchOutcome?, inViewAtStart: Bool, gathered: MosaicSession.GatherOutcome?,
        byOperator: Bool
    ) {
        // A recentre superseded this search: it logs and keeps the mount.
        if recentring {
            searchEnded()
            return
        }
        let stops = outcome?.stops ?? 0
        let found: Bool
        if testMode {
            found = outcome?.found == true
            say(found ? "Target found after \(stops) stops." : "Search finished (\(stops) stops) without the target.")
        } else if let g = gathered, g.inView {
            found = true
            let how = inViewAtStart ? "The Moon was in view already" : "Found the Moon after \(stops) stops"
            say(
                how
                    + String(format: "; the brightest of nine %@ (light %.1f).", g.offsetArcsec == [0, 0] ? "kept it there" : "moved onto more of it", g.flux)
                    + " Focus now (Camera & coarse focus), then press Focused: Orient.")
        } else {
            found = false
            if inViewAtStart || outcome?.found == true {
                say("Sighted the Moon, but the brightest of nine found no Moon in its frames. Check the view and press Find again.")
            } else if byOperator {
                say("Marked in view after \(stops) stops, but no Moon in the frame; search stopped.")
            } else {
                say("Find: no Moon after \(stops) stops; back where it started. Check the spotting scope, then Find again.")
            }
        }
        if flowActive == .find { flowActive = nil }
        if found { flowDone.insert(.find) }
        logStepTime(.find, Date().timeIntervalSince(searchStarted), ok: found)
        recordStep("Find", started: searchStarted, ok: found, estimate: FlowStep.find.estimateSeconds)
        searchEnded()
        resumeFollowAfterSearch = false
        // Tracking on after every Find, found or not (2026-12-15: failed
        // ones left the mount still and the Moon drifted away).
        if !testMode {
            trackingWanted = true
            if !following { startFollow() }
        }
        // In view ties the encoders to the sky: Here happens by itself.
        if found && !testMode { here() }
    }
    private var resumeFollowAfterSearch = false
    private var searchStarted = Date()

    private func searchEnded() {
        searching = false
        searchTask = nil
        // A recentre holds `busy` ("Recentring") across the handover.
        if !recentring { busy = nil }
        sync()
    }

    /// Operator flag: the target is in view — stop the search here.
    func sawIt() {
        guard searching else { return }
        sawTarget.value = true
        say("Marked: target in view.")
    }

    /// Stop the running search, between stops (never mid-move).
    func stopSearch() {
        guard searching else { return }
        searchStop.value = true
        say("Stopping search.")
    }

    /// Click-to-recentre (ADR 0022): the operator clicked a spot in the live
    /// image. `fraction` is that spot from the frame's centre, each axis in
    /// −0.5…0.5 of the displayed image (x right, y down). It comes to the
    /// centre; nothing else (no new search). While following it is a nudge,
    /// so Undo takes it back. Offered once the camera is oriented.
    func recentre(fraction: CGSize) {
        guard let session, connected, calibrated else { return }
        let px = PixelOffset(
            x: Double(fraction.width) * Double(session.camera.info.width),
            y: Double(fraction.height) * Double(session.camera.info.height))
        if searching { stopSearch() }
        if following {
            session.followNudge(session.panSky(for: px))
            say("Recentring on the clicked point (Undo takes it back).")
        } else if busy == nil {
            say("Recentring on the clicked point.")
            perform("Recentring") { try await $0.recentre(pixelOffset: px) }
        }
    }

    /// Exposure steps, in milliseconds.
    static let exposures: [Double] = [
        0.1, 0.2, 0.3, 0.5, 0.7, 1, 1.5, 2, 3, 5, 7, 10, 15, 20, 30, 50, 70, 100, 150, 200, 300,
        500, 1000,
    ]

    func stepExposure(_ direction: Int) {
        let steps = Self.exposures
        exposureMs =
            direction > 0
            ? steps.first { $0 > exposureMs + 1e-9 } ?? steps[steps.count - 1]
            : steps.last { $0 < exposureMs - 1e-9 } ?? steps[0]
    }

    func stepGain(_ direction: Int) {
        gain = min(max(gain + 10 * direction, 0), 600)
    }

    /// Exposure and gain to the camera now (for the live view) and to the
    /// session (for its next step).
    private func applyCamera() {
        let (us, g) = (Int(exposureMs * 1000), gain)
        // Brightness changes the sharpness scale: a new best from here.
        bestFocus = 0
        focusAid.reset()
        focusHistory = []
        session?.setCamera(exposureUs: us, gain: g)
        guard let camera else { return }
        Task.detached { [weak self] in
            do {
                try camera.configure(exposureUs: us, gain: g)
            } catch {
                await MainActor.run { self?.say("Camera: \(error)") }
            }
        }
    }

    func toggleHold() {
        if holding {
            let hold = holdTask
            stopHold()
            // Unlocked: back to tracking if Track is on.
            if trackingWanted {
                Task { @MainActor [weak self] in
                    await hold?.value
                    guard let self, !self.holding, !self.following, self.busy == nil, self.connected else { return }
                    self.startFollow()
                }
            }
            return
        }
        // A hold still finishing its last move can't be restarted yet.
        guard let session, hereSet, busy == nil, holdTask == nil else { return }
        if following { pauseFollow() }
        holding = true
        say(
            session.aimOffset.x == 0 && session.aimOffset.y == 0
                ? "Holding on the Moon's centre." : "Holding at the panned aim.")
        let stop = Flag()
        holdStop = stop
        let wake = holdWake
        holdTask = Task.detached { [weak self] in
            // Ends between moves, never in one: a move cut short leaves the
            // mount going with nobody waiting for it.
            // The hand controller slow to answer: nothing is sent, and the
            // next try is 30 s on instead of 10 (2026-11-25: it stopped
            // answering under the Hold after a capture).
            var waiting = false
            while !stop.value {
                var ticks = 100
                do {
                    let tick = try await session.hold()
                    if tick == .waited {
                        ticks = 300
                        if !waiting {
                            await MainActor.run {
                                self?.say("Hold: the hand controller is slow to answer; sending nothing until it does.")
                            }
                        }
                    } else if waiting {
                        await MainActor.run { self?.say("Hold: the hand controller answers again.") }
                    }
                    waiting = tick == .waited
                } catch {
                    await MainActor.run { self?.say("Hold stopped: \(error)") }
                    break
                }
                for _ in 0..<ticks where !stop.value && !wake.value {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                wake.value = false
            }
            await MainActor.run {
                guard let self else { return }
                self.holding = false
                self.holdTask = nil
                self.sync()
            }
        }
    }

    /// Re-aims Hold at once (after a pan) instead of at its next 10 s tick.
    private let holdWake = Flag()

    /// GUI pan (2026-11-19): moves the view by a fraction of the frame,
    /// `fx` right and `fy` down, so the point there comes to the centre.
    /// With Here set it shifts Hold's aim and holds there (Calibrate starts
    /// from it too); before Here it is one bounded slew. Never the hand
    /// controller's arrow keys, which can run away.
    func pan(_ fx: Double, _ fy: Double) {
        guard let session, connected else { return }
        let px = PixelOffset(
            x: fx * Double(session.camera.info.width), y: fy * Double(session.camera.info.height))
        if following {
            // Follow: a nudge on top of tracking; it stays, and Undo returns.
            session.followNudge(session.panSky(for: px))
            runRecord?.nudges += 1
            return
        }
        if hereSet {
            let d = session.panSky(for: px)
            session.aimOffset = SkyOffset(x: session.aimOffset.x + d.x, y: session.aimOffset.y + d.y)
            say(
                String(
                    format: "Pan: aiming %.0f″ right, %.0f″ up of the Moon's centre.",
                    session.aimOffset.x, session.aimOffset.y))
            if holding {
                holdWake.value = true
            } else if busy == nil {
                toggleHold()
            }
        } else if busy == nil {
            perform("Panning") { try await $0.recentre(pixelOffset: px) }
        }
    }

    /// Back to aiming at the Moon's centre.
    func centreAim() {
        guard let session else { return }
        session.aimOffset = SkyOffset(x: 0, y: 0)
        say("Pan: back to the Moon's centre.")
        if holding { holdWake.value = true } else if busy == nil, hereSet { toggleHold() }
    }

    /// Asks Hold to end after any move in progress; `holdTask` finishes then.
    private func stopHold() {
        holding = false
        holdStop?.value = true
        // Hold tracks; releasing it stops the mount (a step's arm would too).
        if let mount, holdTask != nil {
            let hold = holdTask
            Task.detached {
                await hold?.value
                try? mount.stopTracking()
            }
        }
    }

    /// Clears a latched fault once the mount is still; the next step arms it.
    func resetFault() {
        guard let mount else { return }
        do {
            try mount.reset()
            say("Reset: the keys work again; the next step arms the mount.")
        } catch {
            say("Couldn't reset: \(error)")
        }
    }

    func here() {
        perform("Here", resumeHold: true) { try await $0.markHere() }
    }

    func calibrate() {
        perform("Orienting the camera", step: .orientCamera) { [weak self] s in
            let o = try await s.orientCamera()
            await self?.oriented(o.calibration, camera: s.camera.info.name)
        }
    }

    func findCentre() {
        perform("Finding the centre", step: .orientMoon, resumeHold: true) { [weak self] s in
            try await s.findCentre()
            await self?.centred(s)
        }
    }

    /// After coarse focus (2026-12-16): Orient Camera, then Orient Moon.
    func orientAfterFocus() {
        flowDone.insert(.cameraSettings)
        logFocus()
        perform("Orienting the camera, then finding the centre", step: .orientCamera, resumeHold: true) { [weak self] s in
            let o = try await s.orientCamera()
            await self?.oriented(o.calibration, camera: s.camera.info.name)
            await MainActor.run {
                self?.flowDone.insert(.orientCamera)
                self?.flowActive = .orientMoon
            }
            try await s.findCentre()
            await self?.centred(s)
            await MainActor.run { self?.flowDone.insert(.orientMoon) }
        }
    }

    /// Where the focus was left, for the log and the run's report (2026-12-21:
    /// a night's softness couldn't be told from its focus afterwards). The
    /// share of best is what compares between nights.
    private func logFocus() {
        guard let f = focusAid.summary() else {
            say("Focus: no settled sharpness readings to record.")
            return
        }
        say(
            String(
                format: "Focus: sharpness %.0f when Focused was pressed (median of the last %d settled frames), "
                    + "best %.0f: %.0f%% of best, at %.1f ms and gain %d.",
                f.now, f.samples, f.best, 100 * f.shareOfBest, exposureMs, gain))
    }

    /// Orient Camera's result: remembered for this camera, and compared with
    /// last time's (the clamp has no reference but the USB port's direction).
    private func oriented(_ m: CameraCalibration, camera name: String) {
        if let o = cameraOrientations[name], o.count == 4 {
            let last = CameraCalibration(a: o[0], b: o[1], c: o[2], d: o[3])
            let turn = remainder(m.rotationDeg - last.rotationDeg, 360)
            say(
                String(format: "The camera is turned %+.1f° from last time", turn)
                    + (m.mirrored != last.mirrored ? "; mirroring changed (the diagonal?)." : "."))
        }
        cameraOrientations[name] = [m.a, m.b, m.c, m.d]
    }

    /// Orient Moon's result: the spotting scope's offset, once per Track
    /// pressed before Find.
    private func centred(_ session: MosaicSession) async {
        guard let from = trackPointing, let to = try? await session.pointingNow() else { return }
        trackPointing = nil
        let o = session.spottingOffset(from: from, to: to)
        let name = session.camera.info.name
        var list = spottingOffsets[name] ?? []
        if let saved = spottingOffset,
            hypot(o.acrossArcmin - saved.offset.acrossArcmin, o.upArcmin - saved.offset.upArcmin) > 10
        {
            say(
                String(
                    format: "The spotting scope seems to have moved: tonight %.1f′ across, %.1f′ up against %.1f′, %.1f′ saved. Kept tonight's; the old values set aside.",
                    o.acrossArcmin, o.upArcmin, saved.offset.acrossArcmin, saved.offset.upArcmin))
            list = []
        }
        list.append([o.acrossArcmin, o.upArcmin])
        spottingOffsets[name] = Array(list.suffix(7))
        if let m = spottingOffset {
            say(
                String(
                    format: "Spotting scope offset tonight: %.1f′ across, %.1f′ up; saved: %.1f′, %.1f′ from %d night%@ (±%.1f′).",
                    o.acrossArcmin, o.upArcmin, m.offset.acrossArcmin, m.offset.upArcmin, m.nights,
                    m.nights == 1 ? "" : "s", m.spread))
        }
    }

    /// Auto-set (step 4): exposure and gain from the frame in view (best
    /// with the bright limb in it: Go to Limb).
    func autoSetExposure() {
        perform("Auto-set exposure") { [weak self] s in
            try await s.autoExposure()
            let (e, g) = (s.settings.exposureUs, s.settings.gain)
            await MainActor.run {
                self?.exposureMs = Double(e) / 1000
                self?.gain = g
            }
        }
    }

    /// Go to Limb or Go to Terminator (steps 4 and 7), then tracking on.
    func goTo(_ feature: MosaicSession.Feature) {
        perform("Going to the \(feature.rawValue)") { try await $0.goTo(feature) }
    }

    /// The catalogue's best crater for focusing now, for the button.
    var bestCrater: String? {
        guard siteSet else { return nil }
        return Craters.best(at: sessionNow, from: sessionSite)?.crater.name
    }

    /// Recheck after fine focus (step 8).
    func recheck() {
        perform("Rechecking", step: .recheck) { try await $0.recheck() }
    }

    private func applySurvey() {
        session?.setSurvey(exposureUs: Int(surveyExposureMs * 1000), gain: surveyGain)
    }

    /// The dark tiles, at the exposure and gain set now (turn them up for
    /// earthshine first).
    func startEarthshine() {
        guard let session else { return }
        let tiles = session.darkTilesToDo
        guard !tiles.isEmpty else { return }
        say("Earthshine: \(tiles.count) dark tiles at the current exposure and gain.")
        start(tiles: tiles)
    }


    func makePlan() {
        guard let session else { return }
        // Only round a found centre (2026-12-16): a plan round Here alone
        // was off the Moon's centre (2026-11-17: 3 rows high).
        if session.centreFit == nil {
            say("Plan needs the Moon's centre: run Orient Moon (or Focused: Orient) first.")
            return
        }
        do {
            try session.makePlan(allowWithoutCentre: true)
            // Tiles picked for Redo belong to the last plan: their ids mean
            // other tiles in this one (2026-11-25: two left from an earlier
            // run showed as bold frames beside the camera's).
            selected = []
            // A rehearsal's folder says so in its name too.
            let simulated = simulate || camera?.camera is SimCamera
            runFolder = folder.appendingPathComponent(
                stampedName(in: folder) { simulated ? $0 + "-simulated" : $0 })
            try FileManager.default.createDirectory(
                at: runFolder!, withIntermediateDirectories: true)
            runFolderOpen = true
            sync()
            flowDone.insert(.plan)
            say("Saving to \(runFolder!.path)")
            say(RunRecord.versionLine)
            let count = session.plan?.tiles.count ?? 0
            let need = Int64(count) * bytesPerTile()
            if let free = freeBytes(at: runFolder!) {
                var short = ""
                if need > free {
                    short = ". NOT ENOUGH SPACE: free some up before Start"
                    if let s = videoSecondsThatFit(count, free: free) {
                        short += String(format: ", or capture %.1f s of video per tile, which fits", s)
                    }
                }
                say(
                    String(
                        format: "Disk: this run needs about %.1f GB; %.1f GB free%@.",
                        Double(need) / 1e9, Double(free) / 1e9, short))
            }
        } catch {
            say("Plan failed: \(error)")
        }
    }

    /// The low-disk warning on screen, with the tiles Start was asked for;
    /// the operator can capture anyway (the estimate may be wrong).
    var diskWarning: String?
    private var diskWarningTiles: [Int]?
    /// The video per tile that fits the free space, offered on the warning.
    private(set) var diskFitSeconds: Double?

    /// Free space where `url` lives, in bytes.
    private func freeBytes(at url: URL) -> Int64? {
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
    }

    /// One tile's video: raw 8-bit frames at the camera's measured rate
    /// (2026-12-22: the ASI662MC's 108 a second, where 80 was assumed, put
    /// a whole Moon at 41 GB that needs 55), of which the sharpest
    /// `keepFraction` are saved.
    private func bytesPerTile() -> Int64 {
        let info = session?.camera.info
        let frame = Int64((info?.width ?? 1920) * (info?.height ?? 1080))
        return frame * Int64((framesPerSecond * videoSeconds * keepFraction).rounded(.up)) + 1_000_000
    }

    /// The camera's frame rate for the disk estimate (110 before one is connected).
    private var framesPerSecond: Double { session?.camera.info.framesPerSecond ?? 110 }

    /// The longest video per tile (to 0.5 s, at least 1 s) for which `tiles`
    /// tiles fit in `free` bytes with a tenth spare; nil if none does. The
    /// frames are oversampled and the best fifth are stacked, so a shorter
    /// video costs little (2026-11-17 blur budget).
    private func videoSecondsThatFit(_ tiles: Int, free: Int64) -> Double? {
        guard tiles > 0 else { return nil }
        let info = session?.camera.info
        let frame = Double((info?.width ?? 1920) * (info?.height ?? 1080))
        let perTile = Double(free) * 0.9 / Double(tiles) - 1_000_000
        let seconds = (perTile / (frame * framesPerSecond * keepFraction) * 2).rounded(.down) / 2
        return seconds >= 1 && seconds < videoSeconds ? seconds : nil
    }

    /// "Capture at N s per tile" on the low-disk warning: the shorter video
    /// (kept in Settings), then Start.
    func startShorter() {
        guard let s = diskFitSeconds else { return }
        say(String(format: "Video per tile: %.1f s (was %.1f s), to fit the free disk space.", s, videoSeconds))
        videoSeconds = s
        startDespiteDisk()
    }

    /// "Capture anyway" on the low-disk warning.
    func startDespiteDisk() {
        let tiles = diskWarningTiles
        diskWarning = nil
        diskWarningTiles = nil
        diskFitSeconds = nil
        start(tiles: tiles, checkDisk: false)
    }

    func start(tiles: [Int]? = nil, checkDisk: Bool = true) {
        // Busy: perform() wouldn't run it (and the run folder would stay open).
        guard let runFolder, busy == nil else { return }
        let toShoot =
            tiles?.count
            ?? tileStates.values.filter {
                if case .done = $0 { return false } else { return true }
            }.count
        // 2026-11-19: the disk filled mid-run and the last tiles were lost.
        var need = Int64(toShoot) * bytesPerTile()
        var free = freeBytes(at: runFolder)
        // Stacked videos that may go (2026-12-22): the capture then needs
        // room only for the videos not yet stacked, and the stacks.
        if let p = processor, p.keeping != .keep, p.available, p.mode != .off, !p.waitsForCapture {
            p.reserve = 4 * bytesPerTile() + 1_000_000_000
            need = min(need, p.reserve + Int64(toShoot) * 15_000_000)
            free = free.map { $0 + p.deletableBytes(beside: runFolder) }
        } else {
            processor?.reserve = 0
        }
        if checkDisk, let free, need > free {
            diskFitSeconds = videoSecondsThatFit(toShoot, free: free)
            let shorter = diskFitSeconds.map { String(format: ", capture %.1f s of video per tile instead of %.1f s (all the tiles fit)", $0, videoSeconds) } ?? ""
            let text = String(
                format:
                    "%d tiles need about %.1f GB, and only %.1f GB is free: about %d tiles would fit. Free some space (or pick another folder in Settings)%@, or capture anyway.",
                toShoot, Double(need) / 1e9, Double(free) / 1e9, Int(free / bytesPerTile()), shorter)
            say("Not enough disk space: " + text)
            diskWarningTiles = tiles
            diskWarning = text
            return
        }
        paused.value = false
        runFolderOpen = true
        captureTotal = toShoot
        captureDone = 0
        captureStarted = Date()
        // Until a tile finishes: the video plus a guess at the move and settle.
        finishAt = Date().addingTimeInterval(Double(captureTotal) * (videoSeconds + 8))
        let paused = self.paused
        let shouldContinue: @Sendable () -> Bool = { !paused.value }
        processor?.captureStarts(in: runFolder, site: sessionSite, tiles: toShoot)
        // Afterwards Hold re-centres on the Moon and keeps it there, ready
        // for another run without finding it again.
        perform(tiles == nil ? "Capturing" : "Redoing", step: .start, holdAfter: true) { [weak self] in
            try await $0.run(tiles: tiles, into: runFolder, shouldContinue: shouldContinue)
            await MainActor.run {
                guard let self else { return }
                // Done: show the mosaic.
                let states = Array(self.tileStates.values)
                let done = states.filter { if case .done = $0 { true } else { false } }.count
                let failed = states.filter { if case .failed = $0 { true } else { false } }.count
                let secs = Date().timeIntervalSince(self.captureStarted)
                self.runRecord?.captures.append(
                    RunRecord.Capture(
                        tiles: self.captureTotal, done: done, failed: failed, seconds: secs,
                        secondsPerTile: self.captureTotal > 0 ? secs / Double(self.captureTotal) : nil,
                        recordingSeconds: Double(done) * self.videoSeconds,
                        otherSeconds: max(0, secs - Double(done) * self.videoSeconds),
                        folder: runFolder.lastPathComponent))
                self.saveRunRecord()
                self.showPreviewRequest += 1
                self.makePreview { [weak self] in self?.savePreview(in: runFolder, redo: tiles != nil) }
            }
        }
    }

    /// The capture has ended, finished, stopped or failed.
    private func captureOver(_ folder: URL) {
        guard let processor else { return }
        processor.captureEnds(in: folder)
        guard processor.busy else { return }
        say("Capture done: Disconnect, and the scope is free to move. Stacking carries on.")
    }

    private func mosaicFinished(_ run: FieldProcessor.Run) {
        guard let r = run.result else { return }
        if let source = CGImageSourceCreateWithURL(r.picture as CFURL, nil) {
            mosaicImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        say("Mosaic finished: \(Self.measures(r)). Saved as \(run.folder.lastPathComponent)/field/\(r.picture.lastPathComponent).")
        mosaicReady += 1
    }

    /// "a point spreads to 2.3″, …" for the finished mosaic.
    static func measures(_ r: FieldProcessor.Result) -> String {
        var parts: [String] = []
        if let b = r.blurArcsec { parts.append(String(format: "a point spreads to %.1f″", b)) }
        if let c = r.clearArcsec { parts.append(String(format: "detail clear to %.1f″", c)) }
        if let s = r.seamPixels { parts.append(String(format: "seams meet to %.2f px", s)) }
        parts.append("\(r.tilesPlaced) tiles lined up")
        if !r.leftOut.isEmpty { parts.append("left out: \(r.leftOut.map(String.init).joined(separator: ", "))") }
        return parts.joined(separator: ", ")
    }

    func pause() {
        paused.value = true
        say("Pausing after this tile.")
    }

    /// Stops everything: the mount, a running search (2026-12-12: Stop halted
    /// the move but the raster went on to its next row) and the capture,
    /// after this tile.
    func stop() {
        paused.value = true
        if searching { stopSearch() }
        try? mount?.stop()
        say("Stop.")
    }

    func redoSelected() {
        guard !selected.isEmpty else { return }
        let tiles = selected.sorted()
        selected = []
        start(tiles: tiles)
    }

    /// Keeps the preview shown at the end of a capture in the run folder
    /// (preview.png; a redo's as preview-redo-HH-mm.png), to set beside the
    /// stitch later: it places tiles where they were aimed, so a tile the
    /// mount left short shows up offset in it.
    private func savePreview(in folder: URL, redo: Bool) {
        guard let image = previewImage else { return }
        let f = DateFormatter()
        f.dateFormat = "HH-mm"
        let url = folder.appendingPathComponent(redo ? "preview-redo-\(f.string(from: Date())).png" : "preview.png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            say("Couldn't save the preview.")
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        if CGImageDestinationFinalize(dest) {
            say("Preview saved as \(url.lastPathComponent).")
        } else {
            say("Couldn't save the preview.")
        }
    }

    /// The preview, made off the main thread (lining up the tiles takes a
    /// few seconds, up to half a minute for the ASI662's 60 tiles on the
    /// laptop); `then` runs once it's shown.
    func makePreview(then: (@MainActor () -> Void)? = nil) {
        guard let session, let plan = session.plan else { return }
        let (stacks, states, sun) = (session.stacks, session.states, session.sunInPlan())
        say("Preview: lining the tiles up by their overlaps…")
        Task.detached(priority: .userInitiated) {
            let preview = MosaicPreview.make(plan: plan, stacks: stacks, states: states, sun: sun)
            let image = Imaging.preview(preview)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.preview = preview
                self.previewImage = image
                self.reportPreview(preview, tiles: plan.tiles.count)
                then?()
            }
        }
    }

    private func reportPreview(_ preview: MosaicPreview, tiles: Int) {
        let flagged = preview.missing.count + preview.failed.count + preview.soft.count
        say(
            flagged == 0
                ? "Preview: all \(tiles) tiles look good."
                : "Preview: \(preview.missing.count) missing, \(preview.failed.count) failed, \(preview.soft.count) soft. Select them and press Redo."
        )
        var redo = Set(preview.missing + preview.failed + preview.soft)
        if let r = preview.registration {
            let taken = preview.rects.count - preview.missing.count - preview.failed.count
            let limb = r.limbPlaced.isEmpty ? "" : ", \(r.limbPlaced.count) by the limb"
            say("Preview: \(r.placed.count) of \(taken) tiles lined up by their overlaps\(limb).")
        }
        if let c = preview.coverage {
            let rough = c.limbFitted ? "" : " (the limb couldn't be fitted: a rough check)"
            if c.gaps.isEmpty {
                say("Preview: the sunlit Moon is all covered\(rough).")
            } else {
                let near = Array(Set(c.gaps.prefix(3).flatMap(\.tiles))).sorted()
                say(
                    String(
                        format: "Preview: %.1f%% of the sunlit Moon not covered (red), near tiles %@%@. Select them and press Redo, or run again.",
                        100 * c.gapFraction, near.map(String.init).joined(separator: ", "), rough))
                redo.formUnion(near)
            }
        }
        selected = redo
    }

    // MARK: - Updates

    private func handle(_ event: MosaicEvent) {
        switch event {
        case .message(let m): say(m)
        case .tile(let id, let state):
            tileStates[id] = state
            // What the capture is doing right now, under "Capturing…".
            switch state {
            case .moving:
                stepDetail = "Tile \(id): moving to it"
                if let runFolder { processor?.tileStarts(id, in: runFolder) }
            case .capturing: stepDetail = String(format: "Tile %d: recording %.0f s of video", id, videoSeconds)
            default: break
            }
            switch state {
            case .done, .failed:
                guard finishAt != nil else { break }
                captureDone += 1
                let perTile = Date().timeIntervalSince(captureStarted) / Double(captureDone)
                finishAt = Date().addingTimeInterval(
                    perTile * Double(max(captureTotal - captureDone, 0)))
            default: break
            }
            if case .failed(let why) = state { say("Tile \(id) failed: \(why)") }
        case .search(let p):
            // A new search: tell the simulator where it runs on the sky.
            if p.startTime != searchProgress?.startTime, simulator.attached {
                let c = cos(p.altitudeDeg * .pi / 180)
                let xs = p.pattern.map { $0[0] * c * 3600 }, ys = p.pattern.map { $0[1] * 3600 }
                if let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() {
                    simulator.noteSearch(box: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
                }
            }
            searchProgress = p
        case .detail(let d): stepDetail = d
        case .saved(let id, let url, let frames, let captured):
            processor?.saved(id, video: url, frames: frames, captured: captured, at: sessionNow)
        }
    }

    private func sync() {
        guard let session else { return }
        plan = session.plan
        let outline = session.plan == nil ? [] : (session.litOutlineInPlan() ?? [])
        if outline != planOutline { planOutline = outline }
        tileStates = session.states
        hereSet = session.here != nil
        calibrated = session.calibration != nil
        centreFound = session.centreFit != nil
        darkTiles = session.darkTilesToDo.count
    }

    /// The Moon map in the plan's pixels: the estimate once Here is set,
    /// with the simulator's truth beside it (or alone before Here).
    private func updateMoonMap() {
        guard let session else {
            if moonMap != nil { moonMap = nil }
            return
        }
        let t = session.now
        // As the camera sees it once oriented; before that, the sky as seen
        // by eye (x along azimuth, up up), like the simulator's sky view.
        let m = session.calibration ?? {
            let k = 1 / session.imageMap.arcsecPerPixel
            return CameraCalibration(a: -k, b: 0, c: 0, d: k)
        }()
        let (w, h) = session.frameSize
        func px(_ s: SkyOffset) -> PixelOffset {
            let p = m.image(for: s)
            return PixelOffset(x: -p.x, y: -p.y)
        }
        let axes = (simulator.attached ? simulator.mountAxesDeg : nil) ?? positionDeg
        guard let aim = axes.flatMap({ session.skyOffset(axes: $0, at: t) }) else {
            if moonMap != nil { moonMap = nil }
            aimTrail = []
            aimTrailTimes = []
            return
        }
        if session.here?.time != aimTrailHere {
            aimTrail = []
            aimTrailTimes = []
            aimTrailHere = session.here?.time
        }
        // While simulating, the map shows the truth: the simulated Moon, the
        // camera's real frame and path, and where the app's model puts the
        // Moon. With the real mount, the model's Moon and frame.
        let truth: SkyOffset? =
            simulator.attached && simulator.footprint.count == 4
            ? SkyOffset(x: simulator.pointing.x, y: simulator.pointing.y) : nil
        let now = truth ?? aim
        let wall = Date()
        if let last = aimTrail.last, hypot(last.x - now.x, last.y - now.y) < 0.02 * Double(w) * m.arcsecPerPixel {
        } else {
            aimTrail.append(now)
            aimTrailTimes.append(wall)
        }
        if let k = aimTrailTimes.firstIndex(where: { wall.timeIntervalSince($0) < 60 }), k > 0 {
            aimTrail.removeFirst(k)
            aimTrailTimes.removeFirst(k)
        }
        // A frame in the camera's pixels, centred on `c`, turned onto the map
        // (square to it once oriented).
        func frame(at s: SkyOffset) -> [PixelOffset] {
            let (hw, hh) = (Double(w) / 2, Double(h) / 2)
            let imageMap = session.imageMap
            return [(-hw, -hh), (hw, -hh), (hw, hh), (-hw, hh)].map { u, v in
                // The point at pixel (u, v) of a frame aimed at s: on the sky
                // it is s − M⁻¹(u, v) (the image moves against the pointing),
                // top left first. The map is the guess, last night's or
                // tonight's orientation, all read the same way since
                // 2026-12-16.
                let d = imageMap.sky(for: PixelOffset(x: u, y: v))
                return px(SkyOffset(x: s.x - d.x, y: s.y - d.y))
            }
        }
        let frameNow =
            truth != nil ? simulator.footprint.map { px(SkyOffset(x: $0.x, y: $0.y)) } : frame(at: aim)
        // The model's Moon centre, from the camera's true place less its aim
        // as the app reckons it.
        // Only while the camera is still: the simulator's place and the
        // mount's axes are read at slightly different moments, and during a
        // move at 1.5°/s that put the model's Moon degrees off for a moment
        // (2026-11-22: the map zoomed far out near the survey's end). While
        // moving (more than 1% of a frame in a tick), the last still value
        // holds.
        var modelMoon = lastModelMoon
        if let truth {
            let still = lastTruth.map { hypot(truth.x - $0.x, truth.y - $0.y) < 0.01 * Double(w) * m.arcsecPerPixel } ?? false
            if still || lastModelMoon == nil {
                modelMoon = px(SkyOffset(x: truth.x - aim.x, y: truth.y - aim.y))
                lastModelMoon = modelMoon
            }
            lastTruth = truth
        } else {
            modelMoon = nil
            lastModelMoon = nil
            lastTruth = nil
        }
        let moon = session.moonInImage(at: t, map: m)
        func unit(_ p: PixelOffset) -> PixelOffset {
            let n = max(hypot(p.x, p.y), 1e-12)
            return PixelOffset(x: p.x / n, y: p.y / n)
        }
        let map = MoonMap(
            radiusPx: moon.radiusPx, outline: moon.outline, north: moon.north, frame: frameNow, modelMoon: modelMoon,
            trail: aimTrail.map(px), aimSky: aim, radiusArcsec: moon.radiusPx * m.arcsecPerPixel,
            frameWidth: w, frameHeight: h, oriented: session.calibration != nil,
            centred: session.hereCentred, surveyReachRadii: session.settings.surveyReach, azAxis: unit(px(SkyOffset(x: 1, y: 0))),
            altAxis: unit(px(SkyOffset(x: 0, y: 1))))
        if map != moonMap { moonMap = map }
    }

    private func poll() {
        let working = processor?.busy ?? false
        if processingAwake.isOn != working { processingAwake.isOn = working }
        if Date().timeIntervalSince(paletteCheckedAt) > 60 { updatePalette() }
        guard let mount else { return }
        if let s = try? mount.status() {
            mountState = s.state
            altitude = s.altitudeDeg
            positionDeg = s.positionsDeg
            mountTrackingRates = s.tracking
            savingNow = session?.saving.now.map { ($0.purpose.text, $0.purpose.isProduct, $0.frames) }
            moveProgress = nil
            if let m = session?.motion.current, let p = s.positionsDeg, abs(m.to - m.from) > 0.3 {
                var done = p[m.axis] - m.from
                done -= 360 * (done / 360).rounded()
                let f = min(max(done / (m.to - m.from), 0), 1)
                let elapsed = Date().timeIntervalSince(m.started)
                let eta = f > 0.05 ? elapsed * (1 - f) / f : nil
                moveProgress = (f, eta, abs(m.to - m.from), m.axis == 0 ? "azimuth" : "altitude")
            }
            undoDepth = session?.follow.undoDepth ?? 0
            if let b = s.battery { checkBattery(b) }
            latchedReason = s.state == "FaultLatched" ? (s.lastFault?.detail ?? "a fault") : nil
            for m in s.messages { say(m) }
            checkLink(s)
        }
    }

    /// Warns once each time the battery's level byte falls to 1, and sounds
    /// once at 0: on 2026-11-09 it read 2, then 1 for the last hours before
    /// the mount went flat.
    private func checkBattery(_ b: MountSession.Battery) {
        let before = battery?.level
        battery = b
        // Status is asked often; the battery is read every 30 s.
        let readAt = Date().addingTimeInterval(-Double(b.ageMs) / 1000)
        if lastBatteryReadAt.map({ abs(readAt.timeIntervalSince($0)) > 2 }) ?? true {
            lastBatteryReadAt = readAt
            gauge.add(.init(at: readAt, volts: b.volts, charging: b.state == 2))
            batterySummary = gauge.summary
        }
        guard let before, b.level < before else { return }
        let volts = String(format: "%.2f V", b.volts)
        if b.level <= 0 {
            say("ALARM: the mount's battery is nearly flat (\(volts)). Finish up or plug in the charger.")
            NSSound(named: "Sosumi")?.play()
        } else if b.level == 1 {
            say("The mount's battery is getting low (\(volts)).")
        }
    }

    /// Raises the alarm when the hand controller stops answering: the link
    /// is lost, or idle reads (every 2 s, or 4 a second once armed) stop
    /// coming. Reads pause during the app's own moves, so those don't count.
    private func checkLink(_ s: MountSession.Status) {
        let idle = ["ConnectedReadOnly", "Armed", "FaultLatched"].contains(s.state)
        let alarm: LinkAlarm? =
            if s.linkLost { .lost }
            else if idle, let age = s.positionsAgeMs, age > 8000 { .slow(seconds: age / 1000) }
            else { nil }
        switch (linkAlarm, alarm) {
        case (nil, let new?):
            linkAlarm = new
            say("ALARM: \(new.text)")
            alarmBeeps?.invalidate()
            NSSound(named: "Sosumi")?.play()
            alarmBeeps = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
                NSSound(named: "Sosumi")?.play()
            }
        case (.slow?, .lost):
            linkAlarm = .lost
            say("ALARM: \(LinkAlarm.lost.text)")
        case (.slow?, .slow?):
            linkAlarm = alarm
        case (.slow?, nil):
            // Answering again: the reads were only held up.
            linkAlarm = nil
            silenceAlarm()
            say("The hand controller is answering again.")
        default:
            break
        }
    }

    func silenceAlarm() {
        alarmBeeps?.invalidate()
        alarmBeeps = nil
    }

}

/// The two attended search patterns (ADR 0022).
enum SearchPattern: String, CaseIterable {
    case spiral, raster
}

/// The minimal, attended motion profile (ADR 0022 §1). With the operator
/// present (hands on the clutches and power — layer 1) and the Celestron
/// firmware limits (layer 2), the layer-3 motion-integrity interlocks are
/// omitted: they were faulting *legitimate* attended motion — the
/// backlash-canceling approach overshoot tripped OppositeMotion on about
/// half of the first-night tile moves. We keep the positional/comms guards
/// that don't impede the work (the altitude envelope, the command/ack/goto
/// deadlines, the goto tolerance), which stay at their defaults.
///
/// - `max_goto_deg` 3°: a raster's jump to its first corner is ~2.3°; gotos
///   self-terminate and the mount is slow, so a few seconds of travel per leg
///   is fine. (Was 1°, which refused the raster.)
/// - `motion_deg_s` 0.3: OppositeMotion/UnexpectedMotion ignore a slow
///   settling or backlash reversal (the −0.134°/s first-night trip); a real
///   runaway at the jog speed (≤1°/s) still faults.
/// - `overspeed_fraction` 2.0: the anti-backlash slack take-up may briefly
///   outrun the commanded rate without faulting.
/// - `min_observed_fraction` 0.1: a reversal leg whose travel is eaten by
///   gear slack is not read as a stall.
/// The attended, operator-present motion profile (ADR 0022 §1). The equipment
/// is slow and can't damage itself at jog speed, and the operator is standing
/// by with hands on the clutches and the power. So the layer-3 interlocks are
/// off (they faulted legitimate motion), and the per-goto distance cap is a
/// full turn — effectively no limit — so a search sweeps as wide as asked in
/// one self-terminating move. Every goto still ends itself at its target.
/// Attended operation (ADR 0022 amendment 4): the operator watches the
/// mount, so missed feedback and the altitude envelope never stop a run.
/// Feedback may lag up to 10 s (hand-controller stalls), the altitude
/// envelope is the whole sky, and what faults remain clear themselves
/// (`MosaicSession.recoverFromFault`).
private var attendedSafety: [String: Any] {
    [
        "min_altitude_deg": -90.0,
        "max_altitude_deg": 90.0,
        "imu_max_age_ms": 10_000,
        "send_deadline_ms": 10_000,
        "ack_deadline_ms": 10_000,
        "max_goto_deg": 360.0,
        "motion_deg_s": 0.3,
        "overspeed_fraction": 2.0,
        "min_observed_fraction": 0.1,
    ]
}

/// Wrap degrees to −180…180 (the app can't see MoonMosaicCore's own copy).
private func wrap180app(_ d: Double) -> Double {
    let x = d.truncatingRemainder(dividingBy: 360)
    if x > 180 { return x - 360 }
    if x < -180 { return x + 360 }
    return x
}

enum LinkAlarm: Equatable {
    case slow(seconds: Int)
    case lost

    var text: String {
        switch self {
        case .slow(let seconds):
            "The hand controller hasn't answered for \(seconds) s. If the mount is moving and its keys don't stop it, cut the mount's power now."
        case .lost:
            "The hand controller stopped answering. If the mount is moving, cut its power now. Then Disconnect, unplug and re-plug the hand controller's USB, power the mount on and Connect."
        }
    }
}

/// Grey images for the screen.
enum Imaging {
    /// The preview: grey, with the sunlit Moon no tile covers in red.
    static func preview(_ p: MosaicPreview) -> CGImage? {
        guard p.width > 0, p.height > 0 else { return nil }
        var rgb = [UInt8](repeating: 0, count: p.width * p.height * 3)
        let mask = p.coverage?.mask
        for i in 0..<(p.width * p.height) {
            let v = UInt8(max(0, min(255, p.pixels[i] * 255)))
            if mask?[i] == true {
                (rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2]) = (220, 30, 30)
            } else {
                (rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2]) = (v, v, v)
            }
        }
        guard let provider = CGDataProvider(data: Data(rgb) as CFData) else { return nil }
        return CGImage(
            width: p.width, height: p.height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: 3 * p.width,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    static func image(fromFrame f: Frame) -> CGImage? {
        // 4× binned for speed.
        let (w, h) = (f.width / 4, f.height / 4)
        var out = [UInt8](repeating: 0, count: w * h)
        f.pixels.withUnsafeBufferPointer { p in
            for y in 0..<h {
                for x in 0..<w {
                    var s = 0
                    for dy in 0..<4 {
                        let row = (4 * y + dy) * f.width + 4 * x
                        s += Int(p[row]) + Int(p[row + 1]) + Int(p[row + 2]) + Int(p[row + 3])
                    }
                    out[y * w + x] = UInt8(s / 16)
                }
            }
        }
        return gray(width: w, height: h, bytes: out)
    }

    /// A colour camera's raw frame in colour, 4× binned: each 4×4 block's red,
    /// green and blue cells averaged, then balanced so grey looks grey (the
    /// sensor is less sensitive in red and blue: about 0.75 and 0.6 of green).
    static func colourImage(fromFrame f: Frame, bayerPattern: Int) -> CGImage? {
        let (w, h) = (f.width / 4, f.height / 4)
        guard w > 0, h > 0 else { return nil }
        // Which cell of each 2×2 is red and which blue (RG/GB, BG/GR, GR/BG, GB/RG).
        let redCell = [0, 3, 1, 2][min(max(bayerPattern, 0), 3)]
        let blueCell = 3 - redCell
        let gains: [Double] = [1 / 0.75, 1, 1 / 0.6]
        var out = [UInt8](repeating: 0, count: w * h * 4)
        f.pixels.withUnsafeBufferPointer { p in
            for y in 0..<h {
                for x in 0..<w {
                    var sum = [0, 0, 0]
                    var n = [0, 0, 0]
                    for dy in 0..<4 {
                        let row = (4 * y + dy) * f.width + 4 * x
                        for dx in 0..<4 {
                            let cell = (dy & 1) * 2 + (dx & 1)
                            let c = cell == redCell ? 0 : cell == blueCell ? 2 : 1
                            sum[c] += Int(p[row + dx])
                            n[c] += 1
                        }
                    }
                    let i = (y * w + x) * 4
                    for c in 0..<3 {
                        out[i + c] = UInt8(min(255, Double(sum[c]) / Double(max(n[c], 1)) * gains[c]))
                    }
                    out[i + 3] = 255
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// A crop at full resolution, or 2× binned for a colour camera (so its
    /// Bayer pattern doesn't show).
    static func image(crop f: Frame, binned: Bool) -> CGImage? {
        guard binned else { return gray(width: f.width, height: f.height, bytes: f.pixels) }
        let (w, h) = (f.width / 2, f.height / 2)
        var out = [UInt8](repeating: 0, count: w * h)
        f.pixels.withUnsafeBufferPointer { p in
            for y in 0..<h {
                for x in 0..<w {
                    let i = 2 * y * f.width + 2 * x
                    out[y * w + x] = UInt8(
                        (Int(p[i]) + Int(p[i + 1]) + Int(p[i + f.width]) + Int(p[i + f.width + 1]))
                            / 4)
                }
            }
        }
        return gray(width: w, height: h, bytes: out)
    }

    static func image(width: Int, height: Int, values: [Float]) -> CGImage? {
        gray(
            width: width, height: height,
            bytes: values.map { UInt8(max(0, min(255, $0 * 255))) })
    }

    static func gray(width: Int, height: Int, bytes: [UInt8]) -> CGImage? {
        guard width > 0, height > 0,
            let provider = CGDataProvider(data: Data(bytes) as CFData)
        else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// A flag shared with the background run: pause and stop set it.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// The Moon map (the plan's panel): the Moon as the camera shows it, the
/// camera's frame now and its path, in the plan's pixels from the Moon's
/// centre. While simulating, the true frame too.
struct MoonMap: Equatable {
    var radiusPx: Double
    var outline: [PixelOffset]
    /// Lunar north on the limb (the axis runs from the centre through it).
    var north: PixelOffset
    /// The estimated frame (from Here), corners in order from the top left.
    var frame: [PixelOffset]
    /// While simulating, the map is the truth (the simulated Moon, the real
    /// frame) and this is where the app's model puts the Moon's centre;
    /// the plan's tiles are aimed from it.
    var modelMoon: PixelOffset?
    var trail: [PixelOffset]
    /// The aim from the Moon's centre on the sky (″), and the Moon's radius.
    var aimSky: SkyOffset
    var radiusArcsec: Double
    var frameWidth: Int
    var frameHeight: Int
    /// Calibrated, rather than turned by the focal-length guess.
    var oriented: Bool
    /// Here is the Moon's centre; before Orient Moon it is only some point
    /// on the Moon, so the aim is good to about a radius.
    var centred: Bool
    /// How far Orient Moon's survey reaches from Here (Moon radii).
    var surveyReachRadii: Double
    /// Which way increasing azimuth and altitude run on the map (unit
    /// vectors in its pixels, y down).
    var azAxis: PixelOffset
    var altAxis: PixelOffset
}

/// A new folder or file name in `dir` by the local time to the minute
/// ("2026-11-25_20-03"), with the seconds only when that's taken
/// ("2026-11-25_20-03-13"). Local, so it matches the clock and the log
/// (2026-11-26: the UTC names matched no time anyone sees); 24-hour, so the
/// names sort by time.
func stampedName(in dir: URL, at date: Date = Date(), _ name: (String) -> String = { $0 }) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    let free = { (n: String) in !FileManager.default.fileExists(atPath: dir.appendingPathComponent(n).path) }
    f.dateFormat = "yyyy-MM-dd_HH-mm"
    if case let n = name(f.string(from: date)), free(n) { return n }
    f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    let stamp = f.string(from: date)
    if case let n = name(stamp), free(n) { return n }
    var i = 2
    while !free(name("\(stamp)-\(i)")) { i += 1 }
    return name("\(stamp)-\(i)")
}
