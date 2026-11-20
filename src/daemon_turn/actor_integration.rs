//! Backend-owned LIB unit tests: the owner fixture steps the production Actor,
//! and every admission goes through the actual CreatorMicroDisplay/controller.
use super::*;
use crate::{
    chord::Chord,
    creator_micro::test_support::{
        CreatorDriver, FakeClock, FakeContext, Gate, creator, device_config,
    },
    display::{Connectivity, DisplaySink, TransportStart},
    render::{DisplayConfig, RenderPlan},
};
use std::{cell::RefCell, rc::Rc};

fn ms(value: u64) -> Duration {
    Duration::from_millis(value)
}
#[derive(Clone)]
struct Poster(Rc<RefCell<Vec<(Chord, bool)>>>);
impl Emitter for Poster {
    fn emit(&mut self, chord: &Chord, down: bool) -> anyhow::Result<()> {
        self.0.borrow_mut().push((chord.clone(), down));
        Ok(())
    }
}
fn timed_config(two: bool) -> DeviceConfig {
    let mut config = device_config();
    let key = config.definition.keys.get_mut("key11").unwrap();
    key.members = vec!["creator-micro:rex/16".to_string().try_into().unwrap()];
    let mut second = key.clone();
    second.members = vec!["creator-micro:rex/17".to_string().try_into().unwrap()];
    if two {
        config.definition.keys.insert("second".into(), second);
    }
    config.definition.actions.insert(
        "dictate".into(),
        Action::TapHoldChords {
            tap_keys: vec!["enter".into()],
            hold_keys: vec!["shift".into(), "enter".into()],
            hold_ms: 300,
        },
    );
    config
}
struct Rig {
    owner: CreatorDriver,
    clock: FakeClock,
    displays: DisplaySet,
    turns: TurnController,
    engine: Switches<Poster>,
    calls: Rc<RefCell<Vec<(Chord, bool)>>>,
    plan: RenderPlan,
}
impl Rig {
    fn new(config: DeviceConfig, at: Instant, context: FakeContext) -> Self {
        Self::with_sinks(config, at, context, vec![])
    }
    fn with_sinks(
        config: DeviceConfig,
        at: Instant,
        context: FakeContext,
        mut extras: Vec<Box<dyn DisplaySink>>,
    ) -> Self {
        let (display, owner) = creator(config.clone(), at, context).unwrap();
        let clock = owner.clock();
        let calls = Rc::new(RefCell::new(Vec::new()));
        extras.insert(0, Box::new(display));
        Self {
            owner,
            clock,
            displays: DisplaySet::new(extras),
            turns: TurnController::new(std::slice::from_ref(&config)),
            engine: Switches::new(&[config], Poster(calls.clone())).unwrap(),
            calls,
            plan: crate::render::render(&DisplayConfig::default(), &[]).unwrap(),
        }
    }
    fn start(&mut self) {
        assert_eq!(self.owner.snapshot().live_handles, 0);
        assert!(matches!(
            self.displays.start_transports()[0].1,
            Ok(TransportStart::Started)
        ));
    }
    fn main(&mut self) -> TurnOutcome {
        self.main_navigation(false)
    }
    fn main_navigation(&mut self, navigation: bool) -> TurnOutcome {
        let now = self.clock.now();
        let result = self.turns.service_transports(
            &mut self.engine,
            &mut self.displays,
            vec![],
            InputPollBudget {
                deadline: now + ms(5),
                max_raw_frames: 128,
            },
            || now,
            navigation,
        );
        self.displays
            .publish_feedback(&self.plan, &self.engine.treatments());
        self.turns
            .request_captures(&mut self.engine, &mut self.displays, now);
        result
    }
    fn cycle(&mut self, at: Instant) {
        self.clock.set(at);
        for _ in 0..6 {
            self.owner.step();
            self.main();
        }
    }
    fn warm(&mut self, zero: Instant) {
        self.start();
        for delta in [20, 15, 10, 5] {
            self.cycle(zero - ms(delta));
        }
        assert_eq!(
            self.displays.diagnostics()["creator-micro"].connectivity,
            Connectivity::Connected
        );
        assert_eq!(self.owner.snapshot().live_handles, 1);
        assert!(self.turns.admitted.contains("creator-micro"));
    }
    fn downs(&self) -> usize {
        self.calls.borrow().iter().filter(|(_, down)| *down).count()
    }
}

#[test]
fn runtime_input_regression_normal_refresh_must_not_drop_rex_navigation_and_held_mic() {
    normal_refresh_input(5);
}

#[test]
fn runtime_input_regression_normal_refresh_other_separated_cadences() {
    for cadence in [3, 4] {
        normal_refresh_input(cadence);
    }
}

/// Default template with `hold_grace_ms` set on the mic `dictate` action (explicit opt-in;
/// the template itself stays default-off).
fn grace_config(ms: Option<u64>) -> DeviceConfig {
    let mut config = device_config();
    if let Some(Action::Chord { hold_grace_ms, .. }) = config.definition.actions.get_mut("dictate")
    {
        *hold_grace_ms = ms;
    } else {
        panic!("template mic action is a Chord");
    }
    let bindings: Vec<String> = config
        .definition
        .keys
        .values()
        .filter_map(|key| key.binding.clone())
        .collect();
    config.validate(&bindings).unwrap();
    config
}

fn rex_input_rig(start: Instant) -> Rig {
    rex_input_rig_with_config(start, device_config())
}

fn rex_input_rig_with_config(start: Instant, config: DeviceConfig) -> Rig {
    let mut rig = Rig::new(config, start, FakeContext::new());
    for (index, key) in rig.plan.keys.iter_mut().take(6).enumerate() {
        key.key = format!("key{}", index + 1);
        key.source = Some("rex".into());
        key.state = Some(crate::render::AgentState::Idle);
    }
    rig
}

fn separated_tick(rig: &mut Rig, start: Instant, tick: u64, cadence: u64) -> TurnOutcome {
    rig.clock.set(start + ms(tick));
    rig.owner.step();
    if tick.is_multiple_of(cadence) {
        rig.main()
    } else {
        TurnOutcome::default()
    }
}

fn normal_refresh_input(cadence: u64) {
    // Same ordinary hold mic and six Rex bindings as the runtime-only deployment;
    // no two-chord/AG18 gesture, read fault, blocked fake operation or forged capture.
    let start = Instant::now();
    let mut rig = rex_input_rig(start);
    rig.start();
    let mut baseline_activations = Vec::new();
    // One production owner step per millisecond, one main turn per5ms. Unlike
    // Rig::cycle, this never runs several main/owner turns at one fake instant.
    for tick in 0..=200 {
        rig.clock.set(start + ms(tick));
        if tick == 100 {
            rig.owner.push_key(6, true);
            rig.owner.push_key(16, true);
        }
        if tick == 125 {
            rig.owner.push_key(6, false);
            rig.owner.push_key(16, false);
        }
        rig.owner.step();
        if tick.is_multiple_of(cadence) {
            baseline_activations.extend(rig.main().activations);
        }
    }
    assert_eq!(
        baseline_activations.len(),
        1,
        "quiet-period navigation must first work"
    );
    assert_eq!(rig.downs(), 1, "quiet-period mic must first work");
    assert!(!rig.engine.output_down(), "baseline release was delivered");
    assert!(rig.turns.admitted.contains("creator-micro"));
    let stable_writes = rig.owner.snapshot().write_reports;
    let mut refresh_at = None;
    let mut activations = Vec::new();
    let mic: crate::device::Address = "creator-micro:rex/16".to_string().try_into().unwrap();
    let navigation: crate::device::Address = "creator-micro:rex/6".to_string().try_into().unwrap();
    let mut first_delivery = None;
    let mut finished_at = 0;
    for tick in 201..=900 {
        rig.clock.set(start + ms(tick));
        rig.owner.step();
        if tick.is_multiple_of(cadence) {
            let ready = rig
                .turns
                .requests
                .get("creator-micro")
                .and_then(|request| rig.displays.capture_evidence("creator-micro", request.id))
                .is_some();
            activations.extend(rig.main().activations);
            if refresh_at.is_some() && first_delivery.is_none() && rig.engine.held_for(&mic) {
                first_delivery = Some((tick, ready));
            }
        }
        if refresh_at.is_none() && rig.owner.snapshot().write_reports > stable_writes {
            // Observe the UNCHANGED normal400ms feedback refresh, then supply
            // valid AG downs while that real multi-report output is in flight.
            refresh_at = Some(tick);
            rig.owner.push_key(6, true);
            rig.owner.push_key(16, true);
        }
        if refresh_at.is_some_and(|at| tick >= at + 60) {
            finished_at = tick;
            break;
        }
    }
    let refreshed =
        refresh_at.expect("normal refresh must actually send, not a synthetic busy flag");
    let snapshot = rig.owner.snapshot();
    let observation = rig.displays.diagnostics()["creator-micro"].clone();
    let actual = (activations.len(), rig.downs() - 1, rig.engine.output_down());
    assert!(
        matches!(first_delivery, Some((tick, false)) if tick > refreshed),
        "exercise actual output/capture overlap, not just a settled capture"
    );
    assert!(
        observation.last_failure.is_none(),
        "no injected input or output fault"
    );
    assert!(
        rig.engine.treatments().contains_key(&mic),
        "held microphone red feedback is produced"
    );
    assert!(
        rig.engine.held_for(&mic) && rig.engine.held_for(&navigation),
        "both valid downs reached Switches through the production frontend/controller"
    );
    assert_eq!(
        snapshot.queued_raw_reports, 0,
        "valid press reports were actually read"
    );
    assert_eq!(snapshot.failed_writes, 0, "no injected write fault");
    assert_eq!(observation.connectivity, Connectivity::Connected);
    let sent = &snapshot
        .rpcs
        .iter()
        .rev()
        .find(|rpc| rpc["method"] == "v.oai.thstatus")
        .expect("production Actor sends held-mic lighting")["params"];
    for id in [16, 17] {
        assert!(
            sent.as_array()
                .unwrap()
                .iter()
                .any(|entry| entry["id"] == id && entry["c"] == 0xFF0000),
            "joined mic member {id} receives configured red through the real Actor"
        );
    }
    assert_eq!(
        actual,
        (1, 1, true),
        "ordinary feedback refresh must not swallow navigation and held-mic presses"
    );
    rig.owner.push_key(6, false);
    rig.owner.push_key(16, false);
    for tick in finished_at + 1..=finished_at + 40 {
        separated_tick(&mut rig, start, tick, cadence);
    }
    assert!(
        !rig.engine.output_down(),
        "ordinary physical release must clean up without waiting for new capture authority"
    );
    assert!(!rig.engine.treatments().contains_key(&mic));
    assert_eq!(
        rig.calls
            .borrow()
            .iter()
            .map(|(_, down)| *down)
            .collect::<Vec<_>>(),
        [true, false, true, false]
    );
    rig.owner.stop();
    for _ in 0..20 {
        rig.owner.step();
    }
}

