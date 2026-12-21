// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The mount session library, built by scripts/mount-ffi-lib.sh (ADR 0019).
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let library = root.appendingPathComponent("../../rust/target/universal/release").standardized.path

let package = Package(
    name: "MoonMosaic",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MoonMosaicCore", targets: ["MoonMosaicCore"]),
        .executable(name: "MoonMosaic", targets: ["MoonMosaic"]),
        .executable(name: "MoonMosaicSynth", targets: ["MoonMosaicSynth"]),
        .executable(name: "MoonMosaicRehearse", targets: ["MoonMosaicRehearse"]),
        .executable(name: "MoonMosaicReplay", targets: ["MoonMosaicReplay"]),
        .executable(name: "MoonMosaicSoak", targets: ["MoonMosaicSoak"]),
    ],
    targets: [
        // The Rust adapter's C interface (rust/crates/mount-ffi).
        .systemLibrary(name: "CCwbMount", path: "Sources/CCwbMount"),
        // Mount session, Moon and Sun positions, planning, camera: all tested.
        .target(
            name: "MoonMosaicCore",
            dependencies: ["CCwbMount"],
            linkerSettings: [
                .unsafeFlags(["-L", library]),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        // The SwiftUI app: big buttons, night and day palettes.
        .executableTarget(name: "MoonMosaic", dependencies: ["MoonMosaicCore"]),
        // A synthetic session for testing scripts/moon-process.sh.
        .executableTarget(name: "MoonMosaicSynth", dependencies: ["MoonMosaicCore"]),
        // The test runner: the flow on the simulator for many seeded scenarios.
        .executableTarget(name: "MoonMosaicRehearse", dependencies: ["MoonMosaicCore"]),
        // The field preview rebuilt from a run's saved tiles, to check it
        // against the desktop stitch.
        .executableTarget(name: "MoonMosaicReplay", dependencies: ["MoonMosaicCore"]),
        // The real camera streaming as in a capture while the field
        // processing stacks and stitches a run captured before: does the
        // processing cost camera frames?
        .executableTarget(name: "MoonMosaicSoak", dependencies: ["MoonMosaicCore"]),
        .testTarget(name: "MoonMosaicCoreTests", dependencies: ["MoonMosaicCore"]),
    ]
)
