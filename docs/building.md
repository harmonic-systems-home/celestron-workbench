# Building and testing

Everything here runs without a phone or a mount. Nothing in the repo can move a mount yet.

## Requirements

- macOS with Xcode 16 or later (Swift 6, `swift format`)
- Rust via [rustup](https://rustup.rs). The pinned toolchain in `rust/rust-toolchain.toml` installs itself on first use.
- Optional: `exiftool` (`brew install exiftool`) so the privacy check can inspect images

After cloning:

```sh
git config core.hooksPath .githooks   # pre-commit privacy check
```

## Rust (Mac side)

```sh
cd rust
cargo fmt --all --check
cargo clippy --all-targets -- -D warnings
cargo test
```

`cargo test` includes:

- **Schema conformance** (`crates/protocol/tests/examples.rs`): every file in `schemas/protocol/examples/valid/` passes the JSON Schema and round-trips through the Rust types unchanged; every file in `invalid/` fails.
- **Migration tests** (`crates/storage/tests/migrations.rs`): every migration applies to an empty database; constraints, foreign keys and append-only triggers work; every file in `schemas/sql/` is registered.
- **Repository tests** (`crates/storage/tests/ingest.rs`): sessions created and resumed, sequence gaps holding the acknowledgement until filled, resent and conflicting duplicates, refused batches, values stored bit-exactly with `NULL` for unavailable fields, `bye` and incomplete sessions, and an export → import round trip that reproduces the session byte for byte.
- **Network tests** (`crates/receiver/tests/network.rs`): a synthetic phone streams to a real receiver on loopback through dropped connections, corrupted frames, malformed batches, a receiver restart mid-session, a second phone claiming the session, protocol errors, and a one-slot writer queue. Each test checks the stored session is complete.
- **Clock fit tests** (`crates/storage/tests/clockfit.rs`): offset and drift recovered through Wi-Fi-like delays, and a constant one-way delay staying inside the reported uncertainty. The network tests also check a live exchange over loopback.
- **Analysis golden tests** (`crates/analysis/tests/golden.rs`): synthetic sessions with known answers (zero motion, bias and drift, known rotations, missing data, heading wrap, quaternion sign) and byte-identical reports.
- **Mount safety suite** (`crates/mount-sim/tests/safety.rs`): every injected fault stops the simulated mount or latches with a cut-power alert, plus a randomized search over 1,000 fault combinations (ADR 0005). Run it alone with `cargo test -p cwb-mount-sim`.
- **Moon stacker** (`crates/moon-stack/tests/seeing.rs`): a made-up cratered tile seen through moving, distorting, unevenly sharp air comes back close to the truth, closer with local alignment than without, in its own colours, the same every time; a tile of sky is averaged as it is (ADR 0023).
- **Moon stitcher** (`crates/moon-stitch/tests/mosaic.rs`): a made-up Moon cut into twelve tiles, each aimed a little wrong, turned, distorted and of its own brightness, goes back together without holes, closer to the truth with the distortion shared out than with rigid tiles (ADR 0024).
- **Moon finisher** (`crates/moon-finish/tests/half_moon.rs`): a made-up half Moon is turned until its bright limb points where it should, its sky made black and its JPEG sharpened no further than its noise allows; a near-full one is left as it is (ADR 0025).
- **Celestron discovery** (`crates/celestron-discovery/tests/`): every sendable command is a documented read-only query (no motion, setters, location or time), replies decode as the protocol document's examples, and discovery against the simulated hand controller passes when healthy and fails or warns on a missing motor, silence, tracking on, another model or a moving mount (ADR 0010).
- **Hand controller time and location** (`crates/celestron-setup/tests/`): set time and set location bytes match the documented layout, local time and daylight saving come from the time zone, coordinates round to whole arcseconds, read-back confirms or reports a drifting clock, a forgotten setting or silence, anti-backlash bytes follow libnexstar and every set is read back, only time, location and anti-backlash commands can be sent, and coordinates never appear in `Debug` or error text (ADR 0011).
- **Session sites** (`crates/storage/tests/ingest.rs`, shared examples): a site is stored once, an inconsistent one is refused, it survives export and import, the session list shows the latest environment, and `Debug` hides coordinates (ADR 0012).
- **Mount motion** (`crates/mount-celestron/tests/`, `crates/mount-core/tests/imu.rs`, `crates/mount-runner/tests/`): every transaction the adapter can produce is a documented slew or stop; a move is acknowledged, runs and stops on the simulated hand controller; a dropped link is reported and stops still go out; dropping the adapter stops both axes; preparation turns tracking off; the phone-to-mount axis conversion holds at any roll; the runner measures the raw gyroscope's offset at arming and catches a slow turn iOS's fused rate has absorbed, and it gates moves behind the checklist, asks before each first move, stops on Enter, faults a reversed axis, quits cleanly, logs the session and takes live phone samples through the clock model (ADR 0013).
- **Framing**, **mount state machine** and **safety configuration** unit tests.

### The `cwb` command

Build it once with `cargo build` (the binary is `rust/target/debug/cwb`), or use `cargo run -p cwb-cli --` in place of `cwb` below. Commands that use the database take `--db` or read `CWB_DB`. Keep databases outside the repo (see [privacy](privacy.md)).

```sh
export CWB_DB=/path/outside/repo/workbench.sqlite

cwb versions
cwb validate path/to/message.json path/to/session.ndjson   # check files against the protocol schema
cwb migrate                                                # create or upgrade the database
```

### Receiving from the phone

```sh
cwb receive
```

This listens on port 47800 and advertises itself with Bonjour as "Celestron Workbench", so it appears under **Send to** on the phone. The first time, macOS may ask whether `cwb` may accept incoming connections; allow it. Options: `--port`, `--name`, `--no-advertise` (then type the Mac's address on the phone), `--bind`. Ctrl-C stops it; sessions that were still recording are marked `incomplete`, and resume if the phone reconnects to a later run.

The phone owns the session (ADR 0006): starting a recording on the phone creates it on the Mac. The receiver validates every message against the schema, stores samples through a single database writer, and acknowledges the highest contiguous seq only after it is committed. Gaps, resends, conflicting duplicates, refused messages, reconnects and clock-domain changes are recorded as `session_events`. Raw samples are never modified or interpolated.

### Working with sessions

```sh
cwb session list
cwb session validate 20009d52          # ID or unique prefix; exits non-zero if anything is missing
cwb session validate 20009d52 --json
cwb session export 20009d52 -o /path/outside/repo/session.ndjson
cwb session import /path/to/phone-log.ndjson
cwb session stop 20009d52              # phone vanished without bye: mark incomplete
cwb session clock 20009d52 [--save]    # fit phone-to-Mac clock models; --save stores them
```

- **validate** reports per-stream sample counts, delivered rates and interval ranges, missing seq ranges, timestamps that did not increase, samples dropped on the phone, whether `bye` arrived and matches, counts of every event kind, and a fresh clock fit.
- **clock** fits one model per device and receiver run from the session's clock exchanges: offset, drift (once there are at least 30 s and 3 good exchanges), and an uncertainty that later timing claims must exceed. `--save` adds the models to `clock_models`; earlier ones are kept.
- **export** writes protocol NDJSON (`hello`, batches, markers, phone events, clock results, `bye`) and prints its SHA-256. The output passes `cwb validate`, imports back to an identical session, and replays. Mac-side ingest events are reported by `validate`, not exported.
- **import** creates a session from the phone's log, or completes one received live: samples already stored are skipped, so it fills in whatever the network missed. Importing the same file twice changes nothing.

### Analysing a session

```sh
cwb analyze 20009d52                               # report in reports/20009d52/ (git-ignored)
cwb analyze 20009d52 --config analysis/my.toml -o /path/outside/repo/report
```

It prints the decision and the smallest resolvable step for 1, 2 and 5 s settle windows, and writes `report.html` (and the same as `report.md`), `metrics.json`, CSV tables and SVG plots. The config is [analysis/stationary.toml](../analysis/stationary.toml) unless you pass one; copy it and change `name` when you change values, since every report records the config's name and SHA-256. For the bench protocol's 30-minute stationary trials, set `warm_up_s = 600`. See [ADR 0008](adr/0008-bench-analysis.md) for what each metric means.

### Without a phone

`cwb replay` acts as the phone, with the same handshake, acknowledgements, reconnects and resends:

```sh
cwb receive --db /tmp/scratch.sqlite &
cwb replay path/to/phone-log.ndjson --to 127.0.0.1:47800          # real time
cwb replay path/to/phone-log.ndjson --speed 0                      # as fast as possible
cwb replay --synthetic 60 --rate 100 --speed 0                     # generated session
cwb replay --synthetic 60 --clock-interval 1                       # with clock exchanges
```

A recorded log's clock results replay as recorded; only synthetic sessions run new exchanges, since a recording's phone clock can't be reproduced.

### Celestron discovery (read-only)

Connect the hand controller's USB port to the Mac, power the mount, and let the hand controller finish starting up. Then:

```sh
cwb celestron ports                 # find the hand controller's /dev/cu.* device
cwb celestron queries               # every byte discovery will send, with references; sends nothing
cwb celestron discover --port /dev/cu.usbserial-XXXX \
    --mount "NexStar Evolution" --hand-controller "StarSense" \
    --hand-controller-firmware "as shown on its display" --cable "USB mini-B"
```

`discover` sends only documented read-only queries (ADR 0010) and writes `report.md`, `report.json` and `trace.ndjson` to a timestamped folder under `reports/discovery/` (git-ignored). It exits non-zero if any check fails. `--simulate` runs against the built-in simulated hand controller instead of hardware, to see the report without a mount. Reports redact USB serial numbers from device paths; review a report before sharing it anyway.

### Hand controller time and location

The location comes from the newest precise phone fix in the database (`--db` or `CWB_DB`; each session records one, ADR 0012). Without one, copy `config/site.example.toml` to `config/site.local.toml` (git-ignored) and fill in your site. Leave the hand controller at its top-level screen, then:

```sh
cwb celestron setup --port /dev/cu.usbserial-XXXX     # time from this Mac; location from the newest phone fix, else the site file
cwb celestron setup --port /dev/cu.usbserial-XXXX --time-only
cwb celestron setup --port /dev/cu.usbserial-XXXX --location-from site-file
```

It checks the hand controller answers, shows what it will send (the site's name and hemispheres, never its coordinates), asks for confirmation, then sets each value and reads it back (ADR 0011).

### Anti-backlash

```sh
cwb celestron backlash --port /dev/cu.usbserial-XXXX                  # read all four
cwb celestron backlash --port /dev/cu.usbserial-XXXX --set-all 0      # set, then read back
cwb celestron backlash --port /dev/cu.usbserial-XXXX --set azm+=20 --set azm-=20
```

Values are 0–99 per axis and direction, set on the motor controllers and read back. `cwb mount run` refuses to start unless all four are 0, so compensation can't hide the backlash being measured. It exits non-zero unless every value is confirmed. `--site FILE` or `CWB_SITE` points at another site file; `--simulate` runs without hardware.

### Moving the mount

`cwb mount run` is the only command that moves the mount (ADR 0013). Rehearse first; it needs no hardware:

```sh
cwb mount run --simulate
```

On the mount: review `config/mount.toml` (axis signs, tube axis, safety limits), strap the phone to the tube with its top toward the sky end, power the mount, connect the hand controller's USB, then:

```sh
cwb mount run --port /dev/cu.usbserial-XXXX --db ~/path/outside/repo/workbench.sqlite
```

It claims the phone's port, checks the hand controller (turning tracking off if needed, and requiring the anti-backlash values in `config/mount.toml`), starts receiving from the phone (start a recording on the phone and choose this Mac), and shows the mount-session checklist. Type `yes` once every item holds. Then `status` until the IMU shows fresh with a clock model, keep the mount still for 3 s, and `arm`: it measures the raw gyroscope's offset (the app's Raw gyroscope setting must be on) and from then on the safety checks use the raw gyroscope. Then try a move such as `az+ 0.1 1` (0.1 °/s for 1 s), or `az+ r3 1` for keypad rate 3 as the arrow keys send it. The first move each way asks for `yes`. `goto az +0.02` moves an axis that far by its own position instead of for a time (ADR 0014): slow by default, `fast` once its speed is measured, and `from-` or `from+` to always arrive moving up or down (off by default; anti-backlash doesn't act on these gotos, O14). The first goto per axis and speed asks for `yes`, and each one reports how far it ended from its target, any overshoot and how long it took to settle. `max_goto_deg` in `config/mount.toml` keeps gotos to about a second of travel until a stop has been shown to end one. **An empty line (Enter) is always Stop.** `help` lists the commands. `note <text>` adds a timestamped remark to the run log. If the hand controller's port can't be opened (after a mount power cycle, typically), every command beeps and waits for you to re-plug the USB cable at the hand controller; the runner does the same mid-session and reconnects. Symptoms and their status are tracked in [observations.md](observations.md). The run log goes to `reports/mount/<time>/run.ndjson` (git-ignored).

Trials that need a limit relaxed run with a copy of the config under `config/trials/` (`--config config/trials/fast-rates.toml`), which says what it changes and why.

### Mount report

`cwb mount report` reads run logs, moves nothing and needs no hardware (ADR 0017). Give it run folders, `run.ndjson` files, or a folder of run folders:

```sh
cwb mount report reports/mount                        # every run; report in reports/mount-report/
cwb mount report reports/mount/2026-10-30T22-* -o /path/outside/repo/report
```

It opens with what's established about the mount (from the latest hardware discovery in `reports/discovery`, or `--discovery <folder>`), the recommended anti-backlash for the arrow keys, and a chart of how reversals perform at it; the rest is supporting evidence. It writes `report.md` and `report.html` (same content), `metrics.json`, `moves.csv` (every move: encoder and phone travel, reversal or repeat), `groups.csv`, and SVG graphs: over-correction and motor take-up against anti-backlash per axis, every move's phone − encoder, keypad speeds against Celestron's list, and command latency and idle read gaps. Its settings are in [analysis/mount.toml](../analysis/mount.toml).

## AUX Listener (Mac app)

`macos/AuxListener/` listens to the mount's AUX bus through a receive-only USB-to-TTL cable and shows every controller's commands, in dark red for night use (ADR 0018). It's one Swift package: `AuxListenerCore` (framing, decoding, anomaly detection, the session log, the read-only serial port; tested) and the `AuxListener` SwiftUI app.

```sh
cd macos/AuxListener
swift format lint --strict -r Sources Tests Package.swift
swift test
swift run AuxListener                     # opens the window
```

`scripts/aux-listener-app.sh` builds `macos/AuxListener/build/AUX Listener.app` (git-ignored) for Apple silicon and Intel, signed ad hoc. `--install` copies it to `~/Applications` here; `--deploy user@host` copies it to `~/Applications` on another Mac over SSH and opens it there, so the night MacBook needs neither Xcode nor the repo. For `--deploy`, turn on Remote Login on that Mac (System Settings → General → Sharing), install an SSH key (`ssh-copy-id user@host`), and put `export AUX_LISTENER_HOST=user@host` in your shell profile so the host is never committed.

With no cable it shows made-up DEMO traffic (not recorded; Settings turns it off). It finds the FTDI cable by itself (USB vendor 0x0403), ignoring the hand controller's Prolific cable, starts recording when it opens it, and reconnects after an unplug. Sessions are NDJSON files in `~/Library/Application Support/AuxListener/sessions` unless Settings points elsewhere; never put them in this repo.

**Wiring** (receive-only): meter the breakout first, because the colours inside an RJ12 plug and the numbering of a breakout vary. On this mount, in order along the plug:

| Position | Signal | How it was found |
|---|---|---|
| 1 | Nothing connected (select, expected) | Not metered |
| 2 | Ground | Meter, with position 4 |
| 3 | Data | Continuity with position 5, mount off; decoded packets on the data line |
| 4 | +12 V | Meter |
| 5 | Data | Continuity with position 3, mount off; decoded packets on the data line |
| 6 | Unused | Not identified |

The FTDI cable's connector, from the triangle: 1 GND (black), 2 CTS (brown), 3 VCC (red), 4 TXD (orange), 5 RXD (yellow), 6 RTS (green). Connect pin 5 through a 10 kΩ resistor to a data position and pin 1 to ground, and nothing else. Wire colours on the two cables don't correspond: a thermostat cable's yellow and red may well be +12 V and ground, as they were here. A wrong or poor connection can show as a single stray `00` for each packet; working wiring decodes whole `3B` packets when you tap an arrow key.



## Moon Mosaic (Mac app, in progress)

`macos/MoonMosaic/` is the Moon mosaic app (ADR 0019). It drives the mount through the Rust adapter, linked in as a static library from `rust/crates/mount-ffi` (a C interface that passes JSON; the one crate allowed `unsafe`, confined to that boundary). Build the library first, for Apple silicon and Intel (needs `rustup target add x86_64-apple-darwin` once):

```sh
scripts/mount-ffi-lib.sh                  # rust/target/universal/release/libcwb_mount_ffi.a
cd macos/MoonMosaic
swift format lint --strict -r Sources Tests Package.swift
swift test                                # runs against the simulated mount
```

Its sessions are encoder-only (no phone): gotos only, with the motors' positions as feedback (`mount-core`'s `EncoderObserver`).

`scripts/moon-mosaic-app.sh` builds `macos/MoonMosaic/build/Moon Mosaic.app` (git-ignored) for Apple silicon and Intel; `--install` puts it in `~/Applications`, and `--deploy` sends it to the MacBook over SSH (as for the AUX Listener), installing ZWO's camera library there first if it's missing. In the app, set the site in Settings once (it stays on that Mac); **Rehearse** uses the simulated mount and a synthetic Moon, with the clock moved to the next time the Moon is high, so the whole sequence can be tried at any hour.

The camera is driven through ZWO's ASICamera2 library, loaded at run time. ASIStudio's copy is Intel-only, so on Apple silicon `scripts/zwo-camera-lib.sh` installs ZWO's arm64 build (as INDI ships it, pinned by commit and SHA-256, linked to Homebrew's `libusb`, signed ad hoc) in `~/Library/Application Support/MoonMosaic/lib/`, where the app looks first. Run it once on each Mac. Nothing from it is committed.

### Processing a session

```sh
scripts/moon-process.sh <session folder>          # stack, stitch, finish: <session>/Moon_<session>.tif, .jpg, report.pdf
scripts/moon-process.sh <session folder> --stitcher hugin  # Hugin instead of our own stitcher (ADR 0024)
scripts/moon-process.sh <session folder> --finisher python  # moon_finish.py's own turn, black sky and JPEG (ADR 0025)
scripts/moon-process.sh <session folder> --quick  # a simple stack, to see it soon
scripts/moon-process-test.sh [--pss]              # on a synthetic session, scored against its truth
```

It needs `cargo` for the Rust stacker (and stitcher), `uv` (`brew install uv`; it fetches numpy and tifffile on the first run), for `--stitcher hugin` or `--reference`, Hugin's command-line tools (`brew install --cask hugin`, each tool approved once in Privacy & Security) and, for `--stacker pss`, Planetary System Stacker in `~/venvs/pss` (or `--pss PATH`). The mosaic comes out in the camera's orientation, centred on the Moon; turn it north up when sharpening.

## Swift (phone side)

`ios/ImuLogger/` has two parts:

- `Core/`: the `ImuLoggerCore` Swift package. Wire messages, framing, sequencing, the bounded acquisition buffer, rate measurement, attitude continuity, the NDJSON session log, delivery tracking and the network uplink. Everything here is tested on the Mac, including the uplink against a fake receiver on loopback (interruptions, resend, rejection). The tests decode the same shared examples as the Rust tests.
- `App/` with `ImuLogger.xcodeproj`: the iPhone app. Core Motion acquisition, the session pipeline and the SwiftUI screens.

```sh
cd ios/ImuLogger
swift format lint --strict -r Core/Sources Core/Tests Core/Package.swift App
(cd Core && swift test)
xcodebuild -project ImuLogger.xcodeproj -scheme ImuLogger \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

### Running on your iPhone

Signing reads your team ID from the `APPLE_TEAM_ID` environment variable (exported from your shell profile), so it is never committed. The bundle ID is `com.popperbiz.ImuLogger`; set `CWB_BUNDLE_ID_PREFIX` to change the prefix.

- **Command line:** `xcodebuild` sees the variable directly:

  ```sh
  cd ios/ImuLogger
  xcodebuild -project ImuLogger.xcodeproj -scheme ImuLogger \
    -destination 'generic/platform=iOS' -allowProvisioningUpdates build
  ```

- **Xcode app:** Xcode launched from the Dock doesn't see shell variables. Run this once (and again if the team changes); it writes the git-ignored `ios/ImuLogger/Config/Local.xcconfig`:

  ```sh
  scripts/ios-local-config.sh
  ```

  Then open `ios/ImuLogger/ImuLogger.xcodeproj`, choose your iPhone, and run.

On first use of a receiver, iOS asks for local network access; allow it. The simulator has no motion sensors, so it can only show the interface. Real recordings need the phone.

### Using the logger

- **Send to:** a Mac receiver found by Bonjour, an address you type in (default port 47800), or nowhere. With no receiver, the session is still recorded in full on the phone.
- **Start recording** creates a session ID and a log file `Sessions/<UTC time>_<id>.ndjson` in the app's Documents folder. The screen stays awake while recording.
- **Live** shows the rate each stream actually delivers, measured from sensor timestamps; samples dropped on the phone; buffer high water; rotation since the start; and attitude discontinuities.
- **Markers** are timestamped on the phone clock; add one before and after each fixture movement.
- **Recorded sessions** lists the logs for export (share sheet), and they also appear in the Files app under IMU Logger. Check a log on the Mac with `cwb validate <file>.ndjson`, or load it with `cwb session import`.

Session logs are private data (docs/privacy.md); keep them out of this repo.

## CI

`.github/workflows/ci.yml` runs all of the above on every push and pull request (Rust on Linux, Swift on macOS). `.github/workflows/privacy.yml` runs the privacy check.

## Changing the protocol or the database

- **Protocol:** edit `schemas/protocol/v1.schema.json`, then the Rust types (`rust/crates/protocol/src/message.rs`) and the Swift types (`ios/ImuLogger/Core/Sources/ImuLoggerCore/Messages.swift`). Add or update an example in `schemas/protocol/examples/`. A breaking change means a new protocol version.
- **Database:** add `schemas/sql/NNNN_description.sql` and register it in `MIGRATIONS` in `rust/crates/storage/src/lib.rs`. Never edit a committed migration.
