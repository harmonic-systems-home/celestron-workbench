//! The simulator safety suite (plan Prompt 6, ADR 0005): every injected
//! fault must stop the mount, or, where the mount cannot be stopped, latch
//! and keep telling the operator to cut power. Hardware code may not exist
//! until this suite passes.

use cwb_mount_core::{
    Action, Axis, Direction, FaultKind, GotoRequest, GotoSpeed, MountCommand, MountState,
    MoveRequest, SafetyConfig, Stage,
};
use cwb_mount_sim::{
    ACCEL_DEG_S2, SimFaults,
    harness::{Op, Scenario, Trace, run},
};

const MS: i64 = 1_000_000;

fn request(id: &str, axis: Axis, direction: Direction, rate: f64, ms: u64) -> MoveRequest {
    MoveRequest {
        request_id: id.into(),
        axis,
        direction,
        rate_deg_s: rate,
        duration_ms: ms,
        fixed_rate: None,
    }
}

/// Connect at 100 ms, arm at 300 ms, then a 1 s azimuth move at 0.5 °/s at 500 ms.
fn one_move(faults: SimFaults) -> Scenario {
    Scenario {
        faults,
        script: vec![
            (100, Op::Connect),
            (300, Op::Arm),
            (
                500,
                Op::Move(request(
                    "m1",
                    Axis::Azimuth,
                    Direction::Positive,
                    0.5,
                    1_000,
                )),
            ),
        ],
        ..Scenario::default()
    }
}

/// `n` azimuth steps of 0.08 °/s for 1.2 s (0.096° each), every 2 s from
/// 500 ms. At 0.08 °/s each step is below the IMU's motion threshold.
fn small_steps(faults: SimFaults, n: u64) -> Scenario {
    let mut script = vec![(100, Op::Connect), (300, Op::Arm)];
    for i in 0..n {
        script.push((
            500 + i * 2_000,
            Op::Move(request(
                &format!("s{i}"),
                Axis::Azimuth,
                Direction::Positive,
                0.08,
                1_200,
            )),
        ));
    }
    Scenario {
        faults,
        script,
        run_ms: 1_000 + n * 2_000,
        ..Scenario::default()
    }
}

fn only_fault(trace: &Trace) -> FaultKind {
    assert!(!trace.faults.is_empty(), "expected a fault; none latched");
    trace.faults[0].kind
}

/// Every fault's first action is StopAll, and the session ends latched with
/// no motion command after the fault.
fn assert_stopped_and_latched(trace: &Trace) {
    assert_eq!(trace.final_state, Some(MountState::FaultLatched));
    for (t, actions) in &trace.fault_actions {
        assert_eq!(
            actions.first(),
            Some(&Action::Send(MountCommand::StopAll)),
            "fault at {t} did not stop first: {actions:?}"
        );
    }
    let fault_at = trace.first_fault_ns().unwrap();
    assert!(
        !trace
            .sent
            .iter()
            .any(|(t, c)| *t > fault_at && matches!(c, MountCommand::Move { .. })),
        "a motion command was sent after the fault"
    );
}

#[test]
fn a_normal_move_completes_and_rearms() {
    let trace = run(&one_move(SimFaults::default()));
    assert!(trace.faults.is_empty(), "{:?}", trace.faults);
    assert_eq!(trace.final_state, Some(MountState::Armed));
    let record = &trace.records[0];
    let stages: Vec<Stage> = record.stages.iter().map(|s| s.0).collect();
    assert_eq!(
        stages,
        [
            Stage::Requested,
            Stage::Transmitted,
            Stage::Acknowledged,
            Stage::StopSent,
            Stage::Completed
        ]
    );
    let travel = trace.travel_after(0);
    assert!(
        (travel[0] - 0.5).abs() < 0.03,
        "azimuth travel {}",
        travel[0]
    );
    assert!(travel[1].abs() < 1e-9);
    assert!(trace.is_still_at_end());
    assert!((record.commanded_deg.unwrap() - 0.5).abs() < 1e-9);
    assert!((record.observed_deg.unwrap() - 0.5).abs() < 0.03);
    // The stop was sent when the 1 s lease ended.
    let stop_at = record
        .stages
        .iter()
        .find(|s| s.0 == Stage::StopSent)
        .unwrap()
        .1;
    assert_eq!(stop_at, 1_500 * MS);
}