#[test]
fn runtime_input_regression_faulted_or_unconfigured_downs_never_replay_on_recovery() {
    for cause in ["loss", "selector", "gap", "overflow"] {
        let start = Instant::now();
        let mut rig = rex_input_rig(start);
        rig.start();
        for tick in 0..=200 {
            separated_tick(&mut rig, start, tick, 5);
        }
        assert!(rig.turns.admitted.contains("creator-micro"));
        match cause {
            "loss" => rig.owner.fail_read(),
            "selector" => rig.owner.push_selector(1, 2),
            "overflow" => {
                for _ in 0..300 {
                    rig.owner.push_rpc(serde_json::json!({"m":"unrelated"}));
                }
            }
            _ => {}
        }
        rig.owner.push_key(6, true);
        rig.owner.push_key(16, true);
        let first = if cause == "gap" { 251 } else { 201 };
        let mut activations = Vec::new();
        for tick in first..=2400 {
            if tick == 300 && cause == "selector" {
                rig.owner.push_selector(1, 3);
            }
            activations.extend(separated_tick(&mut rig, start, tick, 5).activations);
        }
        assert!(
            activations.is_empty(),
            "{cause}: invalid/unknown held press must not be replayed"
        );
        assert_eq!(rig.downs(), 0, "{cause}: no mic output from unproved input");
        assert!(!rig.engine.output_down());
        assert_eq!(
            rig.displays.diagnostics()["creator-micro"].connectivity,
            Connectivity::Connected,
            "{cause}: actual transport recovered, not a permanently dead fake"
        );
        rig.owner.push_key(6, false);
        rig.owner.push_key(16, false);
        for tick in 2401..=2440 {
            separated_tick(&mut rig, start, tick, 5);
        }
        rig.owner.push_key(6, true);
        rig.owner.push_key(16, true);
        for tick in 2441..=2480 {
            activations.extend(separated_tick(&mut rig, start, tick, 5).activations);
        }
        assert_eq!(
            activations.len(),
            1,
            "{cause}: release and fresh ordered input must rearm"
        );
        assert_eq!(
            rig.downs(),
            1,
            "{cause}: fresh mic press must work after real recovery"
        );
        rig.owner.push_key(6, false);
        rig.owner.push_key(16, false);
        for tick in 2481..=2520 {
            separated_tick(&mut rig, start, tick, 5);
        }
        assert!(!rig.engine.output_down());
        rig.owner.stop();
        for _ in 0..20 {
            rig.owner.step();
        }
    }
}

#[test]
fn runtime_input_regression_actual_stale_epoch_batch_cannot_admit_ordinary_edges() {
    let start = Instant::now();
    let mut rig = rex_input_rig(start);
    rig.start();
    for tick in 0..=200 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_key(6, true);
    rig.owner.push_key(16, true);
    rig.clock.set(start + ms(201));
    rig.owner.step();
    let old = rig.displays.poll_input_batches(
        InputPollMode::DrainOnly,
        InputPollBudget {
            deadline: start + ms(207),
            max_raw_frames: 128,
        },
        || start + ms(202),
    );
    assert!(
        old.iter().any(|batch| batch
            .batch
            .events
            .iter()
            .any(|event| matches!(event, DeviceEvent::Key { pressed: true, .. }))),
        "stash a real decoded Actor batch, not fabricated epoch metadata"
    );
    let old_epoch = old[0].batch.transport_epoch;
    rig.owner.push_selector(1, 6);
    rig.clock.set(start + ms(211));
    rig.owner.step();
    assert_ne!(rig.displays.transport_epoch("creator-micro"), old_epoch);
    let outcome = rig.turns.service_transports(
        &mut rig.engine,
        &mut rig.displays,
        old,
        InputPollBudget {
            deadline: start + ms(216),
            max_raw_frames: 128,
        },
        || start + ms(211),
        false,
    );
    assert!(outcome.activations.is_empty());
    assert_eq!(rig.downs(), 0);
    assert!(!rig.engine.output_down());
    rig.owner.stop();
    for _ in 0..20 {
        rig.owner.step();
    }
}

#[test]
fn runtime_input_regression_timed_hold_during_refresh_still_requires_covered_capture() {
    let start = Instant::now();
    let mut rig = rex_input_rig_with_config(start, timed_config(false));
    rig.start();
    let mut deadline = None;
    let mut first_frame_reports = 0;
    let mut refresh_seen = false;
    for tick in 0..=600 {
        if tick == 125 {
            rig.owner.push_key(16, true);
        }
        separated_tick(&mut rig, start, tick, 5);
        if deadline.is_none() && tick >= 125 {
            deadline = rig.engine.next_hold_deadline("creator-micro");
        }
        if tick == 200 {
            first_frame_reports = rig.owner.snapshot().write_reports;
        }
        if tick > 200 && rig.owner.snapshot().write_reports > first_frame_reports {
            refresh_seen = true;
        }
        if deadline.is_some_and(|at| start + ms(tick) >= at) {
            assert!(
                refresh_seen,
                "real unchanged periodic output overlaps the hold deadline"
            );
            assert_eq!(
                rig.downs(),
                0,
                "receipt time cannot fire a timed hold while its capture is unavailable"
            );
            let ready = rig
                .turns
                .requests
                .get("creator-micro")
                .and_then(|request| rig.displays.capture_evidence("creator-micro", request.id));
            assert!(
                ready.is_none(),
                "this case actually lacks a covered Ready capture"
            );
            rig.owner.push_key(16, false);
            for later in tick + 1..=tick + 40 {
                separated_tick(&mut rig, start, later, 5);
            }
            assert_eq!(
                rig.downs(),
                0,
                "release before the covering proof cancels, never a deferred tap/hold"
            );
            assert!(!rig.engine.output_down());
            rig.owner.stop();
            for _ in 0..20 {
                rig.owner.step();
            }
            return;
        }
    }
    panic!("a legitimately admitted timed press must establish its original deadline");
}

#[test]
fn daemon_turn_actor_barrier_real_actor_release_reset_flood_loss_and_watchdog_cleanup() {
    for cause in ["release", "selector", "flood", "loss", "watchdog"] {
        let zero = Instant::now() + ms(20);
        let mut rig = Rig::new(device_config(), zero - ms(20), FakeContext::new());
        rig.warm(zero);
        rig.owner.push_key(16, true);
        rig.cycle(zero);
        assert_eq!(rig.downs(), 1, "positive microphone admission: {cause}");
        assert!(rig.engine.output_down());
        rig.clock.set(zero + ms(5));
        match cause {
            "release" => rig.owner.push_key(16, false),
            "selector" => rig.owner.push_selector(1, 6),
            "loss" => rig.owner.fail_read(),
            "flood" => {
                for _ in 0..300 {
                    rig.owner.push_key(6, true);
                }
                rig.owner.push_key(16, false);
            }
            _ => {
                rig.clock.set(zero + ms(51));
            }
        }
        if cause == "watchdog" {
            rig.main();
        } else {
            for _ in 0..12 {
                rig.owner.step();
            }
            rig.main();
            for _ in 0..12 {
                rig.owner.step();
                rig.main();
            }
        }
        assert!(
            !rig.engine.output_down(),
            "owned cleanup must precede new trust: {cause}"
        );
        assert_eq!(
            rig.calls
                .borrow()
                .iter()
                .map(|(_, down)| *down)
                .collect::<Vec<_>>(),
            [true, false],
            "{cause}"
        );
        // A selector/fault may retire a handle with an uncertain in-flight frame.
        // Cleanup must not depend on keeping that handle alive or reopening it.
        assert!(
            rig.owner.snapshot().live_handles <= 1,
            "{cause}: no duplicate owner"
        );
        if cause == "loss" {
            assert_eq!(rig.owner.snapshot().live_handles, 0);
        }
    }
}

#[test]
fn daemon_turn_actor_barrier_real_actor_expired_capture_cancels_without_replaying_gesture() {
    let zero = Instant::now() + ms(20);
    let mut rig = Rig::new(timed_config(false), zero - ms(20), FakeContext::new());
    rig.warm(zero);
    rig.owner.push_key(16, true);
    rig.cycle(zero);
    for time in (5..=295).step_by(5) {
        rig.cycle(zero + ms(time));
    }
    rig.clock.set(zero + ms(300));
    rig.owner.step();
    let request = rig.turns.requests["creator-micro"];
    let evidence = rig
        .displays
        .capture_evidence("creator-micro", request.id)
        .unwrap();
    rig.clock.set(evidence.lease_until);
    rig.main();
    rig.owner.step();
    for time in (315..=350).step_by(5) {
        rig.cycle(zero + ms(time));
    }
    assert_eq!(
        rig.downs(),
        0,
        "expired capture cannot be retimed or replayed"
    );
    rig.owner.push_key(16, false);
    rig.cycle(zero + ms(355));
    rig.owner.push_key(16, true);
    rig.cycle(zero + ms(360));
    rig.owner.push_key(16, false);
    rig.cycle(zero + ms(365));
    assert_eq!(rig.downs(), 1, "fresh released/rearmed gesture still works");
}

#[test]
fn daemon_turn_actor_barrier_real_actor_threshold_release_reset_and_flood_precede_hold() {
    for cause in ["release", "selector", "flood"] {
        let zero = Instant::now() + ms(20);
        let mut rig = Rig::new(timed_config(false), zero - ms(20), FakeContext::new());
        rig.warm(zero);
        rig.owner.push_key(16, true);
        rig.cycle(zero);
        for time in (5..=295).step_by(5) {
            rig.cycle(zero + ms(time));
        }
        rig.clock.set(zero + ms(300));
        match cause {
            "release" => rig.owner.push_key(16, false),
            "selector" => rig.owner.push_selector(1, 6),
            _ => {
                for _ in 0..300 {
                    rig.owner.push_key(6, true);
                }
                rig.owner.push_key(16, false);
            }
        }
        for _ in 0..12 {
            rig.owner.step();
            rig.main();
        }
        assert_eq!(
            rig.downs(),
            0,
            "observable {cause} wins over threshold; no substituted tap/hold"
        );
    }
}

