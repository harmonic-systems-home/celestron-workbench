# Architecture decision records

Each ADR records one decision, why it was made, and what it costs. To change a decision, add a new ADR that supersedes the old one; don't rewrite history.

| ADR | Decision | Status |
|---|---|---|
| [0001](0001-timestamp-domains.md) | Timestamps stay in their own clock domains | Accepted |
| [0002](0002-coordinate-frames.md) | Coordinate frames, units and quaternion convention | Accepted |
| [0003](0003-storage.md) | SQLite via rusqlite, single writer, append-only raw data | Accepted |
| [0004](0004-network-transport.md) | Framed JSON over TCP on local Wi-Fi | Accepted |
| [0005](0005-mount-safety.md) | Mount safety state machine and interlocks | Accepted |
| [0006](0006-phone-owns-session.md) | The phone starts and owns a recording session | Accepted |
| [0007](0007-step-and-settle-measurement.md) | Mount characterization uses step-and-settle and hold tests | Accepted |
| [0008](0008-bench-analysis.md) | Bench analysis is deterministic, configured in TOML, and starts with stationary metrics | Accepted |
| [0009](0009-characterize-on-the-scope.md) | The phone is characterized on the scope, not on a bench fixture | Accepted |
| [0010](0010-celestron-discovery.md) | Read-only Celestron discovery through the hand controller's serial port | Accepted |
| [0011](0011-hand-controller-time-and-location.md) | Setting the hand controller's time and location | Accepted |
| [0012](0012-session-site.md) | Each session records where it took place | Accepted |
| [0013](0013-mount-runner.md) | The Celestron motion adapter and the interactive mount runner | Accepted |
| [0014](0014-goto-by-motor-position.md) | Gotos by motor position | Accepted |
| [0015](0015-daytime-optical-check.md) | A daytime optical check against a terrestrial target | Accepted |
| [0016](0016-other-controllers.md) | Other controllers on the mount | Accepted |
| [0017](0017-mount-report.md) | The Phase 2 mount report | Accepted |
| [0018](0018-aux-bus-listener.md) | A listen-only AUX bus monitor, as a Mac app | Accepted |
| [0019](0019-moon-mosaic-app.md) | A Moon mosaic app driven by motor positions | Accepted |
| [0020](0020-gps-replies-test.md) | Testing whether the hand controller takes GPS replies | Accepted |
| [0021](0021-moon-centre-by-survey.md) | Finding the Moon's centre by survey, and earthshine tiles | Proposed |
| [0022](0022-attended-moon-acquisition.md) | Attended Moon acquisition, camera-closed-loop | Proposed |
| [0023](0023-moon-stacker.md) | Our own stacker for the Moon mosaics | Accepted |
| [0024](0024-moon-stitcher.md) | Our own stitcher for the Moon mosaics | Accepted |
| [0025](0025-moon-finisher.md) | Finishing the Moon mosaics in Rust | Accepted |
| [0026](0026-sharpness-in-the-field.md) | A sharpness figure from the capture itself | Accepted |
| [0027](0027-moon-coordinates.md) | Placing a mosaic on the Moon by its craters | Accepted |
| [0028](0028-processing-in-the-app.md) | Stacking and stitching in the app, beside the capture | Proposed |