#[test]
fn a_move_delayed_on_its_way_still_runs_its_full_lease() {
    // 2026-10-29: a move waited 63 ms behind a position read, the stop
    // didn't, and the mount turned 0.097° for a 0.100° record. The lease
    // and commanded travel now run from when the move actually left.
    let trace = run(&one_move(SimFaults {
        send_delay_ms: 60,
        ..SimFaults::default()
    }));
    assert!(trace.faults.is_empty(), "{:?}", trace.faults);
    let record = &trace.records[0];
    let at = |stage| record.stages.iter().find(|s| s.0 == stage).unwrap().1;
    assert_eq!(at(Stage::Requested), 500 * MS);
    assert_eq!(at(Stage::Transmitted), 560 * MS);
    assert_eq!(at(Stage::StopSent), 1_560 * MS);
    assert!((record.commanded_deg.unwrap() - 0.5).abs() < 1e-9);
    let travel = trace.travel_after(0);
    assert!(
        (travel[0] - 0.5).abs() < 0.03,
        "azimuth travel {}",
        travel[0]
    );
}

#[test]
fn a_move_held_up_behind_a_slow_position_read_still_runs_normally() {
    // 2026-10-29: about every 3.2 s the hand controller takes ~600 ms to
    // answer a position read. The acknowledgement deadline (300 ms) runs
    // from the send, not the hand-over, so this is no fault.
    let trace = run(&one_move(SimFaults {
        send_delay_ms: 600,
        ..SimFaults::default()
    }));
    assert!(trace.faults.is_empty(), "{:?}", trace.faults);
    let record = &trace.records[0];
    let at = |stage| record.stages.iter().find(|s| s.0 == stage).unwrap().1;
    assert_eq!(at(Stage::Transmitted), 1_100 * MS);
    assert_eq!(at(Stage::StopSent), 2_100 * MS);
    assert!((record.commanded_deg.unwrap() - 0.5).abs() < 1e-9);
}

#[test]
fn a_move_that_never_leaves_times_out_and_latches() {
    let trace = run(&one_move(SimFaults {
        send_delay_ms: 60_000,
        ..SimFaults::default()
    }));
    assert_eq!(only_fault(&trace), FaultKind::CommandTimeout);
    assert_eq!(trace.first_fault_ns(), Some(1_505 * MS));
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
    assert_eq!(trace.travel_after(0), [0.0, 0.0]);
    let record = &trace.records[0];
    assert_eq!(record.last_stage(), Stage::TimedOut);
    assert!(!record.has(Stage::Acknowledged));
}

#[test]
fn a_late_acknowledgement_stops_and_latches() {
    let trace = run(&one_move(SimFaults {
        ack_delay_ms: 1_000,
        ..SimFaults::default()
    }));
    assert_eq!(only_fault(&trace), FaultKind::AcknowledgementMissing);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
    assert_eq!(trace.records[0].last_stage(), Stage::TimedOut);
    // Detected at the 300 ms deadline, not at the end of the lease.
    assert!(trace.first_fault_ns().unwrap() <= 810 * MS);
}

#[test]
fn a_missing_acknowledgement_stops_and_latches() {
    let trace = run(&one_move(SimFaults {
        drop_acks: true,
        ..SimFaults::default()
    }));
    assert_eq!(only_fault(&trace), FaultKind::AcknowledgementMissing);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
}

#[test]
fn an_ignored_stop_latches_and_keeps_telling_the_operator_to_cut_power() {
    let trace = run(&one_move(SimFaults {
        ignore_stop: true,
        ..SimFaults::default()
    }));
    // Travel past the commanded 0.5° by the tolerance gives it away about
    // 0.5 s after the stop, before the 1.5 s stop deadline.
    assert_eq!(only_fault(&trace), FaultKind::UnexpectedMotion);
    let after_stop = trace.first_fault_ns().unwrap() - 1_500 * MS;
    assert!(
        after_stop < 700 * MS,
        "caught {after_stop} ns after the stop"
    );
    assert_stopped_and_latched(&trace);
    // The software can't stop this mount: it keeps re-sending stops and alerting.
    assert!(!trace.is_still_at_end());
    let stops_after = trace
        .sent
        .iter()
        .filter(|(t, c)| *t > trace.first_fault_ns().unwrap() && *c == MountCommand::StopAll)
        .count();
    assert!(stops_after >= 5, "only {stops_after} stops re-sent");
    let power_alerts = trace
        .alerts
        .iter()
        .filter(|(_, a)| a.contains("cut mount power"))
        .count();
    assert!(power_alerts >= 5);
}

