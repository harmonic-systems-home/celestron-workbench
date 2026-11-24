//! The JSON interface end to end, on the simulated hand controller and mount
//! (real time: the session runs its own thread).

use std::{
    thread::sleep,
    time::{Duration, Instant},
};

use cwb_mount_ffi::{close, command_json, open_json, status_json};
use serde_json::Value;

fn open() -> u64 {
    let r = open_json(r#"{"port": "simulate", "safety": {"max_goto_deg": 0.5}}"#);
    assert_eq!(r["ok"], true, "{r}");
    assert_eq!(r["opened"]["simulated"], true);
    r["session"].as_u64().unwrap()
}

/// Arms, retrying while the first fresh reads come in.
fn arm(session: u64) -> Value {
    let end = Instant::now() + Duration::from_millis(3_000);
    loop {
        let r = command_json(session, r#"{"op": "arm"}"#);
        if r["ok"] == true || Instant::now() > end {
            return r;
        }
        sleep(Duration::from_millis(100));
    }
}

/// Polls status until `done` holds or `ms` pass.
fn wait(session: u64, ms: u64, done: impl Fn(&Value) -> bool) -> Value {
    let end = Instant::now() + Duration::from_millis(ms);
    loop {
        let s = status_json(session);
        if done(&s) || Instant::now() > end {
            return s;
        }
        sleep(Duration::from_millis(20));
    }
}

#[test]
fn a_goto_runs_with_encoder_feedback_through_the_json_interface() {
    let id = open();
    // Idle reads arrive every 250 ms.
    let s = wait(id, 2_000, |s| s["positions_deg"].is_array());
    assert!(s["positions_deg"].is_array(), "{s}");

    // No altitude reference yet: the envelope can't be checked.
    sleep(Duration::from_millis(600));
    let refused = command_json(id, r#"{"op": "arm"}"#);
    assert_eq!(refused["ok"], false, "{refused}");

    assert_eq!(
        command_json(id, r#"{"op": "reference", "altitude_deg": 30.0}"#)["ok"],
        true
    );
    let armed = arm(id);
    assert_eq!(armed["ok"], true, "{armed}");
    let alt = status_json(id)["altitude_deg"].as_f64().unwrap();
    assert!((alt - 30.0).abs() < 0.01, "{alt}");

    let start = status_json(id)["positions_deg"][0].as_f64().unwrap();
    let g = command_json(
        id,
        r#"{"op": "goto", "axis": "azimuth", "delta_deg": 0.05, "approach": "positive"}"#,
    );
    assert_eq!(g["ok"], true, "{g}");
    let s = wait(id, 8_000, |s| {
        s["state"] == "Armed"
            && s["last_record"]["stages"]
                .as_array()
                .and_then(|st| st.last())
                .is_some_and(|last| last[0] == "completed")
    });
    assert_eq!(s["state"], "Armed", "{s}");
    assert!(s["last_fault"].is_null(), "{s}");
    let s = wait(id, 1_000, |s| {
        s["positions_deg"][0]
            .as_f64()
            .is_some_and(|d| (d - start - 0.05).abs() < 0.001)
    });
    let end = s["positions_deg"][0].as_f64().unwrap();
    assert!((end - start - 0.05).abs() < 0.001, "{start} -> {end}");

    assert_eq!(close(id)["ok"], true);
    assert_eq!(status_json(id)["ok"], false);
}

#[test]
fn bad_requests_are_errors_not_panics() {
    assert_eq!(open_json("not json")["ok"], false);
    assert!(
        command_json(999, r#"{"op": "arm"}"#)["error"]
            .as_str()
            .unwrap()
            .contains("no session")
    );
    let id = open();
    let r = command_json(id, r#"{"op": "fly"}"#);
    assert_eq!(r["ok"], false, "{r}");
    // Timed moves don't exist here: only gotos.
    let r = command_json(id, r#"{"op": "move", "axis": "azimuth"}"#);
    assert_eq!(r["ok"], false, "{r}");
    close(id);
}

#[test]
fn the_trace_records_traffic_and_reads_are_slow_until_armed() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("traces/t.ndjson");
    let options = serde_json::json!({ "port": "simulate", "trace": path });
    let r = open_json(&options.to_string());
    assert_eq!(r["ok"], true, "{r}");
    let id = r["session"].as_u64().unwrap();
    sleep(Duration::from_millis(4_500));
    assert_eq!(
        command_json(id, r#"{"op": "reference", "altitude_deg": 30.0}"#)["ok"],
        true
    );
    assert_eq!(arm(id)["ok"], true);
    sleep(Duration::from_millis(1_100));
    close(id);

    let lines: Vec<Value> = std::fs::read_to_string(&path)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    let events =
        |name: &str| -> Vec<&Value> { lines.iter().filter(|l| l["event"] == name).collect() };
    for name in [
        "trace_start",
        "open",
        "opened",
        "tx",
        "rx",
        "request",
        "state",
    ] {
        assert!(!events(name).is_empty(), "no {name} line");
    }
    assert_eq!(events("open")[0]["port"], "simulate");
    // Unarmed: a read at once, then one every 2 s (three in 4.5 s); armed:
    // four a second.
    let request_ns = events("request")[0]["t_ns"].as_i64().unwrap();
    let before = events("position")
        .iter()
        .filter(|l| l["t_ns"].as_i64().unwrap() < request_ns)
        .count();
    assert!((2..=4).contains(&before), "{before} reads before arming");
    let armed_ns = events("state")
        .iter()
        .find(|l| l["to"] == "Armed")
        .expect("armed")["t_ns"]
        .as_i64()
        .unwrap();
    let after = events("position")
        .iter()
        .filter(|l| l["t_ns"].as_i64().unwrap() > armed_ns)
        .count();
    assert!(after >= 3, "{after} reads in the second after arming");
}

mod setup {
    use cwb_celestron_setup::fake::{FakeSetter, Quirks};
    use cwb_mount_ffi::session::{SetupOptions, apply_setup};

    // Synthetic site (fixtures only; docs/privacy.md).
    fn site() -> SetupOptions {
        SetupOptions {
            latitude: 12.5,
            longitude: -45.25,
            time_zone: Some("UTC".into()),
        }
    }

    #[test]
    fn sets_time_then_location_and_confirms_both() {
        let mut fake = FakeSetter::new(Quirks::default());
        let report = apply_setup(&mut fake, &site());
        assert_eq!(report.time, "confirmed");
        assert_eq!(report.location, "confirmed");
        let firsts: Vec<u8> = fake.received.iter().map(|c| c[0]).collect();
        assert_eq!(firsts, b"HhWw");
        assert_eq!(fake.location, Some([12, 30, 0, 0, 45, 15, 0, 1]));
    }

    #[test]
    fn a_forgetful_hand_controller_is_reported_not_confirmed() {
        let mut fake = FakeSetter::new(Quirks {
            forgets: true,
            ..Quirks::default()
        });
        let report = apply_setup(&mut fake, &site());
        assert_ne!(report.time, "confirmed");
        assert_ne!(report.location, "confirmed");
    }

    #[test]
    fn an_unset_site_sends_no_location() {
        let mut fake = FakeSetter::new(Quirks::default());
        let mut s = site();
        s.latitude = 0.0;
        s.longitude = 0.0;
        let report = apply_setup(&mut fake, &s);
        assert!(report.location.starts_with("not sent"));
        assert!(fake.received.iter().all(|c| c[0] != b'W'));
    }

    #[test]
    fn coordinates_stay_out_of_debug() {
        let text = format!("{:?}", site());
        assert!(!text.contains("12.5") && !text.contains("45.25"), "{text}");
    }
}

#[test]
fn a_simulated_open_reports_setup_skipped_and_traces_no_coordinates() {
    let dir = tempfile::tempdir().unwrap();
    let trace = dir.path().join("t.ndjson");
    let options = serde_json::json!({
        "port": "simulate",
        "trace": trace.to_str().unwrap(),
        "setup": { "latitude": 12.5, "longitude": -45.25 },
    });
    let reply = open_json(&options.to_string());
    assert_eq!(reply["ok"], true, "{reply}");
    assert_eq!(reply["opened"]["setup"]["time"], "skipped (simulated)");
    close(reply["session"].as_u64().unwrap());
    let text = std::fs::read_to_string(trace).unwrap();
    assert!(text.contains("\"setup\""));
    assert!(!text.contains("12.5") && !text.contains("45.25"));
}

#[test]
fn the_battery_is_read_and_reported_while_idle() {
    let id = open();
    let s = wait(id, 3_000, |s| !s["battery"].is_null());
    let b = &s["battery"];
    assert!((b["volts"].as_f64().unwrap() - 10.056).abs() < 1e-9, "{s}");
    assert_eq!(b["level"], 2);
    assert_eq!(b["state"], 2);
    assert!(b["age_ms"].as_i64().unwrap() >= 0);
    assert_eq!(close(id)["ok"], true);
}

#[test]
fn tracking_runs_both_axes_steadily_and_a_move_takes_over() {
    let id = open();
    wait(id, 2_000, |s| s["positions_deg"].is_array());
    assert_eq!(
        command_json(id, r#"{"op": "reference", "altitude_deg": 30.0}"#)["ok"],
        true
    );
    let start = status_json(id)["positions_deg"].clone();
    let t = command_json(
        id,
        r#"{"op": "track", "az_deg_s": 0.004, "alt_deg_s": -0.002}"#,
    );
    assert_eq!(t["ok"], true, "{t}");
    let s = status_json(id);
    assert!(s["tracking"].is_array(), "{s}");
    sleep(Duration::from_millis(3_000));
    let s = wait(id, 1_000, |s| {
        s["positions_age_ms"].as_i64().is_some_and(|a| a < 400)
    });
    let (az0, alt0) = (start[0].as_f64().unwrap(), start[1].as_f64().unwrap());
    let (az1, alt1) = (
        s["positions_deg"][0].as_f64().unwrap(),
        s["positions_deg"][1].as_f64().unwrap(),
    );
    let wrap = |d: f64| (d + 540.0) % 360.0 - 180.0;
    let (az1, alt1) = (az0 + wrap(az1 - az0), alt0 + wrap(alt1 - alt0));
    // About 3 s at each rate (0.012° and −0.006°), give or take the reads.
    assert!(
        (az1 - az0) > 0.008 && (az1 - az0) < 0.016,
        "az {az0} -> {az1}"
    );
    assert!(
        (alt1 - alt0) < -0.004 && (alt1 - alt0) > -0.008,
        "alt {alt0} -> {alt1}"
    );
    assert!(s["last_fault"].is_null(), "tracking must not fault: {s}");
    assert_eq!(s["state"], "ConnectedReadOnly", "{s}");

    // Arming for a move stops tracking; the mount then reads still.
    let armed = arm(id);
    assert_eq!(armed["ok"], true, "{armed}");
    let s = status_json(id);
    assert!(s["tracking"].is_null(), "{s}");
    let p0 = wait(id, 1_000, |s| {
        s["positions_age_ms"].as_i64().is_some_and(|a| a < 300)
    })["positions_deg"][0]
        .as_f64()
        .unwrap();
    sleep(Duration::from_millis(1_000));
    let p1 = status_json(id)["positions_deg"][0].as_f64().unwrap();
    assert!(
        (p1 - p0).abs() < 0.0005,
        "still after tracking: {p0} -> {p1}"
    );
    assert!(status_json(id)["last_fault"].is_null());
    close(id);
}

#[test]
fn a_timed_leg_reads_no_positions_and_reports_when_it_went_out() {
    let id = open();
    wait(id, 2_000, |s| s["positions_deg"].is_array());
    assert_eq!(
        command_json(id, r#"{"op": "reference", "altitude_deg": 30.0}"#)["ok"],
        true
    );
    let t = command_json(
        id,
        r#"{"op": "track", "az_deg_s": 0.004, "alt_deg_s": 0.0}"#,
    );
    assert_eq!(t["ok"], true, "{t}");
    let s = wait(id, 1_000, |s| s["track_sent_age_ms"].is_i64());
    assert!(s["track_sent_age_ms"].is_i64(), "the send is reported: {s}");
    // Reads run while tracking.
    let s = wait(id, 1_000, |s| {
        s["positions_age_ms"].as_i64().is_some_and(|a| a < 300)
    });
    assert!(s["positions_age_ms"].as_i64().unwrap() < 300, "{s}");

    let t = command_json(
        id,
        r#"{"op": "track", "az_deg_s": 0.3, "alt_deg_s": 0.0, "leg": true}"#,
    );
    assert_eq!(t["ok"], true, "{t}");
    let s = wait(id, 1_000, |s| s["track_sent_age_ms"].is_i64());
    assert!(s["track_sent_age_ms"].as_i64().unwrap() < 500, "{s}");
    // No reads during the leg: the last read only ages.
    sleep(Duration::from_millis(800));
    let age = status_json(id)["positions_age_ms"].as_i64().unwrap();
    assert!(age >= 700, "a read during the leg (age {age} ms)");

    // The request ending the leg brings the reads back.
    let t = command_json(
        id,
        r#"{"op": "track", "az_deg_s": 0.004, "alt_deg_s": 0.0}"#,
    );
    assert_eq!(t["ok"], true, "{t}");
    let s = wait(id, 1_000, |s| {
        s["positions_age_ms"].as_i64().is_some_and(|a| a < 300)
    });
    assert!(s["positions_age_ms"].as_i64().unwrap() < 300, "{s}");
    assert!(s["last_fault"].is_null(), "{s}");
    close(id);
}

/// A tile's goto (Moon Mosaic): fast, ending the way the axis tracks, on
/// both axes and both ways; a goto that must go back goes past and returns.
/// Neither leg is taken for motion opposite to the command.
#[test]
fn fast_gotos_ending_one_way_run_both_legs_without_a_fault() {
    let r = open_json(
        r#"{"port": "simulate", "safety": {"max_goto_deg": 1.0, "min_altitude_deg": -90, "max_altitude_deg": 90}}"#,
    );
    let id = r["session"].as_u64().unwrap();
    wait(id, 2_000, |s| s["positions_deg"].is_array());
    sleep(Duration::from_millis(600));
    command_json(id, r#"{"op": "reference", "altitude_deg": 30.0}"#);
    assert_eq!(arm(id)["ok"], true);
    for (axis, i) in [("azimuth", 0), ("altitude", 1)] {
        for delta in [0.12, -0.12, -0.3, 0.3] {
            let before = wait(id, 2_000, |s| s["positions_deg"].is_array())["positions_deg"][i]
                .as_f64()
                .unwrap();
            let end = Instant::now() + Duration::from_millis(3_000);
            let g = loop {
                let g = command_json(
                    id,
                    &format!(
                        r#"{{"op": "goto", "axis": "{axis}", "delta_deg": {delta}, "fast": true, "approach": "positive"}}"#
                    ),
                );
                if g["ok"] == true || Instant::now() > end {
                    break g;
                }
                sleep(Duration::from_millis(50));
            };
            assert_eq!(g["ok"], true, "{g}");
            let s = wait(id, 10_000, |s| {
                s["state"] == "FaultLatched"
                    || (s["state"] == "Armed"
                        && s["last_record"]["stages"]
                            .as_array()
                            .and_then(|st| st.last())
                            .is_some_and(|last| last[0] == "completed"))
            });
            assert_eq!(s["state"], "Armed", "{axis} {delta}: {s}");
            sleep(Duration::from_millis(400));
            let after = status_json(id)["positions_deg"][i].as_f64().unwrap();
            let moved = (after - before + 540.0).rem_euclid(360.0) - 180.0;
            assert!(
                (moved - delta).abs() < 0.002,
                "{axis} {delta}: {before} -> {after}"
            );
        }
    }
    close(id);
}