#[test]
fn daemon_turn_actor_barrier_real_actor_blocked_open_write_close_remains_single_owner() {
    let start = Instant::now();
    let mut rig = Rig::new(device_config(), start, FakeContext::new());
    rig.owner.set_gate(Gate::Open, true);
    rig.start();
    rig.owner.step();
    for time in 0..20 {
        rig.clock.set(start + ms(time));
        rig.main();
    }
    assert_eq!(rig.owner.snapshot().live_handles, 0);
    assert_eq!(
        rig.owner.snapshot().open_polls,
        1,
        "main cannot poll/open native I/O"
    );
    rig.owner.set_gate(Gate::Open, false);
    rig.owner.step();
    rig.owner.step();
    rig.cycle(start + ms(20));
    rig.owner.set_gate(Gate::Write, true);
    rig.plan.keys[0].state = Some(crate::render::AgentState::Working);
    rig.main();
    rig.owner.step();
    let writes = rig.owner.snapshot().write_reports;
    for time in 21..40 {
        rig.clock.set(start + ms(time));
        rig.main();
    }
    assert_eq!(
        rig.owner.snapshot().write_reports,
        writes,
        "main never retries blocked native write"
    );
    assert_eq!(rig.owner.snapshot().live_handles, 1);
    rig.owner.set_gate(Gate::Write, false);
    rig.owner.step();
    rig.main();
    rig.owner.set_gate(Gate::Close, true);
    rig.displays.stop_transports();
    assert!(!rig.owner.step());
    for _ in 0..20 {
        rig.main();
        assert!(!rig.owner.step());
    }
    assert_eq!(rig.owner.snapshot().live_handles, 1);
    assert!(matches!(
        rig.displays.start_transports()[0].1,
        Ok(TransportStart::Retiring)
    ));
    rig.owner.set_gate(Gate::Close, false);
    assert!(rig.owner.step());
    assert_eq!(rig.owner.snapshot().live_handles, 0);
    assert!(rig.owner.snapshot().exited);
}

#[test]
fn daemon_turn_actor_barrier_real_actor_background_job_allows_tap_hold_but_navigation_quarantines()
{
    use crate::slow_job::SourceJobs;
    use std::sync::mpsc;
    for navigation in [false, true] {
        let zero = Instant::now() + ms(20);
        let mut rig = Rig::new(timed_config(false), zero - ms(20), FakeContext::new());
        rig.warm(zero);
        let (release, gate) = mpsc::sync_channel(1);
        let (started, seen) = mpsc::sync_channel(1);
        let mut jobs = SourceJobs::spawn(move || {
            move |_: (), _| {
                started.send(()).unwrap();
                let _ = gate.recv();
            }
        })
        .unwrap();
        jobs.submit((), zero + Duration::from_secs(1)).unwrap();
        seen.recv_timeout(Duration::from_secs(5)).unwrap();
        for (time, pressed) in [(0, true), (5, false), (10, true)] {
            rig.clock.set(zero + ms(time));
            rig.owner.push_key(16, pressed);
            for _ in 0..6 {
                rig.owner.step();
                rig.main_navigation(navigation);
            }
        }
        for time in (15..=320).step_by(5) {
            rig.clock.set(zero + ms(time));
            for _ in 0..6 {
                rig.owner.step();
                rig.main_navigation(navigation);
            }
        }
        assert!(jobs.is_busy());
        assert_eq!(
            rig.downs(),
            if navigation { 0 } else { 2 },
            "tap and hold while source job is blocked"
        );
        release.send(()).unwrap();
        let limit = Instant::now() + Duration::from_secs(5);
        while jobs.is_busy() {
            jobs.poll(Instant::now());
            assert!(Instant::now() < limit);
            std::thread::yield_now();
        }
        rig.cycle(zero + ms(325));
        assert_eq!(
            rig.downs(),
            if navigation { 0 } else { 2 },
            "settlement never replays old gesture"
        );
        rig.owner.push_key(16, false);
        rig.cycle(zero + ms(330));
        rig.owner.push_key(16, true);
        rig.cycle(zero + ms(335));
        rig.owner.push_key(16, false);
        rig.cycle(zero + ms(340));
        assert_eq!(
            rig.downs(),
            if navigation { 1 } else { 3 },
            "released fresh gesture rearms after settlement"
        );
    }
}
impl Drop for Rig {
    fn drop(&mut self) {
        self.owner.set_gate(Gate::Open, false);
        self.owner.set_gate(Gate::Write, false);
        self.owner.set_gate(Gate::Close, false);
        self.displays.stop_transports();
        for _ in 0..8 {
            if self.owner.step() {
                break;
            }
        }
    }
}

#[test]
fn daemon_turn_actor_barrier_real_actor_normal_startup_and_positive_hold_once() {
    let zero = Instant::now() + ms(20);
    let mut rig = Rig::new(timed_config(false), zero - ms(20), FakeContext::new());
    rig.warm(zero);
    rig.owner.push_key(16, true);
    for time in (0..=310).step_by(5) {
        rig.cycle(zero + ms(time));
    }
    assert_eq!(
        rig.downs(),
        1,
        "real parked actor capture must admit a normal hold"
    );
    assert_eq!(
        rig.calls
            .borrow()
            .iter()
            .map(|(_, down)| *down)
            .collect::<Vec<_>>(),
        [true, false]
    );
    rig.owner.push_key(16, false);
    rig.cycle(zero + ms(315));
    assert_eq!(rig.downs(), 1, "hold release never adds Enter");
}

#[test]
fn daemon_turn_actor_barrier_real_actor_original_300_305_sample300_consumed306() {
    let zero = Instant::now() + ms(20);
    let mut rig = Rig::new(timed_config(true), zero - ms(20), FakeContext::new());
    rig.warm(zero);
    rig.owner.push_key(16, true);
    rig.cycle(zero);
    rig.owner.push_key(17, true);
    rig.cycle(zero + ms(5));
    for time in (10..=295).step_by(5) {
        rig.cycle(zero + ms(time));
    }
    assert_eq!(rig.downs(), 0);
    // Finish prior main work and produce a REAL parked capture at original300.
    rig.clock.set(zero + ms(300));
    rig.owner.step();
    let request = rig.turns.requests["creator-micro"];
    let evidence = rig
        .displays
        .capture_evidence("creator-micro", request.id)
        .expect("real actor ready");
    assert_eq!(evidence.observed_at, zero + ms(300));
    for _ in 0..25 {
        rig.owner.step();
    }
    rig.clock.set(zero + ms(306));
    rig.main();
    assert_eq!(
        rig.downs(),
        1,
        "receipt306 must not authorize the305 deadline"
    );
    rig.owner.step();
    rig.main();
    assert_eq!(
        rig.downs(),
        2,
        "new original306 evidence covers the second control"
    );
}

#[test]
fn daemon_turn_glove80_publication_contention_real_actor_shared_context_ipc_source_pressure() {
    use crate::{
        hid::{Status, StatusSnapshot, StatusWriter},
        ipc::{MAX_PEERS, PeerPump},
        slow_job::SourceJobs,
    };
    use std::{
        io::{self, Read, Write},
        sync::{Arc, Mutex, mpsc},
    };
    struct Writer {
        context: FakeContext,
        writes: Arc<Mutex<Vec<StatusSnapshot>>>,
    }
    impl StatusWriter for Writer {
        fn write_snapshot(&mut self, snapshot: StatusSnapshot) -> anyhow::Result<()> {
            let _permit = self.context.enter(); // off-main worker, SAME Creator context
            self.writes.lock().unwrap().push(snapshot);
            Ok(())
        }
    }
    struct Peer {
        request: bool,
        calls: Rc<RefCell<(usize, usize)>>,
    }
    impl Read for Peer {
        fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
            self.calls.borrow_mut().0 += 1;
            if self.request {
                self.request = false;
                bytes[..3].copy_from_slice(b"{}\n");
                Ok(3)
            } else {
                Err(io::ErrorKind::WouldBlock.into())
            }
        }
    }
    impl Write for Peer {
        fn write(&mut self, _: &[u8]) -> io::Result<usize> {
            self.calls.borrow_mut().1 += 1;
            Err(io::ErrorKind::WouldBlock.into())
        }
        fn flush(&mut self) -> io::Result<()> {
            panic!("no blocking flush")
        }
    }
    let context = FakeContext::new();
    let start = Instant::now();
    let writes = Arc::new(Mutex::new(Vec::new()));
    let mut rig = Rig::with_sinks(
        device_config(),
        start,
        context.clone(),
        vec![Box::new(crate::display::Glove80UsbDisplay::new(Writer {
            context: context.clone(),
            writes: writes.clone(),
        }))],
    );
    let host = DeviceConfig {id:"host".into(),path:"host.toml".into(),definition:toml::from_str("adapter='test'\n[keys.mic]\nmembers=['host:16']\naction='mic'\n[actions.mic]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'").unwrap()};
    let configs = vec![device_config(), host];
    rig.engine = Switches::new(&configs, Poster(rig.calls.clone())).unwrap();
    rig.turns = TurnController::new(&configs);
    rig.owner.set_gate(Gate::Open, true);
    rig.start();
    rig.owner.step();
    assert!(context.snapshot().held);
    rig.main();
    let limit = Instant::now() + Duration::from_secs(5);
    while context.snapshot().waiters != 1 {
        assert!(Instant::now() < limit);
        std::thread::yield_now();
    }
    assert!(writes.lock().unwrap().is_empty());
    let mut peers = PeerPump::default();
    let io_calls = Rc::new(RefCell::new((0, 0)));
    for index in 0..MAX_PEERS {
        peers
            .admit(
                Peer {
                    request: index == 0,
                    calls: io_calls.clone(),
                },
                start,
            )
            .unwrap();
    }
    assert!(
        peers
            .admit(
                Peer {
                    request: false,
                    calls: io_calls.clone()
                },
                start
            )
            .is_err()
    );
    let (release, gate) = mpsc::sync_channel(1);
    let (begun, seen) = mpsc::sync_channel(1);
    let mut jobs = SourceJobs::spawn(move || {
        move |_: (), _| {
            begun.send(()).unwrap();
            let _ = gate.recv();
        }
    })
    .unwrap();
    jobs.submit((), start + Duration::from_secs(1)).unwrap();
    seen.recv_timeout(Duration::from_secs(5)).unwrap();
    for (index, pressed) in [true, false].into_iter().enumerate() {
        rig.clock.set(start + ms(index as u64));
        let now = rig.clock.now();
        let batch = DeviceInputBatch {
            device: "host".into(),
            completed_at: now,
            failure: None,
            batch: InputBatch {
                events: vec![DeviceEvent::Key {
                    address: "host:16".to_string().try_into().unwrap(),
                    pressed,
                }],
                drained: true,
                continuity: InputContinuity::Continuous,
                ..Default::default()
            },
        };
        rig.turns.service_transports(
            &mut rig.engine,
            &mut rig.displays,
            vec![batch],
            InputPollBudget {
                deadline: now + ms(5),
                max_raw_frames: 128,
            },
            || now,
            false,
        );
        if let Some(request) = peers.poll(now) {
            peers.respond(request.id, vec![b'x'; 65536], now).unwrap();
        }
    }
    for index in 2..102 {
        let now = start + ms(index);
        rig.clock.set(now);
        let before = *io_calls.borrow();
        rig.main();
        peers.poll(now);
        assert!(jobs.is_busy());
        let after = *io_calls.borrow();
        assert!(after.0 - before.0 <= MAX_PEERS);
        assert!(after.1 - before.1 <= MAX_PEERS);
        rig.plan.keys[0].state = Some(if index % 2 == 0 {
            crate::render::AgentState::Working
        } else {
            crate::render::AgentState::Done
        });
    }
    rig.plan.keys[0].state = Some(crate::render::AgentState::Done);
    rig.main();
    assert_eq!(
        rig.calls
            .borrow()
            .iter()
            .map(|(_, down)| *down)
            .collect::<Vec<_>>(),
        [true, false]
    );
    assert!(!rig.engine.output_down());
    assert!(writes.lock().unwrap().is_empty());
    assert_eq!(rig.owner.snapshot().open_polls, 1);
    assert_eq!(rig.owner.snapshot().live_handles, 0);
    assert!(
        rig.displays.diagnostics()["glove80"]
            .last_output_success
            .is_none()
    );
    rig.owner.set_gate(Gate::Open, false);
    rig.owner.step();
    rig.owner.step();
    while writes
        .lock()
        .unwrap()
        .last()
        .is_none_or(|snapshot| snapshot.slots[0] != Status::Done)
    {
        rig.main();
        assert!(Instant::now() < limit);
        std::thread::yield_now();
    }
    let snapshots = writes.lock().unwrap().clone();
    assert_eq!(
        snapshots.len(),
        2,
        "one blocked snapshot then coalesced latest, no FIFO"
    );
    assert_eq!(snapshots[0].sequence, 0);
    assert_eq!(snapshots[1].sequence, 1);
    assert_eq!(snapshots[1].slots[0], Status::Done);
    for (wire, desired) in snapshots[1]
        .treatments
        .iter()
        .zip(rig.plan.treatments.ordered())
    {
        assert_eq!(wire.color, desired.color);
        assert_eq!(wire.brightness, (desired.brightness * 255.0).round() as u8);
        assert_eq!(wire.motion, desired.motion);
    }
    while rig.displays.diagnostics()["glove80"]
        .last_output_success
        .is_none()
    {
        assert!(Instant::now() < limit);
        std::thread::yield_now();
    }
    assert_eq!(
        context.snapshot().acquisitions,
        3,
        "one Creator permit, two status sends"
    );
    assert_eq!(rig.owner.snapshot().live_handles, 1);
    release.send(()).unwrap();
    while jobs.is_busy() {
        jobs.poll(Instant::now());
        assert!(Instant::now() < limit);
        std::thread::yield_now();
    }
}