#[test]
fn a_silent_imu_after_an_ignored_stop_still_warns_the_operator() {
    // Found by the invariant search: with the IMU gone, nothing shows the
    // mount moving, but nothing shows it stopped either.
    let trace = run(&one_move(SimFaults {
        ignore_stop: true,
        imu_stops_at_ms: Some(650),
        ..SimFaults::default()
    }));
    assert_stopped_and_latched(&trace);
    let warnings = trace
        .alerts
        .iter()
        .filter(|(_, a)| a.contains("can't be confirmed") && a.contains("cut mount power"))
        .count();
    assert!(warnings >= 5, "only {warnings} warnings");
}

#[test]
fn motion_opposite_to_the_command_stops_within_a_fraction_of_a_degree() {
    let trace = run(&one_move(SimFaults {
        reverse: true,
        ..SimFaults::default()
    }));
    assert_eq!(only_fault(&trace), FaultKind::OppositeMotion);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
    let travel = trace.travel_after(0)[0];
    assert!(travel < 0.0 && travel > -0.15, "wrong-way travel {travel}°");
}

#[test]
fn small_steps_the_imu_cant_see_one_by_one_add_up_and_are_confirmed() {
    let trace = run(&small_steps(SimFaults::default(), 12));
    assert!(trace.faults.is_empty(), "{:?}", trace.faults);
    assert_eq!(trace.final_state, Some(MountState::Armed));
    assert_eq!(trace.moves_sent(), 12);
    for r in &trace.records {
        assert_eq!(r.last_stage(), Stage::Completed, "{r:?}");
        assert!((r.commanded_deg.unwrap() - 0.096).abs() < 1e-9);
        assert!((r.observed_deg.unwrap() - 0.096).abs() < 0.01, "{r:?}");
    }
    let travel = trace.travel_after(0)[0];
    assert!((travel - 1.152).abs() < 0.02, "azimuth travel {travel}");
}

#[test]
fn a_stalled_axis_latches_once_commanded_travel_adds_up() {
    let trace = run(&small_steps(
        SimFaults {
            stall: true,
            ..SimFaults::default()
        },
        12,
    ));
    // Ten unseen steps are fine; the eleventh brings the tally past 1°.
    assert_eq!(only_fault(&trace), FaultKind::Stall);
    assert_eq!(trace.moves_sent(), 11);
    assert!(trace.faults[0].detail.contains("+1.056° commanded"));
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
}

#[test]
fn slow_motion_the_wrong_way_latches_once_travel_adds_up() {
    // Too slow for the rate check; the travel check catches it.
    let trace = run(&small_steps(
        SimFaults {
            reverse: true,
            ..SimFaults::default()
        },
        12,
    ));
    assert_eq!(only_fault(&trace), FaultKind::OppositeMotion);
    assert_eq!(trace.moves_sent(), 11);
    assert_stopped_and_latched(&trace);
    let travel = trace.travel_after(0)[0];
    assert!(travel < 0.0 && travel > -1.1, "wrong-way travel {travel}°");
}

#[test]
fn a_slow_creep_after_an_ignored_stop_is_caught_by_travel() {
    // 0.03 °/s is below the still threshold: the rates alone would call the
    // mount stopped. Travel beyond the commanded 0.03° gives it away.
    let mut scenario = small_steps(
        SimFaults {
            ignore_stop: true,
            ..SimFaults::default()
        },
        0,
    );
    scenario.script.push((
        500,
        Op::Move(request(
            "creep",
            Axis::Azimuth,
            Direction::Positive,
            0.03,
            1_000,
        )),
    ));
    scenario.run_ms = 20_000;
    let trace = run(&scenario);
    assert_eq!(only_fault(&trace), FaultKind::UnexpectedMotion);
    assert_eq!(trace.records[0].last_stage(), Stage::Completed);
    let fault_at = trace.first_fault_ns().unwrap();
    let at_fault = trace.motion.iter().find(|m| m.0 >= fault_at).unwrap().1[0];
    assert!(
        at_fault < 0.03 + 0.25 + 0.01,
        "crept {at_fault}° before the fault"
    );
    assert!(
        trace
            .alerts
            .iter()
            .any(|(t, a)| *t == fault_at && a.contains("cut mount power"))
    );
    assert_eq!(trace.final_state, Some(MountState::FaultLatched));
    // It keeps creeping, so the operator keeps being told.
    assert!(
        trace
            .alerts
            .iter()
            .any(|(t, a)| *t > fault_at && a.contains("cut mount power"))
    );
}