// AIDEV-NOTE: intentional RED (claude-ordinary-input-forward-plan.md §7 RED A).
// Healthy ordered current-epoch Actor input, unchanged production main() order,
// but owner/main run every 15ms so every 10ms capture request expires unclaimed.
// Ordinary navigation and plain held mic must not depend on capture success.
struct SlowLoop {
    activations: usize,
    ready_seen: bool,
    admitted_seen: bool,
}
fn slow_loop(rig: &mut Rig, start: Instant, ticks: std::ops::RangeInclusive<u64>) -> SlowLoop {
    let mut result = SlowLoop {
        activations: 0,
        ready_seen: false,
        admitted_seen: false,
    };
    for tick in ticks.step_by(15) {
        rig.clock.set(start + ms(tick));
        rig.owner.step();
        result.ready_seen |= rig
            .turns
            .requests
            .get("creator-micro")
            .and_then(|request| rig.displays.capture_evidence("creator-micro", request.id))
            .is_some();
        result.activations += rig.main().activations.len();
        result.admitted_seen |= rig.turns.admitted.contains("creator-micro");
    }
    result
}
fn assert_healthy_without_capture(rig: &Rig, run: &SlowLoop, case: &str) {
    assert!(
        !run.ready_seen,
        "{case}: precondition, no capture ever Ready"
    );
    assert!(
        !run.admitted_seen,
        "{case}: precondition, no capture ever admitted"
    );
    let observation = rig.displays.diagnostics()["creator-micro"].clone();
    assert_eq!(observation.connectivity, Connectivity::Connected, "{case}");
    assert!(
        observation.last_failure.as_ref().is_none_or(|f| !f.active),
        "{case}: healthy transport, no active input/output fault: {observation:?}"
    );
    assert_eq!(
        rig.owner.snapshot().queued_raw_reports,
        0,
        "{case}: reports read"
    );
    assert_eq!(rig.owner.snapshot().failed_writes, 0, "{case}");
}
fn stop_owner(rig: &mut Rig) {
    rig.owner.stop();
    for _ in 0..20 {
        rig.owner.step();
    }
}

#[test]
fn ordinary_input_red_a_navigation_accepted_without_successful_capture() {
    let start = Instant::now();
    let mut rig = rex_input_rig(start);
    rig.start();
    let settle = slow_loop(&mut rig, start, 0..=300);
    assert_eq!(settle.activations, 0);
    rig.owner.push_key(6, true);
    let down = slow_loop(&mut rig, start, 315..=390);
    rig.owner.push_key(6, false);
    let up = slow_loop(&mut rig, start, 405..=480);
    let all = SlowLoop {
        activations: settle.activations + down.activations + up.activations,
        ready_seen: settle.ready_seen || down.ready_seen || up.ready_seen,
        admitted_seen: settle.admitted_seen || down.admitted_seen || up.admitted_seen,
    };
    assert_healthy_without_capture(&rig, &all, "navigation");
    assert!(rig.calls.borrow().is_empty(), "navigation never posts");
    assert_eq!(
        (down.activations, up.activations),
        (1, 0),
        "healthy ordered key1 down must activate navigation exactly once without a capture lease"
    );
    stop_owner(&mut rig);
}

#[test]
fn ordinary_input_red_a_plain_held_mic_without_successful_capture() {
    let start = Instant::now();
    let mut rig = rex_input_rig(start);
    rig.start();
    let mic: crate::device::Address = "creator-micro:rex/16".to_string().try_into().unwrap();
    let settle = slow_loop(&mut rig, start, 0..=300);
    rig.owner.push_key(16, true);
    let down = slow_loop(&mut rig, start, 315..=390);
    let posted_down = rig
        .calls
        .borrow()
        .iter()
        .map(|(_, d)| *d)
        .collect::<Vec<_>>();
    let red_while_held = rig.engine.treatments().contains_key(&mic);
    let output_down = rig.engine.output_down();
    rig.owner.push_key(16, false);
    let up = slow_loop(&mut rig, start, 405..=480);
    let all = SlowLoop {
        activations: settle.activations + down.activations + up.activations,
        ready_seen: settle.ready_seen || down.ready_seen || up.ready_seen,
        admitted_seen: settle.admitted_seen || down.admitted_seen || up.admitted_seen,
    };
    assert_healthy_without_capture(&rig, &all, "mic");
    assert!(
        !rig.engine.output_down(),
        "physical release leaves no owned output"
    );
    let posted = rig
        .calls
        .borrow()
        .iter()
        .map(|(_, d)| *d)
        .collect::<Vec<_>>();
    assert_eq!(
        (posted_down, output_down, red_while_held, posted),
        (vec![true], true, true, vec![true, false]),
        "plain held mic must post down, show red while held and post up without a capture lease"
    );
    stop_owner(&mut rig);
}

#[test]
fn ordinary_input_red_a_guard_timed_hold_never_fires_without_capture() {
    let start = Instant::now();
    let mut rig = rex_input_rig_with_config(start, timed_config(false));
    rig.start();
    slow_loop(&mut rig, start, 0..=300);
    rig.owner.push_key(16, true);
    let held = slow_loop(&mut rig, start, 315..=900);
    rig.owner.push_key(16, false);
    let up = slow_loop(&mut rig, start, 915..=990);
    assert!(!held.ready_seen && !up.ready_seen && !held.admitted_seen && !up.admitted_seen);
    assert!(
        rig.calls.borrow().is_empty(),
        "timed tap/hold must stay gated on capture proof: {:?}",
        rig.calls.borrow()
    );
    assert!(!rig.engine.output_down());
    stop_owner(&mut rig);
}

// AIDEV-NOTE: intentional RED (review correction 1 and 3). Main pauses >50ms while the
// real Actor keeps reading healthily. The queued key1 down is >50ms old at delivery and
// must never activate; the already accepted held ordinary mic must NOT be released by
// main-side starvation; a fresh later gesture works.
#[test]
fn ordinary_input_red_stale_backlog_healthy_actor_keeps_held_mic_and_rejects_old_down() {
    let start = Instant::now();
    let mut rig = rex_input_rig(start);
    rig.start();
    for tick in 0..=200 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_key(16, true);
    for tick in 201..=230 {
        separated_tick(&mut rig, start, tick, 5);
    }
    assert_eq!(
        rig.downs(),
        1,
        "precondition: mic accepted at normal cadence"
    );
    rig.owner.push_key(6, true);
    for tick in 231..=300 {
        rig.clock.set(start + ms(tick));
        rig.owner.step();
    }
    let paused = rig.displays.diagnostics()["creator-micro"].clone();
    assert!(
        paused.last_failure.as_ref().is_none_or(|f| !f.active),
        "precondition: Actor stayed healthy while main paused: {paused:?}"
    );
    let mut stale = 0;
    for tick in 301..=340 {
        stale += separated_tick(&mut rig, start, tick, 5).activations.len();
    }
    let mic_still_owned = rig.engine.output_down();
    let calls_after_pause = rig
        .calls
        .borrow()
        .iter()
        .map(|(_, d)| *d)
        .collect::<Vec<_>>();
    rig.owner.push_key(6, false);
    for tick in 341..=380 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_key(6, true);
    let mut fresh = 0;
    for tick in 381..=420 {
        fresh += separated_tick(&mut rig, start, tick, 5).activations.len();
    }
    rig.owner.push_key(6, false);
    rig.owner.push_key(16, false);
    for tick in 421..=460 {
        separated_tick(&mut rig, start, tick, 5);
    }
    let all_calls = rig
        .calls
        .borrow()
        .iter()
        .map(|(_, d)| *d)
        .collect::<Vec<_>>();
    assert_eq!(
        (
            stale,
            mic_still_owned,
            calls_after_pause,
            fresh,
            all_calls,
            rig.engine.output_down()
        ),
        (0, true, vec![true], 1, vec![true, false], false),
        "(stale activations, mic owned after pause, posts after pause, fresh activations, posts, owned at end)"
    );
    stop_owner(&mut rig);
}

// Guard (must stay green before and after repair): a blocked output write stops Actor
// reads; >50ms without host empty reads releases owned mic even though main keeps polling.
#[test]
fn ordinary_input_guard_blocked_write_actor_releases_owned_mic() {
    let start = Instant::now();
    let mut rig = rex_input_rig(start);
    rig.start();
    for tick in 0..=200 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.set_gate(Gate::Write, true);
    rig.owner.push_key(16, true);
    for tick in 201..=215 {
        separated_tick(&mut rig, start, tick, 5);
    }
    let accepted = rig.downs();
    let writes = rig.owner.snapshot().write_reports;
    for tick in 216..=320 {
        separated_tick(&mut rig, start, tick, 5);
    }
    let blocked = rig.owner.snapshot().write_reports == writes;
    let released = !rig.engine.output_down();
    let calls = rig
        .calls
        .borrow()
        .iter()
        .map(|(_, d)| *d)
        .collect::<Vec<_>>();
    rig.owner.set_gate(Gate::Write, false);
    assert_eq!(
        (accepted, blocked, released, calls),
        (1, true, true, vec![true, false]),
        "(mic accepted, write stayed blocked, owned output released, posts)"
    );
    stop_owner(&mut rig);
}