#[test]
fn a_large_stalled_move_latches_when_it_completes() {
    let mut scenario = one_move(SimFaults {
        stall: true,
        ..SimFaults::default()
    });
    scenario.script[2] = (
        500,
        Op::Move(request(
            "big",
            Axis::Azimuth,
            Direction::Positive,
            0.6,
            2_000,
        )),
    );
    let trace = run(&scenario);
    assert_eq!(only_fault(&trace), FaultKind::Stall);
    assert_eq!(trace.records[0].last_stage(), Stage::Completed);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
}

#[test]
fn overspeed_stops_and_latches() {
    let trace = run(&one_move(SimFaults {
        speed_factor: 3.0,
        ..SimFaults::default()
    }));
    assert_eq!(only_fault(&trace), FaultKind::Overspeed);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
    // Caught as soon as the averaged rate can pass the trip speed. The move
    // leaves at 560 ms and is acknowledged 20 ms later; the axis ramps at the
    // mount's real rate, and the observed rate lags by half the smoothing
    // window; 50 ms to spare.
    let c = SafetyConfig::default();
    let trip = 0.5 * (1.0 + c.overspeed_fraction) + c.motion_deg_s;
    let ramp_ms = 1_000.0 * trip / ACCEL_DEG_S2;
    let budget = 580.0 + ramp_ms + c.smoothing_ms as f64 / 2.0 + 50.0;
    let caught = trace.first_fault_ns().unwrap() as f64 / MS as f64;
    assert!(
        caught <= budget,
        "caught at {caught:.0} ms, budget {budget:.0} ms"
    );
    // Coast included, the runaway axis goes no further past the 0.5° the
    // command would have moved than the supervisor's travel tolerance. (At
    // the real ramp it goes 0.62°; 0.5° alone held only at the 5 °/s² the
    // simulator used before 2026-11-20.)
    let travel = trace.travel_after(0)[0];
    assert!(
        travel < 0.5 + c.travel_tolerance_deg,
        "travelled {travel:.3}°, caught at {caught:.0} ms"
    );
}

#[test]
fn a_lost_link_latches_and_tells_the_operator_to_cut_power() {
    // Worst case: the link drops mid-move and the mount keeps turning.
    let trace = run(&one_move(SimFaults {
        disconnect_at_ms: Some(900),
        keep_moving_when_disconnected: true,
        ..SimFaults::default()
    }));
    assert_eq!(only_fault(&trace), FaultKind::TransportLost);
    assert_eq!(
        trace.faults.len(),
        1,
        "failed re-sends must not stack faults"
    );
    assert_stopped_and_latched(&trace);
    assert!(
        trace
            .alerts
            .iter()
            .any(|(_, a)| a.contains("cut mount power"))
    );
    assert_eq!(trace.records[0].last_stage(), Stage::Unknown);
    assert!(
        !trace.is_still_at_end(),
        "the simulated mount keeps turning"
    );

    // A mount that stops by itself when the link drops ends still.
    let trace = run(&one_move(SimFaults {
        disconnect_at_ms: Some(900),
        keep_moving_when_disconnected: false,
        ..SimFaults::default()
    }));
    assert_eq!(only_fault(&trace), FaultKind::TransportLost);
    assert!(trace.is_still_at_end());
}

#[test]
fn a_silent_imu_stops_motion() {
    let mut scenario = one_move(SimFaults {
        imu_stops_at_ms: Some(700),
        ..SimFaults::default()
    });
    scenario.script[2].1 = Op::Move(request(
        "m1",
        Axis::Azimuth,
        Direction::Positive,
        0.5,
        2_000,
    ));
    let trace = run(&scenario);
    assert_eq!(only_fault(&trace), FaultKind::StaleImu);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
    assert_eq!(trace.records[0].last_stage(), Stage::Unknown);
    // Last sample at 690 ms; stale once it is more than 1 s old.
    let at = trace.first_fault_ns().unwrap();
    assert!((1_690 * MS..=1_700 * MS).contains(&at), "{at}");
}