/// Delegating sink: identical real CreatorMicroDisplay, except the controller's
/// separate transport_epoch query can be made unavailable (try-lock contention).
struct EpochGate(
    crate::creator_micro::CreatorMicroDisplay,
    Rc<std::cell::Cell<bool>>,
);
impl DisplaySink for EpochGate {
    fn id(&self) -> &str {
        self.0.id()
    }
    fn start_transport(&mut self) -> anyhow::Result<TransportStart> {
        self.0.start_transport()
    }
    fn stop_transport(&mut self) {
        self.0.stop_transport()
    }
    fn transport_epoch(&self) -> Option<crate::display::TransportEpoch> {
        if self.1.get() {
            None
        } else {
            self.0.transport_epoch()
        }
    }
    fn publish(&mut self, plan: &RenderPlan) -> anyhow::Result<crate::display::PublishOutcome> {
        self.0.publish(plan)
    }
    fn publish_feedback(
        &mut self,
        plan: &RenderPlan,
        feedback: &BTreeMap<crate::device::Address, crate::device::Treatment>,
    ) -> anyhow::Result<crate::display::PublishOutcome> {
        self.0.publish_feedback(plan, feedback)
    }
    fn diagnostics(&self) -> crate::display::DeviceObservation {
        self.0.diagnostics()
    }
    fn poll_input_batch(
        &mut self,
        mode: InputPollMode,
        budget: InputPollBudget,
    ) -> anyhow::Result<InputBatch> {
        self.0.poll_input_batch(mode, budget)
    }
}

// AIDEV-NOTE: review fix 2 RED. Real Endpoint -> frontend bounded delivery across a
// selector epoch boundary while the controller's epoch query is unavailable: the
// Actor's NEW-epoch liveness must never renew the OLD-epoch ownership cache.
#[test]
fn ordinary_review_new_epoch_liveness_never_renews_old_epoch_cache() {
    let start = Instant::now();
    let (display, owner) = creator(device_config(), start, FakeContext::new()).unwrap();
    let unavailable = Rc::new(std::cell::Cell::new(false));
    let mut rig = rex_input_rig(start);
    rig.owner = owner;
    rig.clock = rig.owner.clock();
    rig.displays = DisplaySet::new(vec![Box::new(EpochGate(display, unavailable.clone()))]);
    rig.start();
    for tick in 0..=200 {
        separated_tick(&mut rig, start, tick, 5);
    }
    let old_epoch = rig.turns.epochs["creator-micro"];
    let cached = rig.turns.live["creator-micro"];
    // Old-epoch key record queued AHEAD of a selector boundary; owner then reads
    // both and keeps reading healthily in its NEW epoch.
    rig.owner.push_key(6, true);
    rig.owner.push_selector(1, 6);
    unavailable.set(true);
    for tick in 201..=206 {
        rig.clock.set(start + ms(tick));
        rig.owner.step();
    }
    assert_ne!(
        rig.displays.diagnostics()["creator-micro"]
            .layer
            .as_ref()
            .unwrap()
            .position,
        Some(3),
        "precondition: owner already in the new selector epoch"
    );
    let mut activations = 0;
    let mut renewed = None;
    for tick in 207..=230 {
        rig.clock.set(start + ms(tick));
        rig.owner.step();
        let now = rig.clock.now();
        // Bounded delivery: one record per poll keeps old records ahead.
        activations += rig
            .turns
            .service_transports(
                &mut rig.engine,
                &mut rig.displays,
                vec![],
                InputPollBudget {
                    deadline: now + ms(5),
                    max_raw_frames: 1,
                },
                || now,
                false,
            )
            .activations
            .len();
        assert_eq!(
            rig.turns.epochs["creator-micro"], old_epoch,
            "controller epoch unavailable"
        );
        if let Some(at) = rig.turns.live.get("creator-micro")
            && *at > cached
        {
            renewed.get_or_insert(tick);
        }
    }
    assert_eq!(
        (renewed, activations),
        (None, 0),
        "new-epoch owner liveness must not renew the old-epoch cache or grant authority"
    );
    // Matching evidence recovers only through ordered Reset and physical release.
    unavailable.set(false);
    for tick in 231..=300 {
        activations += separated_tick(&mut rig, start, tick, 5).activations.len();
    }
    assert_eq!(activations, 0, "held key across the boundary never replays");
    rig.owner.push_key(6, false);
    for tick in 301..=340 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_key(6, true);
    for tick in 341..=380 {
        activations += separated_tick(&mut rig, start, tick, 5).activations.len();
    }
    assert!(
        rig.displays.diagnostics()["creator-micro"]
            .layer
            .as_ref()
            .unwrap()
            .position
            == Some(6),
        "new selector observed"
    );
    // Layer 6 is the 'test' layer: key1 binding member test/6 has binding key1.
    assert_eq!(
        activations, 1,
        "fresh press after release navigates in the new epoch"
    );
    stop_owner(&mut rig);
}

// AIDEV-NOTE: sustained-mic-cutoff diagnosis RED (test-only, no fix). User symptom: holding
// the ordinary Hold mic, VoiceInk turns off AND the red held feedback goes out while the
// button is still physically held. Live PID39470 showed input_failed (Actor EmptyReadGap ->
// Lost) every ~2-10s. This drives the real Actor/frontend/controller with the key held across
// a scheduling stall and asserts no chord-up and continuous red until the physical release.
// A 40ms stall is the control (inside the 50ms policy). Expected RED today = the unchanged
// 50ms loss policy (Q4), pinned for a reviewed design decision; NOT a fix.
#[test]
fn sustained_mic_hold_survives_representative_scheduling_stalls_until_physical_release() {
    let mic: crate::device::Address = "creator-micro:rex/16".to_string().try_into().unwrap();
    let mut outcomes = vec![];
    for (case, stall_ms, main_runs_during_stall) in [
        ("control stall 40ms", 40u64, false),
        ("process-wide stall 60ms", 60, false),
        ("process-wide stall 80ms", 80, false),
        ("owner-only stall 60ms", 60, true),
    ] {
        let start = Instant::now();
        let mut rig = rex_input_rig_with_config(start, grace_config(Some(250)));
        rig.start();
        for tick in 0..=200 {
            separated_tick(&mut rig, start, tick, 5);
        }
        rig.owner.push_key(16, true);
        rig.owner.push_key(17, true);
        for tick in 201..=400 {
            separated_tick(&mut rig, start, tick, 5);
        }
        assert_eq!(rig.downs(), 1, "{case}: precondition mic down posted once");
        assert!(
            rig.engine.treatments().contains_key(&mic),
            "{case}: precondition red while held"
        );
        let stall_end = 400 + stall_ms;
        if main_runs_during_stall {
            for tick in 401..=stall_end {
                rig.clock.set(start + ms(tick));
                if tick.is_multiple_of(5) {
                    rig.main();
                }
            }
        } else {
            rig.clock.set(start + ms(stall_end));
        }
        let mut red_lost_at = None;
        for tick in stall_end + 1..=stall_end + 1500 {
            separated_tick(&mut rig, start, tick, 5);
            if red_lost_at.is_none() && !rig.engine.treatments().contains_key(&mic) {
                red_lost_at = Some(tick);
            }
        }
        let while_held = rig
            .calls
            .borrow()
            .iter()
            .map(|(_, d)| *d)
            .collect::<Vec<_>>();
        let failure = rig.displays.diagnostics()["creator-micro"]
            .last_failure
            .clone();
        rig.owner.push_key(16, false);
        rig.owner.push_key(17, false);
        for tick in stall_end + 1501..=stall_end + 1560 {
            separated_tick(&mut rig, start, tick, 5);
        }
        let after = rig
            .calls
            .borrow()
            .iter()
            .map(|(_, d)| *d)
            .collect::<Vec<_>>();
        outcomes.push((
            case,
            while_held,
            red_lost_at.map(|t| t - stall_end),
            after,
            failure.map(|f| f.code),
        ));
        stop_owner(&mut rig);
    }
    for o in &outcomes {
        println!(
            "[sustained-mic] {}: posts while still held={:?} red_lost_ms_after_stall={:?} after release={:?} last_failure={:?}",
            o.0, o.1, o.2, o.3, o.4
        );
    }
    assert!(
        outcomes
            .iter()
            .all(|(_, held, red_lost, after, _)| held == &[true]
                && red_lost.is_none()
                && after == &[true, false]),
        "held mic must keep red and post no chord-up before the physical release: {outcomes:?}"
    );
}

/// Hold the default mic, run `stalls` (start_ms, len_ms, main_runs) with normal 1ms owner /
/// 5ms main cadence between them, optionally physically release before a stall; returns
/// (posts while held, red ever lost while held, posts after final release).
fn sustained_mic_run(
    stalls: &[(u64, u64, bool)],
    release_before_stall: Option<usize>,
    end_ms: u64,
) -> (Vec<bool>, bool, Vec<bool>) {
    sustained_mic_run_with(Some(250), stalls, release_before_stall, end_ms)
}
fn sustained_mic_run_with(
    grace: Option<u64>,
    stalls: &[(u64, u64, bool)],
    release_before_stall: Option<usize>,
    end_ms: u64,
) -> (Vec<bool>, bool, Vec<bool>) {
    let mic: crate::device::Address = "creator-micro:rex/16".to_string().try_into().unwrap();
    let start = Instant::now();
    let mut rig = rex_input_rig_with_config(start, grace_config(grace));
    rig.start();
    for tick in 0..=200 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_key(16, true);
    rig.owner.push_key(17, true);
    let mut tick = 201;
    let mut red_lost = false;
    let mut released = false;
    for (index, (at, len, main_runs)) in stalls.iter().copied().enumerate() {
        while tick <= at {
            separated_tick(&mut rig, start, tick, 5);
            red_lost |= !released && rig.downs() > 0 && !rig.engine.treatments().contains_key(&mic);
            tick += 1;
        }
        if release_before_stall == Some(index) {
            rig.owner.push_key(16, false);
            rig.owner.push_key(17, false);
            released = true;
        }
        let end = at + len;
        if main_runs {
            while tick <= end {
                rig.clock.set(start + ms(tick));
                if tick.is_multiple_of(5) {
                    rig.main();
                }
                tick += 1;
            }
        } else {
            tick = end + 1;
            rig.clock.set(start + ms(end));
        }
    }
    while tick <= end_ms {
        separated_tick(&mut rig, start, tick, 5);
        red_lost |= !released && rig.downs() > 0 && !rig.engine.treatments().contains_key(&mic);
        tick += 1;
    }
    let held = rig
        .calls
        .borrow()
        .iter()
        .map(|(_, d)| *d)
        .collect::<Vec<_>>();
    if !released {
        rig.owner.push_key(16, false);
        rig.owner.push_key(17, false);
    }
    for t in end_ms + 1..=end_ms + 60 {
        separated_tick(&mut rig, start, t, 5);
    }
    let after = rig
        .calls
        .borrow()
        .iter()
        .map(|(_, d)| *d)
        .collect::<Vec<_>>();
    stop_owner(&mut rig);
    (held, red_lost, after)
}