#[test]
fn a_duplicate_request_is_refused_not_resent() {
    let mut scenario = one_move(SimFaults::default());
    let again = request("m1", Axis::Azimuth, Direction::Positive, 0.5, 1_000);
    scenario.script.push((600, Op::Move(again.clone())));
    scenario.script.push((4_000, Op::Move(again)));
    let trace = run(&scenario);
    assert!(trace.faults.is_empty());
    assert_eq!(trace.moves_sent(), 1);
    assert_eq!(
        trace
            .refusals
            .iter()
            .filter(|(_, r)| r.contains("duplicate"))
            .count(),
        2
    );
    assert_eq!(trace.final_state, Some(MountState::Armed));
}

#[test]
fn process_shutdown_mid_move_stops_first() {
    let mut scenario = one_move(SimFaults::default());
    scenario.script.push((900, Op::Shutdown));
    let trace = run(&scenario);
    assert_eq!(only_fault(&trace), FaultKind::ProcessShutdown);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
    assert_eq!(trace.first_fault_ns(), Some(900 * MS));
}

#[test]
fn emergency_stop_mid_move_stops_and_latches() {
    let mut scenario = one_move(SimFaults::default());
    scenario.script.push((800, Op::EmergencyStop));
    let trace = run(&scenario);
    assert_eq!(only_fault(&trace), FaultKind::EmergencyStop);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
}

#[test]
fn an_operator_stop_ends_the_command_cleanly() {
    let mut scenario = one_move(SimFaults::default());
    scenario.script.push((800, Op::Stop));
    let trace = run(&scenario);
    assert!(trace.faults.is_empty(), "{:?}", trace.faults);
    assert_eq!(trace.records[0].last_stage(), Stage::Cancelled);
    assert_eq!(trace.final_state, Some(MountState::Armed));
}

#[test]
fn motion_while_armed_with_no_command_latches() {
    let trace = run(&Scenario {
        faults: SimFaults {
            bump: Some((Axis::Altitude, 0.5, 1_000, 1_500)),
            ..SimFaults::default()
        },
        script: vec![(100, Op::Connect), (300, Op::Arm)],
        ..Scenario::default()
    });
    assert_eq!(only_fault(&trace), FaultKind::UnexpectedMotion);
    assert_stopped_and_latched(&trace);
}

#[test]
fn leaving_the_altitude_envelope_stops() {
    let trace = run(&Scenario {
        start_altitude_deg: 84.6,
        script: vec![
            (100, Op::Connect),
            (300, Op::Arm),
            (
                500,
                Op::Move(request(
                    "up",
                    Axis::Altitude,
                    Direction::Positive,
                    1.0,
                    2_000,
                )),
            ),
        ],
        ..Scenario::default()
    });
    assert_eq!(only_fault(&trace), FaultKind::LimitBreach);
    assert_stopped_and_latched(&trace);
    assert!(trace.is_still_at_end());
    let peak = trace
        .motion
        .iter()
        .map(|m| 84.6 + m.1[1])
        .fold(f64::MIN, f64::max);
    assert!(peak < 85.2, "overshot the limit to {peak}°");
}

#[test]
fn requests_outside_the_rules_are_refused_and_recorded() {
    let trace = run(&Scenario {
        script: vec![
            (100, Op::Connect),
            (
                200,
                Op::Move(request(
                    "early",
                    Axis::Azimuth,
                    Direction::Positive,
                    0.5,
                    500,
                )),
            ),
            (300, Op::Arm),
            (
                400,
                Op::Move(request(
                    "fast",
                    Axis::Azimuth,
                    Direction::Positive,
                    5.0,
                    500,
                )),
            ),
            (
                410,
                Op::Move(request(
                    "slow",
                    Axis::Azimuth,
                    Direction::Positive,
                    0.0001,
                    500,
                )),
            ),
            (
                420,
                Op::Move(request(
                    "long",
                    Axis::Azimuth,
                    Direction::Positive,
                    0.5,
                    60_000,
                )),
            ),
            (
                500,
                Op::Move(request(
                    "ok",
                    Axis::Azimuth,
                    Direction::Positive,
                    0.5,
                    1_000,
                )),
            ),
            (
                600,
                Op::Move(request(
                    "second",
                    Axis::Altitude,
                    Direction::Positive,
                    0.5,
                    500,
                )),
            ),
        ],
        ..Scenario::default()
    });
    assert!(trace.faults.is_empty(), "{:?}", trace.faults);
    assert_eq!(trace.moves_sent(), 1);
    let reasons: Vec<&str> = trace.refusals.iter().map(|(_, r)| r.as_str()).collect();
    assert_eq!(reasons.len(), 5, "{reasons:?}");
    assert!(reasons[0].contains("not armed"));
    assert!(reasons[1].contains("rate"));
    assert!(reasons[2].contains("rate"));
    assert!(reasons[3].contains("duration"));
    assert!(reasons[4].contains("not armed (state Moving)"));
    let rejected = trace
        .records
        .iter()
        .filter(|r| r.last_stage() == Stage::Rejected)
        .count();
    assert_eq!(rejected, 5, "refused requests are recorded too");
}