// AIDEV-NOTE: sustained-mic grace plan RED (test-only). Within the proposed 250ms anchored
// grace, the reviewed design must keep the owned Hold mic and its red until physical release.
#[test]
fn sustained_mic_grace_red_136ms_and_repeated_recovered_gaps_keep_owned_hold() {
    type Stalls = Vec<(u64, u64, bool)>;
    let cases: [(&str, Stalls); 3] = [
        ("process 136ms", vec![(400, 136, false)]),
        ("owner-only 136ms", vec![(400, 136, true)]),
        (
            "three recovered 120ms gaps",
            vec![(400, 120, false), (900, 120, true), (1400, 120, false)],
        ),
    ];
    let mut results = vec![];
    for (case, stalls) in cases {
        let (held, red_lost, after) = sustained_mic_run(&stalls, None, 2000);
        println!("[grace-red] {case}: held={held:?} red_lost={red_lost} after={after:?}");
        results.push((case, held, red_lost, after));
    }
    assert!(
        results
            .iter()
            .all(|(_, held, red_lost, after)| held == &[true]
                && !red_lost
                && after == &[true, false]),
        "owned Hold mic must survive soft gaps within grace: {results:?}"
    );
}

// Guards (green before and after): beyond grace releases exactly once with no reassert while
// still held; a physical release queued before/during a gap is cleaned promptly, never deferred.
#[test]
fn sustained_mic_grace_guard_expiry_and_physical_release_clean_once() {
    let (held, _, after) = sustained_mic_run(&[(400, 300, false)], None, 2000);
    assert_eq!(
        (held, after),
        (vec![true, false], vec![true, false]),
        "300ms stall exceeds grace: one up, no reassert"
    );
    let (held, _, after) = sustained_mic_run(&[(400, 136, false)], Some(0), 600);
    assert_eq!(
        (held, after),
        (vec![true, false], vec![true, false]),
        "physical up across a gap cleans once"
    );
}

// Paired default-off: without hold_grace_ms the existing 50ms policy still cuts off at 60ms.
#[test]
fn sustained_mic_grace_default_off_keeps_existing_cutoff() {
    for (case, stall) in [
        ("process 60ms", (400, 60, false)),
        ("owner-only 60ms", (400, 60, true)),
    ] {
        let (held, red_lost, after) = sustained_mic_run_with(None, &[stall], None, 2000);
        assert_eq!(
            (held, red_lost, after),
            (vec![true, false], true, vec![true, false]),
            "{case}"
        );
    }
}