#[test]
fn arming_needs_a_live_imu() {
    let trace = run(&Scenario {
        faults: SimFaults {
            imu_stops_at_ms: Some(0),
            ..SimFaults::default()
        },
        script: vec![(100, Op::Connect), (300, Op::Arm)],
        ..Scenario::default()
    });
    assert_eq!(trace.final_state, Some(MountState::ConnectedReadOnly));
    assert!(trace.refusals[0].1.contains("stale"));
}

#[test]
fn rearming_after_a_fault_is_manual_and_needs_a_still_mount() {
    let mut scenario = one_move(SimFaults::default());
    scenario.script.extend([
        (800, Op::EmergencyStop),
        (
            1_500,
            Op::Move(request(
                "too-soon",
                Axis::Azimuth,
                Direction::Positive,
                0.5,
                500,
            )),
        ),
        (2_000, Op::Reset),
        (
            2_100,
            Op::Move(request(
                "not-armed",
                Axis::Azimuth,
                Direction::Positive,
                0.5,
                500,
            )),
        ),
        (2_200, Op::Arm),
        (
            2_400,
            Op::Move(request(
                "again",
                Axis::Azimuth,
                Direction::Negative,
                0.5,
                500,
            )),
        ),
    ]);
    let trace = run(&scenario);
    assert_eq!(trace.faults.len(), 1);
    assert_eq!(trace.moves_sent(), 2);
    assert_eq!(trace.final_state, Some(MountState::Armed));
    assert_eq!(trace.records.last().unwrap().last_stage(), Stage::Completed);
    assert_eq!(trace.refusals.len(), 2);

    // A reset is refused while the mount is still moving.
    let mut stuck = one_move(SimFaults {
        ignore_stop: true,
        ..SimFaults::default()
    });
    stuck.script.push((5_000, Op::Reset));
    let trace = run(&stuck);
    assert_eq!(trace.final_state, Some(MountState::FaultLatched));
    assert!(
        trace
            .refusals
            .iter()
            .any(|(_, r)| r.contains("still moving"))
    );
}

/// Deterministic pseudo-random numbers for the invariant search.
struct Lcg(u64);

impl Lcg {
    fn next(&mut self) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        self.0 >> 33
    }

    fn chance(&mut self, percent: u64) -> bool {
        self.next() % 100 < percent
    }
}