// Real Actor, opt-in G=250: hard faults during/around a hold always clean at once and
// never replay; only the typed forward soft gap is preserved.
#[test]
fn sustained_mic_grace_real_actor_hard_faults_clean_immediately() {
    for cause in ["read", "selector", "overflow", "parser"] {
        let start = Instant::now();
        let mut rig = rex_input_rig_with_config(start, grace_config(Some(250)));
        rig.start();
        for tick in 0..=200 {
            separated_tick(&mut rig, start, tick, 5);
        }
        rig.owner.push_key(16, true);
        rig.owner.push_key(17, true);
        for tick in 201..=400 {
            separated_tick(&mut rig, start, tick, 5);
        }
        assert_eq!(rig.downs(), 1, "{cause}: precondition");
        match cause {
            "read" => rig.owner.fail_read(),
            "selector" => rig.owner.push_selector(1, 6),
            "overflow" => {
                for _ in 0..300 {
                    rig.owner.push_rpc(serde_json::json!({"m":"unrelated"}));
                }
            }
            // A balanced but malformed JSON object on the real RPC channel reaches
            // serde_json and fails (`take_json` -> "malformed RPC JSON frame").
            _ => rig.owner.push_raw({
                let body = br#"{"m":}"#;
                let mut r = vec![0u8; 64];
                r[..3].copy_from_slice(&[0x06, 0x02, body.len() as u8]);
                r[3..3 + body.len()].copy_from_slice(body);
                r
            }),
        }
        if cause == "parser" {
            let mut acc = String::from(r#"{"m":}"#);
            assert!(
                crate::creator_micro::take_json_for_tests(&mut acc).is_err(),
                "fixture is a genuine parser fault"
            );
        }
        for tick in 401..=460 {
            separated_tick(&mut rig, start, tick, 5);
        }
        let calls = rig
            .calls
            .borrow()
            .iter()
            .map(|(_, d)| *d)
            .collect::<Vec<_>>();
        assert_eq!(calls, [true, false], "{cause}: hard fault cleans at once");
        for tick in 461..=1500 {
            separated_tick(&mut rig, start, tick, 5);
        }
        assert_eq!(
            rig.calls.borrow().iter().filter(|(_, d)| *d).count(),
            1,
            "{cause}: no replay while still physically held"
        );
        stop_owner(&mut rig);
    }
}

fn rpc_chunk(text: &str) -> Vec<u8> {
    let mut r = vec![0u8; 64];
    r[..3].copy_from_slice(&[0x06, 0x02, text.len() as u8]);
    r[3..3 + text.len()].copy_from_slice(text.as_bytes());
    r
}

// AIDEV-NOTE: review fix 1 RED. Normally scheduled (no >50ms gap) observable incomplete
// input is a HARD boundary for an owned opted-in Hold: immediate up/red-off, hard
// generation advanced, and a later completion or recovered timing must not reassert.
// Control: a fragment completed within ONE owner drain is not observable partial.
#[test]
fn sustained_mic_grace_review_partial_input_without_gap_is_hard() {
    let mic: crate::device::Address = "creator-micro:rex/16".to_string().try_into().unwrap();
    for (case, during_grace) in [
        ("partial outside grace", false),
        ("partial during grace", true),
    ] {
        let start = Instant::now();
        let mut rig = rex_input_rig_with_config(start, grace_config(Some(250)));
        rig.start();
        for tick in 0..=200 {
            separated_tick(&mut rig, start, tick, 5);
        }
        rig.owner.push_key(16, true);
        rig.owner.push_key(17, true);
        for tick in 201..=400 {
            separated_tick(&mut rig, start, tick, 5);
        }
        assert_eq!(rig.downs(), 1, "{case}: precondition");
        let mut tick = 401;
        if during_grace {
            // Process stall, then the owner reports the soft gap and main opens an episode
            // in the SAME instant (before any post-gap drain fence exists).
            rig.clock.set(start + ms(481));
            rig.owner.step();
            rig.main();
            assert!(
                rig.turns.episodes.contains_key("creator-micro"),
                "{case}: in grace"
            );
            assert_eq!(rig.downs(), 1, "{case}: preserved by grace");
            tick = 482;
        }
        // Incomplete JSON object observable at the owner boundary; owner keeps reading
        // empty at normal 1ms cadence (no timing gap).
        rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
        for t in tick..tick + 20 {
            separated_tick(&mut rig, start, t, 5);
        }
        let calls = rig
            .calls
            .borrow()
            .iter()
            .map(|(_, d)| *d)
            .collect::<Vec<_>>();
        assert_eq!(calls, [true, false], "{case}: hard cleanup at once");
        assert!(
            !rig.engine.treatments().contains_key(&mic),
            "{case}: red off"
        );
        // Completion of that frame plus healthy timing later: no reassert while held.
        rig.owner.push_raw(rpc_chunk(r#""unrelated"}"#));
        // A duplicate down for the STILL-held key (e.g. a re-sent frame) must not
        // reassert: hard cleanup keeps held members quarantined until physical release.
        rig.owner.push_key(16, true);
        for t in tick + 20..tick + 600 {
            separated_tick(&mut rig, start, t, 5);
        }
        assert_eq!(
            rig.downs(),
            1,
            "{case}: no replay/reassert while still held"
        );
        stop_owner(&mut rig);
    }
    // Control: a fragment and its completion both read within the same owner drain.
    let start = Instant::now();
    let mut rig = rex_input_rig_with_config(start, grace_config(Some(250)));
    rig.start();
    for tick in 0..=200 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_key(16, true);
    rig.owner.push_key(17, true);
    for tick in 201..=400 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
    rig.owner.push_raw(rpc_chunk(r#""unrelated"}"#));
    for t in 401..=1000 {
        separated_tick(&mut rig, start, t, 5);
    }
    assert_eq!(
        rig.calls
            .borrow()
            .iter()
            .map(|(_, d)| *d)
            .collect::<Vec<_>>(),
        [true],
        "control: completed within one drain is not observable partial"
    );
    stop_owner(&mut rig);
}

/// Opt-in G=250 rig settled with the mic (AG16+17) owned at normal cadence.
fn owned_grace_mic(start: Instant) -> Rig {
    let mut rig = rex_input_rig_with_config(start, grace_config(Some(250)));
    rig.start();
    for tick in 0..=200 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_key(16, true);
    rig.owner.push_key(17, true);
    for tick in 201..=400 {
        separated_tick(&mut rig, start, tick, 5);
    }
    assert_eq!(rig.downs(), 1, "precondition: owned");
    rig
}
fn hard_generation(rig: &Rig) -> u64 {
    rig.owner.hard_generation()
}

// AIDEV-NOTE: partial-exit review RED. EVERY owner-cycle exit that exposes buffered partial
// input (128-count exhaustion, 5ms time budget, Pending read) must finalize hard partial
// state in that SAME owner step, so main's very next turn (no further owner steps) cleans
// the owned Hold. The generation advances once per unresolved partial, not per yield.
#[test]
fn sustained_mic_grace_partial_exit_paths_finalize_on_first_exposure() {
    let mic: crate::device::Address = "creator-micro:rex/16".to_string().try_into().unwrap();
    for (case, during_grace) in [
        ("count", false),
        ("count", true),
        ("budget", false),
        ("pending", false),
        ("pending", true),
    ] {
        let label = format!("{case} during_grace={during_grace}");
        let start = Instant::now();
        let mut rig = owned_grace_mic(start);
        let mut at = 401;
        if during_grace {
            rig.clock.set(start + ms(481));
            rig.owner.step();
            rig.main();
            assert!(
                rig.turns.episodes.contains_key("creator-micro"),
                "{label}: in grace"
            );
            at = 482;
        }
        rig.clock.set(start + ms(at));
        match case {
            "count" => {
                for i in 0..127 {
                    rig.owner
                        .push_rpc(serde_json::json!({"id": 90000 + i, "result": {}}));
                }
                rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
            }
            "budget" => {
                rig.owner
                    .push_rpc(serde_json::json!({"id": 90000, "result": {}}));
                rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
                rig.owner.set_read_step(ms(3));
            }
            _ => {
                rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
                rig.owner.set_gate(Gate::Read, true);
            }
        }
        let before = hard_generation(&rig);
        rig.owner.step();
        rig.owner.set_read_step(Duration::ZERO);
        let after_first = hard_generation(&rig);
        // Main IMMEDIATELY, no further owner step.
        rig.main();
        let calls = rig
            .calls
            .borrow()
            .iter()
            .map(|(_, d)| *d)
            .collect::<Vec<_>>();
        assert_eq!(
            after_first,
            before + 1,
            "{label}: one hard advance in the exposing step"
        );
        assert_eq!(
            calls,
            [true, false],
            "{label}: first exposed partial cleans at once"
        );
        assert!(
            !rig.engine.treatments().contains_key(&mic),
            "{label}: red off"
        );
        // Repeated yields of the SAME unresolved partial: no further advance.
        for t in at + 1..at + 6 {
            rig.clock.set(start + ms(t));
            rig.owner.step();
            rig.main();
        }
        assert_eq!(
            hard_generation(&rig),
            before + 1,
            "{label}: once per unresolved partial"
        );
        // Duplicate held down, then completion and healthy timing: no reassert.
        rig.owner.set_gate(Gate::Read, false);
        rig.owner.push_key(16, true);
        rig.owner.push_raw(rpc_chunk(r#""unrelated"}"#));
        for t in at + 6..at + 600 {
            separated_tick(&mut rig, start, t, 5);
        }
        assert_eq!(rig.downs(), 1, "{label}: no reassert while held");
        stop_owner(&mut rig);
    }
}

// Controls (unchanged policy): a fragment completed within one owner cycle is never hard,
// including when the cycle also ends by count exhaustion; denied up retries at hard cleanup.
#[test]
fn sustained_mic_grace_partial_exit_controls_and_denied_up_retry() {
    let start = Instant::now();
    let mut rig = owned_grace_mic(start);
    let before = hard_generation(&rig);
    rig.clock.set(start + ms(401));
    rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
    rig.owner.push_raw(rpc_chunk(r#""unrelated"}"#));
    rig.owner.step();
    rig.main();
    assert_eq!(
        hard_generation(&rig),
        before,
        "completed within one cycle: not hard"
    );
    assert_eq!(rig.downs(), 1);
    assert!(rig.engine.output_down(), "still owned");
    stop_owner(&mut rig);
}

// AIDEV-NOTE: clustered-gap replay (test-only, offline; reports/sustained-mic-clustered-gap-replay.md).
// Retained PID18421 hold 2, relative to the physical down at 65.482s: owner EmptyReadGaps
// (pre-gap empty -> gap end, ms) 704->754 (50), 818->895 (77), 911->1060 (149), 1076->1134
// (58); live posted up at +1136 (66.618), physical up at +3384. Main cadence during the
// cluster is NOT recorded, so several plausible schedules are modelled, never one "exact" one.
// Logged values are truncated whole ms (as_millis), so each true gap is value..value+1 ms;
// pre-gap times are modelled 1ms earlier so every logged gap is strictly > 50ms here.
const HOLD2_GAPS: [(u64, u64); 4] = [(703, 754), (817, 895), (910, 1060), (1075, 1134)];
const REPLAY_ZERO: u64 = 1000;

#[derive(Clone, Copy, Debug)]
enum MainSchedule {
    /// Owner thread stalls; main keeps its loop at `cadence` ms (owner-only stalls).
    OwnerOnly(u64),
    /// Owner and main both stall for each gap (process-wide), main `cadence` otherwise.
    ProcessWide(u64),
    /// Main itself is not scheduled from the first gap's pre-gap time until `until` (rel ms),
    /// owner gaps as logged.
    MainStalled { cadence: u64, until: u64 },
    /// Main not scheduled in (from, until) rel ms; owner gaps as logged.
    MainPaused { cadence: u64, from: u64, until: u64 },
    /// One main turn ENTERS at `at` but its body (after service/feedback) runs until
    /// `until`; the owner keeps running meanwhile. Normal cadence otherwise.
    MainBody { cadence: u64, at: u64, until: u64 },
}

#[derive(Debug, Default)]
struct ReplayTrace {
    /// (rel ms, chord down?) for every post.
    posts: Vec<(u64, bool)>,
    /// (rel ms, event) controller episode transitions observed after each main turn.
    episodes: Vec<(i64, String)>,
    red_lost_at: Option<u64>,
    main_turns_in_cluster: usize,
}

fn rel(start: Instant, at: Instant) -> i64 {
    if at >= start {
        (at - start).as_millis() as i64 - REPLAY_ZERO as i64
    } else {
        -((start - at).as_millis() as i64) - REPLAY_ZERO as i64
    }
}

/// Replays `gaps` during one opted-in G=250 hold of the real mic; physical up at `up` rel ms.
fn clustered_gap_replay(gaps: &[(u64, u64)], schedule: MainSchedule, up: u64) -> ReplayTrace {
    clustered_gap_replay_at(Instant::now(), gaps, schedule, up)
}
/// Same State turn order and timing-journal hooks as `State::step_with_clock`: entry,
/// service, feedback, body end, capture request, wake calculation, return.
fn journal_turn_begin(rig: &mut Rig) -> TurnOutcome {
    let now = rig.clock.now();
    diag::timing::turn_entry(now);
    let result = rig.turns.service_transports(
        &mut rig.engine,
        &mut rig.displays,
        vec![],
        InputPollBudget {
            deadline: now + ms(5),
            max_raw_frames: 128,
        },
        || now,
        false,
    );
    rig.displays
        .publish_feedback(&rig.plan, &rig.engine.treatments());
    result
}
fn journal_turn_end(rig: &mut Rig) -> Instant {
    let now = rig.clock.now();
    diag::timing::body_end(now);
    rig.turns
        .request_captures(&mut rig.engine, &mut rig.displays, now);
    let wake = rig
        .engine
        .next_deadline()
        .into_iter()
        .chain(rig.turns.next_capture_wake())
        .min()
        .map_or(now + ms(10), |at| at.min(now + ms(10)))
        .max(now);
    diag::timing::turn_return(now, wake);
    wake
}
fn clustered_gap_replay_at(
    start: Instant,
    gaps: &[(u64, u64)],
    schedule: MainSchedule,
    up: u64,
) -> ReplayTrace {
    let mic: crate::device::Address = "creator-micro:rex/16".to_string().try_into().unwrap();
    let mut rig = rex_input_rig_with_config(start, grace_config(Some(250)));
    rig.start();
    for tick in 0..REPLAY_ZERO {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.push_key(16, true);
    rig.owner.push_key(17, true);
    let mut trace = ReplayTrace::default();
    let mut last_episode: Option<(i64, Vec<i64>, bool)> = None;
    let mut seen_calls = 0;
    let (first_pre, last_end) = (gaps[0].0, gaps[gaps.len() - 1].1);
    let mut body_open = false;
    for r in 0..=up + 60 {
        let tick = REPLAY_ZERO + r;
        rig.clock.set(start + ms(tick));
        if r == up {
            rig.owner.push_key(16, false);
            rig.owner.push_key(17, false);
        }
        let in_owner_gap = gaps.iter().any(|(pre, end)| r > *pre && r < *end);
        let main_runs = match schedule {
            MainSchedule::OwnerOnly(c) => r.is_multiple_of(c),
            MainSchedule::ProcessWide(c) => !in_owner_gap && r.is_multiple_of(c),
            MainSchedule::MainStalled { cadence, until } => {
                !(r > first_pre && r < until) && (r.is_multiple_of(cadence) || r == until)
            }
            MainSchedule::MainPaused {
                cadence,
                from,
                until,
            } => !(r > from && r < until) && (r.is_multiple_of(cadence) || r == until),
            MainSchedule::MainBody { cadence, at, until } => {
                !(r > at && r <= until) && (r.is_multiple_of(cadence) || r == until + 1)
            }
        };
        if !in_owner_gap {
            rig.owner.step();
        }
        if let MainSchedule::MainBody { until, .. } = schedule
            && r == until
            && body_open
        {
            journal_turn_end(&mut rig);
            body_open = false;
        }
        if !main_runs {
            continue;
        }
        let outcome = journal_turn_begin(&mut rig);
        if matches!(schedule, MainSchedule::MainBody { at, .. } if r == at) {
            body_open = true;
        } else {
            journal_turn_end(&mut rig);
        }
        if std::env::var_os("BECKON_REPLAY_VERBOSE").is_some()
            && r >= first_pre
            && r <= last_end + 40
        {
            println!(
                "[turn] +{r} live={:?} episode={:?} processed={:?} drain={:?} hard_base={:?} hard_seen={:?} failures={:?} input_failures={:?}",
                rig.turns.live.get("creator-micro").map(|a| rel(start, *a)),
                rig.turns.episodes.get("creator-micro").map(|e| (
                    rel(start, e.anchor),
                    e.boundary,
                    e.tainted
                )),
                rig.turns.processed.get("creator-micro"),
                rig.turns.drains.get("creator-micro").map(|d| (
                    d.seq,
                    rel(start, d.at),
                    d.frontier
                )),
                rig.turns.hard_base.get("creator-micro"),
                rig.turns.hard_seen.get("creator-micro"),
                outcome.control_failures.len(),
                outcome.input_failures.len(),
            );
        }
        if r >= first_pre && r <= last_end + 5 {
            trace.main_turns_in_cluster += 1;
        }
        for (_, down) in rig.calls.borrow().iter().skip(seen_calls) {
            trace.posts.push((r, *down));
        }
        seen_calls = rig.calls.borrow().len();
        let now_episode = rig.turns.episodes.get("creator-micro").map(|e| {
            (
                rel(start, e.anchor),
                e.deadlines
                    .values()
                    .map(|d| rel(start, *d))
                    .collect::<Vec<_>>(),
                e.tainted,
            )
        });
        if now_episode != last_episode {
            let event = match (&last_episode, &now_episode) {
                (None, Some((a, d, t))) => format!("start anchor={a} deadlines={d:?} tainted={t}"),
                (Some(_), None) => {
                    let released = trace.posts.last().is_some_and(|(at, d)| *at == r && !*d);
                    if released {
                        "end: expiry/cleanup (up posted)".into()
                    } else {
                        "end: recovery".into()
                    }
                }
                (Some(_), Some((a, d, t))) => {
                    format!("changed anchor={a} deadlines={d:?} tainted={t}")
                }
                (None, None) => unreachable!(),
            };
            trace.episodes.push((r as i64, event));
            last_episode = now_episode;
        }
        if r < up
            && rig.downs() > 0
            && trace.red_lost_at.is_none()
            && !rig.engine.treatments().contains_key(&mic)
        {
            trace.red_lost_at = Some(r);
        }
    }
    stop_owner(&mut rig);
    trace
}

/// Every post as (rel ms, down?), plus whether the first up came before the physical up.
fn replay_posts(gaps: &[(u64, u64)], schedule: MainSchedule) -> (Vec<(u64, bool)>, Option<u64>) {
    let t = clustered_gap_replay(gaps, schedule, HOLD2_UP);
    if std::env::var_os("BECKON_REPLAY_VERBOSE").is_some() {
        println!(
            "[replay] {schedule:?} gaps={gaps:?} posts={:?} red_lost_at={:?} episodes={:?}",
            t.posts, t.red_lost_at, t.episodes
        );
    }
    let early = t
        .posts
        .iter()
        .find(|(at, d)| !*d && *at < HOLD2_UP)
        .map(|(at, _)| *at);
    (t.posts, early.or(t.red_lost_at))
}
const HOLD2_UP: u64 = 3384;

// AIDEV-NOTE: intentional RED under the CURRENT reviewed policy (ignored so the suite stays
// green; run with --ignored). Exact retained hold-2 owner gaps with main NOT scheduled from
// the end of gap 2 (+895) until +1136 (= live 66.618). The episode anchored at gap 2's pre-gap
// (+817, deadline +1067) expires on the first main turn: chord-up at +1136 while still held.
// This is the 250ms policy boundary acting on a >250ms main+owner stall, not an unreviewed bug.
#[test]
#[ignore = "intentional RED: current 250ms anchored-grace policy boundary (hold-2 replay)"]
fn clustered_gap_replay_red_hold2_main_stalled_through_cluster_keeps_hold() {
    let (posts, early) = replay_posts(
        &HOLD2_GAPS,
        MainSchedule::MainPaused {
            cadence: 5,
            from: 895,
            until: 1136,
        },
    );
    assert_eq!(
        early, None,
        "held mic must not post an up before the physical release: {posts:?}"
    );
}

// Controls (green): the SAME owner gap chronology with main scheduled normally, or with main
// stalling only during each owner gap, recovers between gaps and keeps the hold; shorter
// bursts seen on holds 1/3/5 survive even with main stalled across the whole burst.
#[test]
fn clustered_gap_replay_controls_keep_hold_until_physical_release() {
    type Case = (&'static str, Vec<(u64, u64)>, MainSchedule);
    let cases: Vec<Case> = vec![
        (
            "hold-2 gaps, owner-only, main 5ms",
            HOLD2_GAPS.to_vec(),
            MainSchedule::OwnerOnly(5),
        ),
        (
            "hold-2 gaps, owner-only, main 10ms",
            HOLD2_GAPS.to_vec(),
            MainSchedule::OwnerOnly(10),
        ),
        (
            "hold-2 gaps, process-wide per gap, main 5ms",
            HOLD2_GAPS.to_vec(),
            MainSchedule::ProcessWide(5),
        ),
        (
            "hold-2 gaps, process-wide per gap, main 10ms",
            HOLD2_GAPS.to_vec(),
            MainSchedule::ProcessWide(10),
        ),
        (
            "hold-2 gaps, main paused only from +900",
            HOLD2_GAPS.to_vec(),
            MainSchedule::MainPaused {
                cadence: 5,
                from: 900,
                until: 1136,
            },
        ),
        (
            "hold-1 159ms burst, main stalled across it",
            vec![(703, 782), (800, 863)],
            MainSchedule::MainStalled {
                cadence: 5,
                until: 865,
            },
        ),
        (
            "single 149ms gap, main stalled across it",
            vec![(910, 1060)],
            MainSchedule::MainStalled {
                cadence: 5,
                until: 1062,
            },
        ),
    ];
    for (case, gaps, schedule) in cases {
        let (posts, early) = replay_posts(&gaps, schedule);
        assert_eq!(early, None, "{case}: {posts:?}");
        assert_eq!(
            posts.iter().filter(|(_, d)| *d).count(),
            1,
            "{case}: one down"
        );
        assert!(
            posts.last().is_some_and(|(at, d)| !*d && *at >= HOLD2_UP),
            "{case}: up after physical: {posts:?}"
        );
    }
}

// Policy guard (green): one continuous >250ms owner silence with main running releases at
// anchor+250 exactly once and never reasserts while held (the bounded-safety contract).
#[test]
fn clustered_gap_replay_guard_single_long_silence_releases_once() {
    let (posts, early) = replay_posts(&[(703, 1134)], MainSchedule::OwnerOnly(5));
    assert!(
        early.is_some_and(|at| (953..=960).contains(&at)),
        "{posts:?}"
    );
    assert_eq!(
        posts.iter().filter(|(_, d)| *d).count(),
        1,
        "no reassert: {posts:?}"
    );
}

// Diagnostic sweep (ignored; prints only): first up per main schedule over the exact hold-2
// gaps. Run with --ignored --nocapture.
#[test]
#[ignore = "diagnostic sweep, prints only"]
fn clustered_gap_replay_schedule_sweep() {
    let up = |s| replay_posts(&HOLD2_GAPS, s).1;
    let stalled: Vec<_> = [
        900u64, 950, 951, 952, 953, 955, 960, 1000, 1040, 1059, 1060, 1100, 1136,
    ]
    .into_iter()
    .map(|u| {
        (
            u,
            up(MainSchedule::MainStalled {
                cadence: 5,
                until: u,
            }),
        )
    })
    .collect();
    println!("[sweep] main unscheduled from first pre-gap +703 until U: {stalled:?}");
    let paused: Vec<_> = [600u64, 703, 754, 817, 860, 895, 896, 900, 910, 1000]
        .into_iter()
        .map(|f| {
            (
                f,
                up(MainSchedule::MainPaused {
                    cadence: 5,
                    from: f,
                    until: 1136,
                }),
            )
        })
        .collect();
    println!("[sweep] main unscheduled from F until +1136: {paused:?}");
    let cadence: Vec<_> = [5u64, 10, 15, 20, 25, 30, 40, 50, 60, 100]
        .into_iter()
        .map(|c| {
            (
                c,
                up(MainSchedule::OwnerOnly(c)),
                up(MainSchedule::ProcessWide(c)),
            )
        })
        .collect();
    println!("[sweep] main cadence C (owner-only, process-wide): {cadence:?}");
}

// AIDEV-NOTE: expiry-timing diagnostic (reports/sustained-mic-expiry-timing-diagnostics.md).
// Real Actor replay with the State turn hooks; asserts the ONE typed expiry group decoded
// from the actual write path. Times are relative ms to the press (REPLAY_ZERO).
fn expiry_capture(schedule: MainSchedule) -> (Vec<(u64, bool)>, Vec<diag::ExpiryTiming>, u64) {
    let capture = diag::Capture::start();
    let t = clustered_gap_replay_at(capture.origin(), &HOLD2_GAPS, schedule, HOLD2_UP);
    let groups = diag::decode_expiry(&capture.records());
    (t.posts, groups, capture.dropped())
}
fn rel_us(us: Option<u64>) -> Option<i64> {
    us.map(|us| (us / 1000) as i64 - REPLAY_ZERO as i64)
}

#[test]
fn expiry_timing_late_entry_records_original_anchor_deadline_and_previous_turn() {
    let (posts, groups, dropped) = expiry_capture(MainSchedule::MainPaused {
        cadence: 5,
        from: 895,
        until: 1136,
    });
    assert_eq!(
        posts,
        [(5, true), (1136, false)],
        "unchanged expiry behaviour"
    );
    assert_eq!(dropped, 0);
    assert_eq!(
        groups.len(),
        1,
        "exactly one group, only on the actual release"
    );
    let g = &groups[0];
    assert!(g.complete, "{g:?}");
    assert_eq!(rel_us(g.current_entry), Some(1136));
    assert_eq!(
        rel_us(g.anchor),
        Some(817),
        "original anchor, not expiry time"
    );
    assert_eq!(rel_us(g.deadline), Some(1067));
    let prev_entry = rel_us(g.previous_entry).unwrap();
    let wake = rel_us(g.previous_wake).unwrap();
    assert!((890..=895).contains(&prev_entry), "{g:?}");
    assert!(wake <= 905, "{g:?}");
    assert!(
        g.current_entry.unwrap() - g.previous_wake.unwrap() >= 230_000,
        "late entry"
    );
    assert!(
        g.previous_body_end.unwrap() - g.previous_entry.unwrap() < 5_000,
        "short body"
    );
    assert!(g.current_turn.is_some(), "{g:?}");
    assert_eq!(
        g.previous_turn.map(|p| p + 1),
        g.current_turn,
        "adjacent turn ids"
    );
    assert_eq!(
        (g.ownership_released, g.cleanup_pending),
        (Some(true), false)
    );
    assert!(
        g.recovery_blocked != 0,
        "a recovery gate is reported as blocked: {g:?}"
    );
}

#[test]
fn expiry_timing_long_body_is_distinguished_from_late_entry() {
    // Turn enters at +895 (episode open, anchor 817) and its body runs to +1136.
    let (posts, groups, _) = expiry_capture(MainSchedule::MainBody {
        cadence: 5,
        at: 895,
        until: 1136,
    });
    assert!(posts.iter().any(|(_, d)| !*d), "{posts:?}");
    assert_eq!(groups.len(), 1, "{groups:?}");
    let g = &groups[0];
    assert!(g.complete);
    let body = g.previous_body_end.unwrap() - g.previous_entry.unwrap();
    // Entry may precede the long turn's requested wake (negative lateness = not late).
    let late = g
        .current_entry
        .unwrap()
        .saturating_sub(g.previous_wake.unwrap());
    println!("[expiry-long-body] {g:?}");
    assert_eq!(
        rel_us(g.previous_entry),
        Some(895),
        "the long turn itself is previous"
    );
    assert_eq!(rel_us(g.anchor), Some(817));
    assert_eq!(rel_us(g.deadline), Some(1067));
    assert!(body >= 230_000, "long body: {g:?}");
    assert!(
        late < 10_000,
        "entry was not late relative to its wake: {g:?}"
    );
}

#[test]
fn expiry_timing_recovery_and_disabled_emit_nothing_and_never_change_behaviour() {
    let (posts, groups, _) = expiry_capture(MainSchedule::OwnerOnly(5));
    assert_eq!(posts, [(5, true), (HOLD2_UP + 1, false)]);
    assert!(groups.is_empty(), "recovered episodes emit nothing");
    // Diagnostics off: identical behaviour for the expiring schedule.
    let off = clustered_gap_replay(
        &HOLD2_GAPS,
        MainSchedule::MainPaused {
            cadence: 5,
            from: 895,
            until: 1136,
        },
        HOLD2_UP,
    );
    assert_eq!(off.posts, [(5, true), (1136, false)]);
}