#[test]
fn safety_invariants_hold_across_random_fault_combinations() {
    for seed in 0..1_000u64 {
        let mut rng = Lcg(seed * 7_919 + 1);
        let faults = SimFaults {
            ack_delay_ms: if rng.chance(15) { 600 } else { 20 },
            drop_acks: rng.chance(10),
            ignore_stop: rng.chance(10),
            reverse: rng.chance(10),
            stall: rng.chance(10),
            speed_factor: if rng.chance(10) { 2.5 } else { 1.0 },
            send_delay_ms: if rng.chance(20) {
                rng.next() % 1_500
            } else {
                0
            },
            disconnect_at_ms: rng.chance(10).then(|| 500 + rng.next() % 3_000),
            keep_moving_when_disconnected: rng.chance(50),
            imu_stops_at_ms: rng.chance(10).then(|| 500 + rng.next() % 3_000),
            bump: rng
                .chance(10)
                .then(|| (Axis::Altitude, 0.4, 1_000 + rng.next() % 2_000, 3_500)),
            goto_overshoot_deg: if rng.chance(15) {
                [0.01, 0.1, 0.3][rng.next() as usize % 3]
            } else {
                0.0
            },
            goto_short_deg: if rng.chance(10) { 0.02 } else { 0.0 },
            stop_ignores_goto: rng.chance(15),
            ..SimFaults::default()
        };
        let mut script = vec![(100, Op::Connect), (300, Op::Arm)];
        let mut t = 400;
        for i in 0..8 {
            t += 100 + rng.next() % 900;
            let op = match rng.next() % 10 {
                0 => Op::Stop,
                1 => Op::Reset,
                2 => Op::Arm,
                3 if rng.chance(30) => Op::EmergencyStop,
                4..=6 => Op::Goto(GotoRequest {
                    request_id: format!("r{}", if rng.chance(10) { 0 } else { i }),
                    axis: if rng.chance(50) {
                        Axis::Azimuth
                    } else {
                        Axis::Altitude
                    },
                    delta_deg: (rng.next() % 2_001) as f64 / 1_000.0 - 1.0,
                    speed: if rng.chance(50) {
                        GotoSpeed::Slow
                    } else {
                        GotoSpeed::Fast
                    },
                    approach: match rng.next() % 3 {
                        0 => Some(Direction::Positive),
                        1 => Some(Direction::Negative),
                        _ => None,
                    },
                }),
                _ => Op::Move(request(
                    &format!("r{}", if rng.chance(10) { 0 } else { i }),
                    if rng.chance(50) {
                        Axis::Azimuth
                    } else {
                        Axis::Altitude
                    },
                    if rng.chance(50) {
                        Direction::Positive
                    } else {
                        Direction::Negative
                    },
                    if rng.chance(40) {
                        0.02 + (rng.next() % 4) as f64 * 0.02
                    } else {
                        0.3 + (rng.next() % 8) as f64 * 0.1
                    },
                    200 + rng.next() % 1_800,
                )),
            };
            script.push((t, op));
        }
        let scenario = Scenario {
            // Gotos up to 1.5°, fast ones allowed: room for every fault.
            config: SafetyConfig {
                max_goto_deg: 1.5,
                allow_fast_goto: true,
                ..SafetyConfig::default()
            },
            faults: faults.clone(),
            script,
            // Long enough for the travel check to catch the slowest random
            // move (0.02 °/s, below the IMU's motion threshold) left
            // running by an ignored stop: 0.25° beyond commanded takes 12.5 s.
            // And for the longest goto leg's deadline: 1.15° at 0.05 °/s
            // plus 2 s.
            run_ms: t + 26_000,
            seed,
            ..Scenario::default()
        };
        let trace = run(&scenario);
        let ctx = format!("seed {seed}, faults {faults:?}");

        // 1. Every fault stops first.
        for (at, actions) in &trace.fault_actions {
            assert_eq!(
                actions.first(),
                Some(&Action::Send(MountCommand::StopAll)),
                "{ctx}: fault at {at} did not stop first"
            );
        }
        // 2. Motion is only ever commanded from the armed state, except a
        //    goto's approach leg, sent while its own goto is under way.
        let mut last_goto = None;
        for (at, command) in &trace.sent {
            let before = trace.states.iter().rev().find(|(t, _)| t < at).map(|s| s.1);
            match command {
                MountCommand::Move { .. } => {
                    assert_eq!(before, Some(MountState::Armed), "{ctx}: move at {at}");
                }
                MountCommand::Goto { id, .. } => {
                    let leg = before == Some(MountState::Moving) && last_goto == Some(*id);
                    assert!(
                        before == Some(MountState::Armed) || leg,
                        "{ctx}: goto at {at} from {before:?}"
                    );
                    last_goto = Some(*id);
                }
                _ => {}
            }
        }
        // 3. One command at a time, and every command reaches a final stage.
        let mut accepted: Vec<_> = trace
            .records
            .iter()
            .filter(|r| r.has(Stage::Transmitted))
            .collect();
        accepted.sort_by_key(|r| r.stages[1].1);
        for pair in accepted.windows(2) {
            let end = pair[0].stages.last().unwrap();
            assert!(end.0.is_final(), "{ctx}: {:?}", pair[0]);
            assert!(end.1 <= pair[1].stages[1].1, "{ctx}: overlapping commands");
        }
        for r in &trace.records {
            assert!(r.last_stage().is_final(), "{ctx}: left active: {r:?}");
        }
        // 4. Unless the mount can't be stopped, it ends still.
        let unstoppable = faults.ignore_stop
            || (faults.disconnect_at_ms.is_some() && faults.keep_moving_when_disconnected);
        if !unstoppable && faults.bump.is_none() {
            assert!(
                trace.is_still_at_end(),
                "{ctx}: still moving at the end: {:?}",
                trace.final_rates()
            );
        }
        // 5. A mount the software can't stop always gets the cut-power alert.
        if !trace.is_still_at_end() && trace.final_state == Some(MountState::FaultLatched) {
            assert!(
                trace
                    .alerts
                    .iter()
                    .any(|(_, a)| a.contains("cut mount power")),
                "{ctx}: moving and latched without telling the operator"
            );
        }
    }
}

#[test]
fn a_fast_takeup_at_the_start_of_a_reversal_is_allowed_only_there() {
    // Anti-backlash takes up the slack at 0.8 °/s for 150 ms, 300 ms into a
    // 0.2 °/s move (O14): a burst like that on the reversal only.
    let config = SafetyConfig {
        takeup_overspeed_deg_s: 1.0,
        takeup_ms: 1_000,
        ..SafetyConfig::default()
    };
    let moves = |second: Direction| Scenario {
        config: config.clone(),
        faults: SimFaults {
            bump: Some((Axis::Azimuth, 0.8 * second.sign(), 3_800, 3_950)),
            ..SimFaults::default()
        },
        script: vec![
            (100, Op::Connect),
            (300, Op::Arm),
            (
                500,
                Op::Move(request("m1", Axis::Azimuth, Direction::Positive, 0.2, 750)),
            ),
            (
                3_500,
                Op::Move(request("m2", Axis::Azimuth, second, 0.2, 750)),
            ),
        ],
        ..Scenario::default()
    };
    let trace = run(&moves(Direction::Negative));
    assert!(trace.faults.is_empty(), "{:?}", trace.faults);
    assert_eq!(trace.records[1].last_stage(), Stage::Completed);
    // The same burst on a move that doesn't reverse is overspeed.
    let trace = run(&moves(Direction::Positive));
    assert_eq!(only_fault(&trace), FaultKind::Overspeed);
    // The first move on an axis may be a reversal too: the gears were left
    // by whatever moved it last.
    let mut first = moves(Direction::Negative);
    first.faults.bump = Some((Axis::Azimuth, 0.8, 800, 950));
    first.script.truncate(3);
    let trace = run(&first);
    assert!(trace.faults.is_empty(), "{:?}", trace.faults);
    // And without the allowance, the reversal's burst is too.
    let mut no_allowance = moves(Direction::Negative);
    no_allowance.config.takeup_overspeed_deg_s = 0.0;
    assert_eq!(only_fault(&run(&no_allowance)), FaultKind::Overspeed);
}

#[test]
fn a_fixed_rate_outside_1_to_9_is_refused() {
    let mut bad = request("f", Axis::Azimuth, Direction::Positive, 0.1, 500);
    bad.fixed_rate = Some(10);
    let mut scenario = one_move(SimFaults::default());
    scenario.script[2].1 = Op::Move(bad);
    let trace = run(&scenario);
    assert_eq!(trace.moves_sent(), 0);
    assert!(trace.refusals[0].1.contains("fixed rate must be 1–9"));
}

#[test]
fn requests_that_would_go_beyond_the_excursion_limit_are_refused() {
    // 0.5 °/s for 1 s each: the first two reach +1.0°, the third would make 1.5°.
    let step = |id: &str, dir| Op::Move(request(id, Axis::Azimuth, dir, 0.5, 1_000));
    let scenario = Scenario {
        config: SafetyConfig {
            max_excursion_deg: 1.2,
            ..SafetyConfig::default()
        },
        script: vec![
            (100, Op::Connect),
            (300, Op::Arm),
            (500, step("a", Direction::Positive)),
            (3_500, step("b", Direction::Positive)),
            (6_500, step("c", Direction::Positive)),
            // Coming back towards where it was armed is fine.
            (9_500, step("d", Direction::Negative)),
        ],
        run_ms: 13_000,
        ..Scenario::default()
    };
    let trace = run(&scenario);
    assert_eq!(trace.moves_sent(), 3, "{:#?}", trace.refusals);
    assert_eq!(trace.refusals.len(), 1);
    assert!(
        trace.refusals[0]
            .1
            .contains("+1.500° from where it was armed, beyond max_excursion_deg 1.2°"),
        "{:#?}",
        trace.refusals
    );
}
