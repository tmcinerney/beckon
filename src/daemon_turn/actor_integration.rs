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
/// KeyPoster for the REAL `SystemEmitter`: records every attempted post; while `fail_up` is set, ups fail with
/// an unknown (not proven-no-output) error, so the emitter keeps its cleanup claim (pulse-up debt).
#[derive(Clone)]
struct DebtPoster {
    calls: Rc<RefCell<Vec<(Chord, bool)>>>,
    fail_up: Rc<std::cell::Cell<bool>>,
}
impl crate::switches::KeyPoster for DebtPoster {
    fn post(&mut self, chord: &Chord, down: bool) -> anyhow::Result<()> {
        self.calls.borrow_mut().push((chord.clone(), down));
        if !down && self.fail_up.get() {
            anyhow::bail!("injected unknown pulse-up failure");
        }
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
    // enter-timing-forward contract change: the periodic refresh that used to overlap D (and invalidate the
    // proof) is now deferred by the bounded [D-20, D+10) reservation and flushed afterwards. The hold fires
    // exactly once, from a consumed covering proof, never from receipt time alone, never as a release tap.
    let start = Instant::now();
    let mut rig = rex_input_rig_with_config(start, timed_config(false));
    rig.start();
    let mut deadline = None;
    let mut writes_at = vec![];
    let mut fired_proof = None;
    let mut last = rig.owner.snapshot().write_reports;
    for tick in 0..=900 {
        if tick == 125 {
            rig.owner.push_key(16, true);
        }
        if tick == 700 {
            rig.owner.push_key(16, false);
        }
        separated_tick(&mut rig, start, tick, 5);
        if deadline.is_none() && tick >= 125 {
            deadline = rig.engine.next_hold_deadline("creator-micro");
        }
        let now = rig.owner.snapshot().write_reports;
        if now != last {
            writes_at.push(start + ms(tick));
            last = now;
        }
        if deadline.is_some_and(|d| start + ms(tick) < d) {
            assert_eq!(rig.downs(), 0, "nothing fires before D");
        }
        // The turn that posted the pulse CONSUMED a capture: its original observation is recorded as the
        // controller's timed history (only a Consumed outcome writes it) and must cover [D, D+10).
        if fired_proof.is_none() && rig.downs() == 1 {
            fired_proof = rig.turns.observed_at.get("creator-micro").copied();
        }
    }
    let d =
        deadline.expect("a legitimately admitted timed press must establish its original deadline");
    let proof = fired_proof.expect("hold pulse posted together with a consumed capture");
    assert!(
        proof >= d && proof < d + ms(10),
        "consumed proof covers D within [D, D+10): proof={:?} d={:?}",
        proof.duration_since(start),
        d.duration_since(start)
    );
    let first_write_in_window = writes_at.iter().find(|at| **at >= d - ms(20) && **at < d);
    assert!(
        first_write_in_window.is_none(),
        "no NEW refresh write starts inside [D-20, D): {writes_at:?}"
    );
    assert!(
        writes_at.iter().any(|at| *at >= d + ms(10)),
        "deferred refresh is flushed after the window"
    );
    assert_eq!(
        rig.downs(),
        1,
        "exactly one hold pulse from a consumed covering proof"
    );
    assert!(
        rig.calls
            .borrow()
            .iter()
            .all(|(c, _)| format!("{c:?}").contains("modifiers: 4")),
        "only the hold chord, never a release tap: {:?}",
        rig.calls.borrow()
    );
    assert!(!rig.engine.output_down());
    rig.owner.stop();
    for _ in 0..20 {
        rig.owner.step();
    }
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

// AIDEV-NOTE: Enter timed-cancellation reproduction (reports/enter-timed-cancellation-reproduction.md).
// TEST ONLY. Live PID83928: every AG18 down ControllerAccepted (two_chord, not ambiguous), CaptureExpired
// ~15ms later, no post. This drives the real Actor/frontend/controller/Switches in the State turn order
// (service -> publish_feedback -> request_captures) with the live Enter action on rex/18 and its cues.
fn enter_config(pending_cue: bool) -> DeviceConfig {
    let mut config = device_config();
    config.definition.keys.insert(
        "send-or-newline".into(),
        crate::device::Key {
            members: vec!["creator-micro:rex/18".to_string().try_into().unwrap()],
            binding: None,
            action: Some("send-or-newline".into()),
            effects: pending_cue.then(|| "enter-cue".into()),
        },
    );
    config.definition.actions.insert(
        "send-or-newline".into(),
        Action::TapHoldChords {
            tap_keys: vec!["enter".into()],
            hold_keys: vec!["cmd".into(), "enter".into()],
            hold_ms: 300,
        },
    );
    let t = |c: &str, b: f32| crate::device::Treatment {
        color: c.parse().unwrap(),
        brightness: b,
        motion: crate::render::Motion::Steady,
    };
    config.definition.effects.insert(
        "enter-cue".into(),
        crate::device::Effects {
            pending: Some(t("#FFFFFF", 0.12)),
            hold_fired: Some(t("#3388FF", 0.45)),
            error: Some(crate::device::TimedTreatment {
                treatment: t("#FFB000", 0.5),
                duration_ms: 650,
            }),
            ..Default::default()
        },
    );
    let bindings: Vec<String> = config
        .definition
        .keys
        .values()
        .filter_map(|k| k.binding.clone())
        .collect();
    config.validate(&bindings).unwrap();
    config
}

#[derive(Debug, Default, Clone)]
struct EnterRun {
    posts: Vec<(u64, String, bool)>,
    capture_expired: usize,
    capture_requests: usize,
    ready_seen_while_pending: usize,
    write_reports_during_press: usize,
    quarantined_after_down: Option<u64>,
    /// Actor-side Ready blockers observed (count of owner steps) between the down and the first expiry.
    blockers: std::collections::BTreeMap<&'static str, usize>,
    /// Enter key cue transitions seen after main turns (idle/white/blue/amber).
    cues: Vec<&'static str>,
    /// Typed TapHoldChords decision-window cancels emitted during the run.
    timing_cancels: usize,
}

/// Press AG18 at 1000ms for `held` ms; owner steps every 1ms, main every 5ms (State order); optional LED write
/// latency (`write_ack_ms`): each LED output report stays Pending for that long, as a slow native write would.
fn enter_run(pending_cue: bool, held: u64, write_ack_ms: u64) -> EnterRun {
    enter_run_with(pending_cue, held, write_ack_ms, None)
}
fn enter_run_with(
    pending_cue: bool,
    held: u64,
    write_ack_ms: u64,
    refresh_ms: Option<i64>,
) -> EnterRun {
    enter_run_scripted(
        pending_cue,
        Some(held),
        write_ack_ms,
        refresh_ms,
        &|_, _| {},
        &|_| false,
    )
}
/// `held = None`: the script pushes the up itself. `script(rel_ms, rig)` runs before the owner step;
/// `skip_main(rel_ms)` suppresses main turns (a stalled main while the Actor keeps reading).
fn enter_run_scripted(
    pending_cue: bool,
    held: Option<u64>,
    write_ack_ms: u64,
    refresh_ms: Option<i64>,
    script: &dyn Fn(u64, &mut Rig),
    skip_main: &dyn Fn(u64) -> bool,
) -> EnterRun {
    let held_ms = held.unwrap_or(700);
    let start = Instant::now();
    let mut config = enter_config(pending_cue);
    if let Some(r) = refresh_ms {
        config
            .definition
            .options
            .insert("refresh_ms".into(), toml::Value::Integer(r));
    }
    let mut rig = rex_input_rig_with_config(start, config);
    rig.start();
    for tick in 0..1000 {
        separated_tick(&mut rig, start, tick, 5);
    }
    let mut run = EnterRun::default();
    let writes_before = rig.owner.snapshot().write_reports;
    let mut gate_until = None;
    let capture = diag::Capture::start();
    rig.owner.push_key(18, true);
    let enter: crate::device::Address = "creator-micro:rex/18".to_string().try_into().unwrap();
    for tick in 1000..=1000 + held_ms + 400 {
        if held.is_some_and(|h| tick == 1000 + h) {
            rig.owner.push_key(18, false);
        }
        rig.clock.set(start + ms(tick));
        let writes = rig.owner.snapshot().write_reports;
        if write_ack_ms > 0
            && gate_until.is_none()
            && writes > writes_before
            && tick < 1000 + held_ms
        {
            gate_until = Some(tick + write_ack_ms);
        }
        rig.owner
            .set_gate(Gate::Write, gate_until.is_some_and(|until| tick < until));
        // Script last so its gates/injections win over the default write-latency model.
        script(tick - 1000, &mut rig);
        rig.owner.step();
        if run.capture_expired == 0
            && tick >= 1000
            && rig.turns.requests.contains_key("creator-micro")
        {
            for blocker in rig.owner.ready_blockers() {
                *run.blockers.entry(blocker).or_default() += 1;
            }
        }
        if tick.is_multiple_of(5) && !skip_main(tick - 1000) {
            let had = rig.turns.requests.get("creator-micro").copied();
            rig.main();
            let cue = match rig.engine.treatments().get(&enter).map(|t| t.color) {
                None => "idle",
                Some(c) if c == "#FFFFFF".parse().unwrap() => "white",
                Some(c) if c == "#3388FF".parse().unwrap() => "blue",
                Some(c) if c == "#FFB000".parse().unwrap() => "amber",
                Some(_) => "other",
            };
            if run.cues.last() != Some(&cue) {
                run.cues.push(cue);
            }
            let recs = capture.records();
            run.capture_expired += recs
                .iter()
                .filter(|r| r.code == Code::CaptureExpired)
                .count();
            run.timing_cancels += recs.iter().filter(|r| r.code == Code::TimingCancel).count();
            if rig
                .turns
                .requests
                .get("creator-micro")
                .is_some_and(|r| Some(*r) != had)
            {
                run.capture_requests += 1;
            }
            if let Some(r) = rig.turns.requests.get("creator-micro")
                && rig
                    .displays
                    .capture_evidence("creator-micro", r.id)
                    .is_some()
            {
                run.ready_seen_while_pending += 1;
            }
            if run.quarantined_after_down.is_none()
                && tick > 1000
                && rig.engine.next_hold_deadline("creator-micro").is_none()
                && tick < 1000 + held_ms
            {
                run.quarantined_after_down = Some(tick - 1000);
            }
        }
        for (chord, down) in rig.calls.borrow().iter().skip(run.posts.len()) {
            run.posts.push((tick - 1000, format!("{chord:?}"), *down));
        }
    }
    run.write_reports_during_press = rig.owner.snapshot().write_reports - writes_before;
    drop(capture);
    stop_owner(&mut rig);
    run
}

const ENTER: &str = "code: 36, modifiers: 0";
const CMD_ENTER: &str = "code: 36, modifiers: 8";

fn posted(run: &EnterRun, chord: &str) -> Vec<bool> {
    run.posts
        .iter()
        .filter(|(_, c, _)| c.contains(chord))
        .map(|(_, _, d)| *d)
        .collect()
}

// Formerly intentional RED (live PID83928 repro); GREEN after enter-timing-forward. Two INDEPENDENT tests so a
// tap failure cannot mask the hold result. Pending white cue + template 400ms periodic refresh, real Actor.
#[test]
fn enter_timed_red_tap_127ms_posts_enter_on_release() {
    let run = enter_run(true, 127, 0);
    println!("[enter-red tap] {run:?}");
    assert_eq!(posted(&run, ENTER), [true, false], "{run:?}");
    assert!(posted(&run, CMD_ENTER).is_empty(), "{run:?}");
    assert!(
        run.posts.iter().all(|(at, _, _)| *at >= 127),
        "tap posts at/after release: {run:?}"
    );
    assert_eq!(
        run.cues,
        ["idle", "white", "idle"],
        "idle before delivery, white pending, idle: {run:?}"
    );
}

#[test]
fn enter_timed_red_hold_1000ms_posts_cmd_enter_once() {
    let run = enter_run(true, 1000, 0);
    println!("[enter-red hold] {run:?}");
    assert_eq!(posted(&run, CMD_ENTER), [true, false], "{run:?}");
    assert!(
        run.posts[0].0 >= 300 && run.posts[0].0 < 320,
        "fires in [D, D+10] window + turn: {run:?}"
    );
    assert_eq!(
        run.cues,
        ["idle", "white", "blue", "idle"],
        "white pending, blue hold-fired, idle: {run:?}"
    );
    assert!(
        posted(&run, ENTER).is_empty(),
        "no Enter on release after a hold: {run:?}"
    );
}

// Control (green): the SAME real path with no pending cue and no periodic LED refresh in the press window
// posts tap Enter on release and hold Cmd+Enter once at >=300ms. Proves the timed gesture itself is sound and
// that LED output in flight is what blocks capture Ready.
#[test]
fn enter_timed_control_without_led_output_posts_tap_and_hold() {
    let tap = enter_run_with(false, 127, 0, Some(60_000));
    assert_eq!(posted(&tap, ENTER), [true, false], "{tap:?}");
    assert_eq!(tap.capture_expired, 0);
    let hold = enter_run_with(false, 1000, 0, Some(60_000));
    assert_eq!(posted(&hold, CMD_ENTER), [true, false], "{hold:?}");
    assert!(posted(&hold, ENTER).is_empty(), "{hold:?}");
    assert!(
        hold.posts[0].0 >= 300,
        "hold fires at/after 300ms: {hold:?}"
    );
}

// Gate: a periodic refresh due inside [D-20, D+10) must not invalidate the decision proof. The fixture
// shifts the press so the template 400ms refresh lands near D for a range of phases.
#[test]
fn enter_timed_hold_survives_periodic_refresh_near_deadline_all_phases() {
    let mut failures = vec![];
    // Dense sweep: refresh writes land everywhere from well before D-20 through D+10 (e.g. 280 -> +302).
    for refresh in (250i64..=300).chain([400]) {
        let run = enter_run_with(true, 1000, 0, Some(refresh));
        if posted(&run, CMD_ENTER) != [true, false] || !posted(&run, ENTER).is_empty() {
            failures.push((refresh, run.posts.clone(), run.cues.clone()));
        }
    }
    assert!(
        failures.is_empty(),
        "refresh near D broke the hold: {failures:?}"
    );
}

// Gate (bounded D-lite): the periodic refresh comes due just before D and its native write is SLOW (blocked
// across D). Without a reservation the refresh bumps the revision, discards the capture and keeps output in
// flight through [D, D+10): the hold fails closed. With the reservation it is deferred and flushed after.
#[test]
fn enter_timed_slow_refresh_write_across_deadline_is_deferred_by_reservation() {
    let gate =
        |rel: u64, rig: &mut Rig| rig.owner.set_gate(Gate::Write, (285..=318).contains(&rel));
    let run = enter_run_scripted(true, Some(1000), 0, Some(290), &gate, &|_| false);
    println!("[slow-refresh] {run:?}");
    assert_eq!(posted(&run, CMD_ENTER), [true, false], "{run:?}");
    assert!(posted(&run, ENTER).is_empty(), "{run:?}");
}

// ---- enter-timing-forward negative/boundary gates (real Actor + frontend + controller) ----
// Measured fixture offsets: the down's original receipt is rel 1 (D = rel 301); an up pushed at rel N is
// received at rel N. So `held` 300 = a 299 ms gesture, 301 = exactly 300 ms (tie), 302 = 301 ms.
#[test]
fn enter_timed_gate_299_300_301_and_tie() {
    let tap = enter_run(true, 300, 0);
    assert_eq!(
        posted(&tap, ENTER),
        [true, false],
        "299ms is a tap: {tap:?}"
    );
    assert!(posted(&tap, CMD_ENTER).is_empty(), "{tap:?}");
    let tie = enter_run(true, 301, 0);
    assert!(
        tie.posts.is_empty(),
        "300ms up processed before the D proof: no output, no retro hold: {tie:?}"
    );
    assert_eq!(tie.cues, ["idle", "white", "idle"], "{tie:?}");
    let hold = enter_run(true, 302, 0);
    assert_eq!(
        posted(&hold, CMD_ENTER),
        [true, false],
        "301ms is a hold: {hold:?}"
    );
    assert!(
        posted(&hold, ENTER).is_empty(),
        "no release Enter after a hold: {hold:?}"
    );
}

#[test]
fn enter_timed_gate_fresh_pre_deadline_up_delivered_after_deadline_taps() {
    // Main stalls over D..D+10 while the Actor keeps reading; the up (receipt rel 290 < D) is delivered at rel
    // 320 with fresh original metadata. It classifies as a tap, never buried by the D+10 cancel.
    let run = enter_run_scripted(true, Some(290), 0, None, &|_, _| {}, &|rel| {
        (286..320).contains(&rel)
    });
    assert_eq!(posted(&run, ENTER), [true, false], "{run:?}");
    assert!(posted(&run, CMD_ENTER).is_empty(), "{run:?}");
    assert!(run.posts.iter().all(|(at, _, _)| *at >= 320), "{run:?}");
}

#[test]
fn enter_timed_gate_stale_pre_deadline_up_fails_closed() {
    // Same, but delivery is well over 50 ms after the original up receipt (exactly 50 ms is still fresh):
    // stale provenance never classifies.
    let run = enter_run_scripted(true, Some(290), 0, None, &|_, _| {}, &|rel| {
        (286..370).contains(&rel)
    });
    assert!(run.posts.is_empty(), "stale up: no tap, no hold: {run:?}");
    assert_eq!(run.cues.last(), Some(&"idle"), "{run:?}");
}

#[test]
fn enter_timed_gate_real_faults_cancel_without_replay_and_clear_cue() {
    // Real causes during the pending hold cancel it (no tap, no hold, no replay) and clear the white cue.
    for (cause, at) in [
        ("selector", 150u64),
        ("selector", 295),
        ("loss", 150),
        ("loss", 299),
        ("overflow", 200),
        ("partial", 200),
        ("silence", 150),
    ] {
        let injected = std::cell::Cell::new(false);
        let inject = |rel: u64, rig: &mut Rig| {
            if rel == at && !injected.replace(true) {
                match cause {
                    "selector" => rig.owner.push_selector(1, 2),
                    "loss" => rig.owner.fail_read(),
                    "overflow" => {
                        for _ in 0..300 {
                            rig.owner.push_rpc(serde_json::json!({"m":"unrelated"}));
                        }
                    }
                    "partial" => {
                        // A truncated RPC chunk: a partial frame left buffered.
                        let mut report = vec![0; 64];
                        report[..3].copy_from_slice(&[6, 2, 10]);
                        report[3..13].copy_from_slice(b"{\"m\":\"v.oa");
                        rig.owner.push_raw(report);
                    }
                    _ => {}
                }
            }
            if cause == "silence" {
                rig.owner.set_gate(Gate::Read, (at..at + 80).contains(&rel));
            }
        };
        let run = enter_run_scripted(true, Some(1000), 0, None, &inject, &|_| false);
        assert!(
            run.posts.is_empty(),
            "{cause}@{at}: cancel, never fire or replay: {run:?}"
        );
        assert_eq!(
            run.cues.last(),
            Some(&"idle"),
            "{cause}@{at}: cue cleared: {run:?}"
        );
        assert!(!run.cues.contains(&"blue"), "{cause}@{at}: {run:?}");
    }
}

#[test]
fn enter_timed_gate_blocked_or_failed_output_and_reservation_expiry() {
    // A write blocked across the whole window (urgent white cue still in flight) means no proof: one typed
    // TimingCancel at D+10, no output, no extension, and lighting flushes once the reservation ends.
    // (a) A write blocked long enough to silence the Actor (>50 ms) is a real cause: silence watchdog cancel.
    let run = enter_run_scripted(
        true,
        Some(1000),
        0,
        None,
        &|rel, rig: &mut Rig| rig.owner.set_gate(Gate::Write, rel < 330),
        &|_| false,
    );
    assert!(run.posts.is_empty(), "{run:?}");
    assert_eq!(run.cues.last(), Some(&"idle"), "{run:?}");
    // (b) A refresh write that STARTED before the reservation (rel ~272) and stays blocked across [D, D+10)
    // while liveness stays fresh (<50 ms): no covering proof, so exactly one typed TimingCancel at D+10, no
    // extension, no output; lighting flushes after the window.
    let sweep: Vec<_> = (270u64..=280)
        .map(|from| {
            let gate = move |rel: u64, rig: &mut Rig| {
                rig.owner
                    .set_gate(Gate::Write, (from..from + 44).contains(&rel))
            };
            (
                from,
                enter_run_scripted(true, Some(1000), 0, Some(250), &gate, &|_| false),
            )
        })
        .collect();
    let windowed: Vec<_> = sweep
        .iter()
        .filter(|(_, run)| run.timing_cancels > 0)
        .collect();
    assert_eq!(
        windowed.len(),
        sweep.len(),
        "every phase exercises the decision-window cancel: {sweep:?}"
    );
    for (from, run) in &windowed {
        assert!(run.posts.is_empty(), "@{from}: {run:?}");
        assert_eq!(run.timing_cancels, 1, "@{from}: exactly one: {run:?}");
        assert_eq!(run.cues.last(), Some(&"idle"), "@{from}: {run:?}");
    }
    for (from, run) in &sweep {
        assert!(
            posted(run, ENTER).is_empty(),
            "@{from}: never a retro tap: {run:?}"
        );
        assert!(
            posted(run, CMD_ENTER).len() <= 2,
            "@{from}: at most one hold: {run:?}"
        );
    }
}

#[test]
fn enter_timed_gate_one_shot_duplicates_and_rearm() {
    // Duplicate down edges while pending and a duplicate up after release are idempotent; one output each.
    let dup = |rel: u64, rig: &mut Rig| match rel {
        50 | 120 => rig.owner.push_key(18, true),
        700 | 710 => rig.owner.push_key(18, false),
        _ => {}
    };
    let run = enter_run_scripted(true, None, 0, None, &dup, &|_| false);
    assert_eq!(posted(&run, CMD_ENTER), [true, false], "{run:?}");
    assert!(posted(&run, ENTER).is_empty(), "{run:?}");
    // Back-to-back: a tap, then a hold on a fresh press, each exactly once.
    let seq = |rel: u64, rig: &mut Rig| match rel {
        100 => rig.owner.push_key(18, false),
        200 => rig.owner.push_key(18, true),
        800 => rig.owner.push_key(18, false),
        _ => {}
    };
    let run = enter_run_scripted(true, None, 0, None, &seq, &|_| false);
    assert_eq!(posted(&run, ENTER), [true, false], "{run:?}");
    assert_eq!(posted(&run, CMD_ENTER), [true, false], "{run:?}");
}

#[test]
fn enter_timed_gate_repeated_refresh_and_multiple_reservations_never_starve() {
    // Five back-to-back holds with a 30 ms refresh: every hold fires once; lighting writes keep flowing.
    let mut holds = 0;
    for refresh in [30i64, 60] {
        let run = enter_run_with(true, 1000, 0, Some(refresh));
        holds += usize::from(posted(&run, CMD_ENTER) == [true, false]);
        assert!(
            run.write_reports_during_press > 1000 / refresh as usize / 2,
            "refresh not starved: {run:?}"
        );
    }
    assert_eq!(holds, 2);
}

#[test]
fn enter_timed_gate_coalesced_down_up_in_one_read_fails_closed_then_rearms() {
    // Down and up of the same control in one batch: same-batch ambiguity is kept (no ordered metadata proves
    // otherwise). No tap, no hold; a later fresh press still works.
    let script = |rel: u64, rig: &mut Rig| match rel {
        0 => rig.owner.push_key(18, false),
        200 => rig.owner.push_key(18, true),
        320 => rig.owner.push_key(18, false),
        _ => {}
    };
    let run = enter_run_scripted(true, None, 0, None, &script, &|_| false);
    assert!(
        run.posts.iter().all(|(at, _, _)| *at >= 320),
        "coalesced edge posts nothing: {run:?}"
    );
    assert!(posted(&run, CMD_ENTER).is_empty(), "{run:?}");
    assert_eq!(
        posted(&run, ENTER),
        [true, false],
        "fresh press after the coalesced one taps: {run:?}"
    );
}

// ---- enter-timing-forward review fixes (reports/enter-timing-forward-code-review.md) ----

/// Two independent TapHoldChords controls on one Rex device: rex/18 (Enter / Cmd+Enter) and rex/12 (Tab / Cmd+Tab).
fn two_timed_config() -> DeviceConfig {
    let mut config = enter_config(true);
    config.definition.keys.insert(
        "tab-or-switch".into(),
        crate::device::Key {
            members: vec!["creator-micro:rex/12".to_string().try_into().unwrap()],
            binding: None,
            action: Some("tab-or-switch".into()),
            effects: Some("enter-cue".into()),
        },
    );
    config.definition.actions.insert(
        "tab-or-switch".into(),
        Action::TapHoldChords {
            tap_keys: vec!["tab".into()],
            hold_keys: vec!["cmd".into(), "tab".into()],
            hold_ms: 300,
        },
    );
    let bindings: Vec<String> = config
        .definition
        .keys
        .values()
        .filter_map(|k| k.binding.clone())
        .collect();
    config.validate(&bindings).unwrap();
    config
}
const TAB: &str = "code: 48, modifiers: 0";
const CMD_TAB: &str = "code: 48, modifiers: 8";

/// Warm real Actor rig (1000 separated ticks) returning (rig, start); press time is start+1000.
fn warm_enter_rig(config: DeviceConfig) -> (Rig, Instant) {
    let start = Instant::now();
    let mut rig = rex_input_rig_with_config(start, config);
    rig.start();
    for tick in 0..1000 {
        separated_tick(&mut rig, start, tick, 5);
    }
    (rig, start)
}
fn chord_posts(rig: &Rig, chord: &str) -> Vec<bool> {
    rig.calls
        .borrow()
        .iter()
        .filter(|(c, _)| format!("{c:?}").contains(chord))
        .map(|(_, d)| *d)
        .collect()
}
fn enter_addr() -> crate::device::Address {
    "creator-micro:rex/18".to_string().try_into().unwrap()
}

// Review defect 1 RED. A partial frame is exposed by one owner drain (hard generation advances, NO Reset) and
// completed by the NEXT owner drain, both between main turns. Main's next poll is nonpartial/Continuous/fresh
// with an unchanged epoch, but a changed hard generation. A pending Enter must be invalidated: no tap, no hold,
// no replay, white cleared; a fresh subsequent press works.
#[test]
fn enter_review_fix1_resolved_partial_hard_fault_cancels_pending_enter() {
    for (case, release_rel) in [("release-before-D", 150u64), ("held-through-D", 700)] {
        let (mut rig, start) = warm_enter_rig(enter_config(true));
        let press = 1000;
        rig.owner.push_key(18, true);
        for tick in press..=press + 102 {
            separated_tick(&mut rig, start, tick, 5);
        }
        assert!(
            rig.engine.tap_hold_pending("creator-micro"),
            "{case}: pending"
        );
        // Main at 1105 consumes/releases the outstanding lease. Between that and the next main turn (1110) the
        // owner runs two drains: one exposes a partial and yields Pending (hard generation +1, no Reset), the next
        // completes it. Main's 1110 poll is therefore nonpartial with fresh liveness and unchanged epoch.
        for t in press + 103..=press + 105 {
            separated_tick(&mut rig, start, t, 5);
        }
        let before = hard_generation(&rig);
        rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
        rig.owner.set_gate(Gate::Read, true);
        let mut exposed_at = None;
        for t in press + 106..press + 110 {
            rig.clock.set(start + ms(t));
            rig.owner.step();
            if exposed_at.is_none() && hard_generation(&rig) != before {
                exposed_at = Some(t);
                rig.owner.set_gate(Gate::Read, false);
                rig.owner.push_raw(rpc_chunk(r#""unrelated"}"#));
            }
        }
        assert!(
            exposed_at.is_some_and(|t| t < press + 109),
            "{case}: exposed then completed before main"
        );
        assert_eq!(
            hard_generation(&rig),
            before + 1,
            "{case}: one hard advance, resolved (before={before})"
        );
        // The poll main will see is nonpartial, Continuous, unquarantined (no Reset): only the generation changed.
        let blockers = rig.owner.ready_blockers();
        assert!(
            !blockers.contains(&"actor_quarantined") && !blockers.contains(&"overflow"),
            "{case}: no Reset/overflow: {blockers:?}"
        );
        let tick = press + 109;
        let mut ready_poll_seen = false;
        for t in tick + 2..=press + release_rel + 400 {
            if t == press + release_rel {
                rig.owner.push_key(18, false);
            }
            rig.clock.set(start + ms(t));
            rig.owner.step();
            if t.is_multiple_of(5) {
                rig.main();
                if !ready_poll_seen {
                    ready_poll_seen = true;
                    assert!(
                        rig.turns.live.contains_key("creator-micro"),
                        "{case}: liveness fresh at the controller poll"
                    );
                    assert!(
                        !rig.engine.tap_hold_pending("creator-micro"),
                        "{case}: first main poll after the resolved hard partial invalidates pending"
                    );
                    assert!(
                        !rig.engine.treatments().contains_key(&enter_addr()),
                        "{case}: white cleared"
                    );
                }
            }
        }
        assert!(
            rig.calls.borrow().is_empty(),
            "{case}: no tap/hold/replay: {:?}",
            rig.calls.borrow()
        );
        // Fresh subsequent press works.
        let base = press + release_rel + 401;
        rig.owner.push_key(18, true);
        for t in base..base + 100 {
            if t == base + 80 {
                rig.owner.push_key(18, false);
            }
            separated_tick(&mut rig, start, t, 5);
        }
        assert_eq!(
            chord_posts(&rig, ENTER),
            [true, false],
            "{case}: fresh press taps"
        );
        stop_owner(&mut rig);
    }
}

// Control (unchanged policy): a fragment exposed and completed within ONE owner drain is never hard; the
// pending Enter survives and taps.
#[test]
fn enter_review_fix1_same_drain_completed_fragment_is_not_hard() {
    let (mut rig, start) = warm_enter_rig(enter_config(true));
    rig.owner.push_key(18, true);
    for tick in 1000..1100 {
        separated_tick(&mut rig, start, tick, 5);
    }
    let before = hard_generation(&rig);
    rig.clock.set(start + ms(1101));
    rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
    rig.owner.push_raw(rpc_chunk(r#""unrelated"}"#));
    rig.owner.step();
    assert_eq!(hard_generation(&rig), before);
    for t in 1102..1400 {
        if t == 1150 {
            rig.owner.push_key(18, false);
        }
        separated_tick(&mut rig, start, t, 5);
    }
    assert_eq!(
        chord_posts(&rig, ENTER),
        [true, false],
        "{:?}",
        rig.calls.borrow()
    );
    stop_owner(&mut rig);
}

// Review defect 2 RED. A (rex/18) starts at 0 and its decision window fails (B's urgent cue write is blocked
// across [D_A, D_A+10), so no proof covers it); B (rex/12) starts at 285 (D_B ~ 585). A's timeout must not cancel B: B's short release taps, and
// separately B held through D_B consumes its own covering proof.
#[test]
fn enter_review_fix2_timeout_is_per_control_not_device_wide() {
    for (case, b_release) in [("b-tap", 400u64), ("b-hold", 900)] {
        let (mut rig, start) = warm_enter_rig(two_timed_config());
        let p = 1000;
        rig.owner.push_key(18, true);
        for t in p..=p + 1100 {
            rig.clock.set(start + ms(t));
            let rel = t - p;
            // B's press makes its white cue an URGENT write at ~D_A-15; that write is blocked across
            // [D_A, D_A+10), so A has no covering proof (A times out). B's own D is ~585.
            if rel == 285 {
                rig.owner.push_key(12, true);
            }
            if rel == b_release {
                rig.owner.push_key(12, false);
            }
            if rel == 1000 {
                rig.owner.push_key(18, false);
            }
            rig.owner.set_gate(Gate::Write, (286..=320).contains(&rel));
            rig.owner.step();
            if t.is_multiple_of(5) {
                rig.main();
            }
        }
        assert!(
            chord_posts(&rig, ENTER).is_empty() && chord_posts(&rig, CMD_ENTER).is_empty(),
            "{case}: A failed closed: {:?}",
            rig.calls.borrow()
        );
        if case == "b-tap" {
            assert_eq!(
                chord_posts(&rig, TAB),
                [true, false],
                "{case}: B taps: {:?}",
                rig.calls.borrow()
            );
            assert!(chord_posts(&rig, CMD_TAB).is_empty(), "{case}");
        } else {
            assert_eq!(
                chord_posts(&rig, CMD_TAB),
                [true, false],
                "{case}: B holds once: {:?}",
                rig.calls.borrow()
            );
            assert!(chord_posts(&rig, TAB).is_empty(), "{case}");
        }
        stop_owner(&mut rig);
    }
}

// Review defect 2, batched UPS: the downs (rel 0 / 40) are delivered in separate polls; only the two ups (rel 100
// / 120) arrive in one batch during the 95..125 main stall. Different starts, each control taps once.
#[test]
fn enter_review_fix2_batched_edges_with_different_starts_stay_independent() {
    let (mut rig, start) = warm_enter_rig(two_timed_config());
    let p = 1000;
    rig.owner.push_key(18, true);
    for t in p..=p + 700 {
        rig.clock.set(start + ms(t));
        let rel = t - p;
        if rel == 40 {
            rig.owner.push_key(12, true);
        }
        if rel == 100 {
            rig.owner.push_key(18, false);
        }
        if rel == 120 {
            rig.owner.push_key(12, false);
        }
        rig.owner.step();
        // Main stalled 95..125: both ups arrive in one batch (receipts stay fresh, < 50 ms).
        if t.is_multiple_of(5) && !(95..125).contains(&rel) {
            rig.main();
        }
    }
    assert_eq!(
        chord_posts(&rig, ENTER),
        [true, false],
        "{:?}",
        rig.calls.borrow()
    );
    assert_eq!(
        chord_posts(&rig, TAB),
        [true, false],
        "{:?}",
        rig.calls.borrow()
    );
    stop_owner(&mut rig);
}

// True four-edge single batch (A down, B down, A up, B up all in one poll): same-control down+up coalescing is
// ambiguous and pinned to existing policy: no output from either control, then fresh presses rearm and tap.
#[test]
fn enter_review_fix2_four_edges_in_one_batch_are_ambiguous_then_rearm() {
    let (mut rig, start) = warm_enter_rig(two_timed_config());
    let p = 1000;
    for t in p..=p + 400 {
        rig.clock.set(start + ms(t));
        match t - p {
            1 => rig.owner.push_key(18, true),
            3 => rig.owner.push_key(12, true),
            20 => rig.owner.push_key(18, false),
            22 => rig.owner.push_key(12, false),
            200 => rig.owner.push_key(18, true),
            260 => rig.owner.push_key(18, false),
            270 => rig.owner.push_key(12, true),
            330 => rig.owner.push_key(12, false),
            _ => {}
        }
        rig.owner.step();
        // Main stalled from rel 0 to 30: all four edges arrive in the rel-30 poll.
        if t.is_multiple_of(5) && !(0..30).contains(&(t - p)) {
            rig.main();
        }
        if t - p == 30 {
            assert!(
                rig.calls.borrow().is_empty(),
                "coalesced batch posts nothing: {:?}",
                rig.calls.borrow()
            );
        }
    }
    assert_eq!(
        chord_posts(&rig, ENTER),
        [true, false],
        "only the fresh press taps: {:?}",
        rig.calls.borrow()
    );
    assert_eq!(
        chord_posts(&rig, TAB),
        [true, false],
        "only the fresh press taps: {:?}",
        rig.calls.borrow()
    );
    stop_owner(&mut rig);
}

// Review defect 3 RED. Hold fires once (blue). Then capture history starves for > 50 ms (continuous refresh
// writes keep every capture from completing) while fresh input keeps liveness healthy. A duplicate held down is
// injected before any up. The fired one-shot latch and held membership must survive: blue stays, no second pulse,
// no release Enter; a fresh press after the physical release works.
#[test]
fn enter_review_fix3_capture_starvation_preserves_fired_one_shot() {
    let mut config = enter_config(true);
    config
        .definition
        .options
        .insert("refresh_ms".into(), toml::Value::Integer(10));
    let (mut rig, start) = warm_enter_rig(config);
    let p = 1000;
    rig.owner.push_key(18, true);
    let mut ack_from = 0;
    let mut last_writes = rig.owner.snapshot().write_reports;
    let mut blue_until = None;
    let mut starved_at_dup = false;
    let mut timing_reset = 0;
    for t in p..=p + 900 {
        rig.clock.set(start + ms(t));
        let rel = t - p;
        if rel == 420 || rel == 470 {
            // Duplicate held down(s), no up, AFTER capture history has starved (> 50 ms without a consumed capture).
            starved_at_dup |= rig
                .turns
                .observed_at
                .get("creator-micro")
                .is_none_or(|at| rig.clock.now().saturating_duration_since(*at) > ms(50))
                || timing_reset > 0;
            rig.owner.push_key(18, true);
        }
        if rel == 700 {
            rig.owner.push_key(18, false);
        }
        let w = rig.owner.snapshot().write_reports;
        if w != last_writes {
            last_writes = w;
            ack_from = rel;
        }
        // After firing, every write takes 6 ms: output always in flight, captures never become Ready.
        rig.owner
            .set_gate(Gate::Write, rel > 310 && rel < 690 && rel < ack_from + 6);
        rig.owner.step();
        if t.is_multiple_of(5) {
            let had = rig.turns.observed_at.contains_key("creator-micro");
            rig.main();
            if rel > 310 && had && !rig.turns.observed_at.contains_key("creator-micro") {
                timing_reset += 1; // the capture-starvation watchdog fired
            }
            if rel > 310 && rel < 700 {
                let blue = rig
                    .engine
                    .treatments()
                    .get(&enter_addr())
                    .is_some_and(|t| t.color == "#3388FF".parse().unwrap());
                if !blue && blue_until.is_none() {
                    blue_until = Some(rel);
                }
            }
        }
    }
    assert_eq!(
        chord_posts(&rig, CMD_ENTER),
        [true, false],
        "exactly one pulse: {:?}",
        rig.calls.borrow()
    );
    assert!(
        chord_posts(&rig, ENTER).is_empty(),
        "no release Enter: {:?}",
        rig.calls.borrow()
    );
    assert_eq!(
        blue_until, None,
        "blue (fired) stays until physical release"
    );
    assert!(
        timing_reset > 0,
        "capture-history starvation watchdog actually fired after the pulse"
    );
    assert!(
        starved_at_dup,
        "duplicate down arrived while capture history was starved"
    );
    // Fresh press after release works.
    rig.owner.push_key(18, true);
    for t in p + 901..p + 1000 {
        if t == p + 980 {
            rig.owner.push_key(18, false);
        }
        separated_tick(&mut rig, start, t, 5);
    }
    assert_eq!(
        chord_posts(&rig, ENTER),
        [true, false],
        "fresh press taps: {:?}",
        rig.calls.borrow()
    );
    stop_owner(&mut rig);
}

// Review coverage: pulse-up debt on the CONTROLLER path with the real SystemEmitter. A tap or hold pulse whose up
// fails (unknown error, cleanup claim kept) is retried by repeated advance turns until it succeeds; no new pulse/
// down is posted meanwhile, the debt blocks a re-press from pulsing, and cleanup survives reservations and capture
// starvation. Real Actor + frontend, same State order as `Rig::main`.
#[test]
fn enter_review_pulse_up_debt_retries_on_controller_path_without_new_pulse() {
    for (case, held) in [("tap", 120u64), ("hold", 700)] {
        let start = Instant::now();
        let config = enter_config(true);
        let (display, mut owner) = creator(config.clone(), start, FakeContext::new()).unwrap();
        let clock = owner.clock();
        let calls = Rc::new(RefCell::new(Vec::new()));
        let fail_up = Rc::new(std::cell::Cell::new(false));
        let mut engine = Switches::new(
            std::slice::from_ref(&config),
            crate::switches::SystemEmitter::with_poster(DebtPoster {
                calls: calls.clone(),
                fail_up: fail_up.clone(),
            }),
        )
        .unwrap();
        let mut displays = DisplaySet::new(vec![Box::new(display)]);
        let mut turns = TurnController::new(std::slice::from_ref(&config));
        let mut plan = crate::render::render(&DisplayConfig::default(), &[]).unwrap();
        for (index, key) in plan.keys.iter_mut().take(6).enumerate() {
            key.key = format!("key{}", index + 1);
            key.source = Some("rex".into());
            key.state = Some(crate::render::AgentState::Idle);
        }
        assert!(matches!(
            displays.start_transports()[0].1,
            Ok(TransportStart::Started)
        ));
        let main = |engine: &mut Switches<_>,
                    displays: &mut DisplaySet,
                    turns: &mut TurnController,
                    now| {
            turns.service_transports(
                engine,
                displays,
                vec![],
                InputPollBudget {
                    deadline: now + ms(5),
                    max_raw_frames: 128,
                },
                || now,
                false,
            );
            displays.publish_feedback(&plan, &engine.treatments());
            turns.request_captures(engine, displays, now);
        };
        let enter = enter_addr();
        let p = 1000;
        let mut debt_seen = false;
        for t in 0..=p + 1200 {
            clock.set(start + ms(t));
            let rel = t.saturating_sub(p);
            if t == p {
                fail_up.set(true);
                owner.push_key(18, true);
            }
            if t == p + held {
                owner.push_key(18, false);
            }
            // While debt is outstanding: a re-press (must not pulse) and capture starvation via blocked writes.
            if t == p + held + 30 {
                owner.push_key(18, true);
            }
            if t == p + held + 60 {
                owner.push_key(18, false);
            }
            owner.set_gate(Gate::Write, t > p + held && rel < held + 120);
            if t == p + held + 200 {
                fail_up.set(false);
            }
            owner.step();
            if t.is_multiple_of(5) {
                main(&mut engine, &mut displays, &mut turns, start + ms(t));
                if t > p + held && t < p + held + 200 {
                    debt_seen |= engine.posting_observation().cleanup_pending;
                }
            }
        }
        let calls = calls.borrow();
        let downs = calls.iter().filter(|(_, d)| *d).count();
        let ups = calls.iter().filter(|(_, d)| !*d).count();
        assert!(debt_seen, "{case}: pulse-up debt observed: {calls:?}");
        assert_eq!(
            downs, 1,
            "{case}: exactly one pulse down, no new pulse while in debt: {calls:?}"
        );
        assert!(
            ups >= 2,
            "{case}: failed up retried by repeated advance: {calls:?}"
        );
        assert!(
            !engine.output_down(),
            "{case}: cleanup eventually succeeded"
        );
        assert!(!engine.posting_observation().cleanup_pending, "{case}");
        let chord = if case == "tap" { ENTER } else { CMD_ENTER };
        assert!(
            calls.iter().all(|(c, _)| format!("{c:?}").contains(chord)),
            "{case}: only its own chord: {calls:?}"
        );
        assert!(
            engine
                .treatments()
                .get(&enter)
                .is_none_or(|t| t.color != "#3388FF".parse().unwrap()),
            "{case}"
        );
        owner.stop();
        for _ in 0..20 {
            owner.step();
        }
    }
}

// Review coverage: CHAINED reservations in ONE real frontend. The controller re-installs abutting windows
// ([0,30) then [30,60) then [60,90) relative) while feedback stays unchanged and the 5 ms periodic refresh is
// due throughout. Total contiguous deferral is capped at RESERVATION_MAX (30 ms) across the chain, so the
// refresh is submitted inside the chain instead of being starved for 90 ms.
#[test]
fn enter_review_chained_reservations_in_one_frontend_never_starve() {
    let mut config = enter_config(true);
    config
        .definition
        .options
        .insert("refresh_ms".into(), toml::Value::Integer(5));
    let (mut rig, start) = warm_enter_rig(config);
    let base = start + ms(1000);
    let mut writes_at = vec![];
    let mut last = rig.owner.snapshot().write_reports;
    let treatments = rig.engine.treatments();
    for rel in 0..=120u64 {
        let now = base + ms(rel);
        rig.clock.set(now);
        rig.owner.step();
        if rel.is_multiple_of(5) {
            let window = (rel < 90).then(|| {
                let k = rel / 30;
                (base + ms(k * 30), base + ms(k * 30 + 30))
            });
            rig.displays.reserve_lighting("creator-micro", window);
            rig.displays.publish_feedback(&rig.plan, &treatments);
        }
        let w = rig.owner.snapshot().write_reports;
        if w != last {
            writes_at.push(rel);
            last = w;
        }
    }
    let inside: Vec<_> = writes_at
        .iter()
        .copied()
        .filter(|r| (30..90).contains(r))
        .collect();
    // rel 0..5: the in-flight write of the frame submitted by the last warm-up publish (not a new submit).
    assert!(
        !writes_at.iter().any(|r| (10..30).contains(r)),
        "first 30 ms deferred: {writes_at:?}"
    );
    assert!(
        !inside.is_empty(),
        "refresh starved across the chained reservation: {writes_at:?}"
    );
    assert!(
        writes_at.iter().any(|r| *r >= 90),
        "flushed after the chain: {writes_at:?}"
    );
    stop_owner(&mut rig);
}

// Final-review blocker (real Actor + frontend). Hard-fault cancel (resolved partial between main turns, no Reset)
// -> capture-history watchdog actually runs (slow lighting writes keep every capture from completing while input
// liveness stays fresh) -> duplicate held DOWNs injected only AFTER the watchdog ran -> short "up" window / held
// through a later covering proof window -> physical release. The cancelled physical gesture must never replay (no
// tap, no hold, no revived white/blue); the release clears it; a fresh tap and a fresh hold then work.
fn hard_cancel_then_capture_history_reset(case: &str, release_after_dups: u64) {
    let mut config = enter_config(true);
    config
        .definition
        .options
        .insert("refresh_ms".into(), toml::Value::Integer(10));
    let (mut rig, start) = warm_enter_rig(config);
    let press = 1000;
    rig.owner.push_key(18, true);
    for tick in press..=press + 105 {
        separated_tick(&mut rig, start, tick, 5);
    }
    assert!(
        rig.engine.tap_hold_pending("creator-micro"),
        "{case}: pending"
    );
    // Resolved partial between main turns: hard generation +1, no Reset, no Actor quarantine.
    let before = hard_generation(&rig);
    rig.owner.push_raw(rpc_chunk(r#"{"m":"#));
    rig.owner.set_gate(Gate::Read, true);
    let mut exposed = false;
    for t in press + 106..press + 110 {
        rig.clock.set(start + ms(t));
        rig.owner.step();
        if !exposed && hard_generation(&rig) != before {
            exposed = true;
            rig.owner.set_gate(Gate::Read, false);
            rig.owner.push_raw(rpc_chunk(r#""unrelated"}"#));
        }
    }
    assert!(
        exposed && hard_generation(&rig) == before + 1,
        "{case}: resolved hard partial"
    );
    assert!(
        !rig.owner.ready_blockers().contains(&"actor_quarantined"),
        "{case}: no Actor quarantine"
    );
    rig.clock.set(start + ms(press + 110));
    rig.owner.step();
    rig.main();
    assert!(
        !rig.engine.tap_hold_pending("creator-micro"),
        "{case}: hard fault cancelled the pending gesture"
    );
    assert!(
        rig.engine.held_for(&enter_addr()),
        "{case}: still physically held"
    );
    // Starve capture history: every lighting write stays in flight 6 ms, so no capture completes; input stays live.
    let mut last_writes = rig.owner.snapshot().write_reports;
    let mut ack_from = press + 110;
    let mut watchdog_at = None;
    let mut dups = 0;
    let release_at = std::cell::Cell::new(None);
    let mut revived = vec![];
    for t in press + 111..=press + 1600 {
        rig.clock.set(start + ms(t));
        let w = rig.owner.snapshot().write_reports;
        if w != last_writes {
            last_writes = w;
            ack_from = t;
        }
        let starving = release_at.get().is_none();
        rig.owner
            .set_gate(Gate::Write, starving && t < ack_from + 6);
        if let Some(at) = watchdog_at
            && starving
        {
            // Duplicate held downs strictly after the watchdog actually ran; then release.
            if t == at + 5 || t == at + 40 {
                rig.owner.push_key(18, true);
                dups += 1;
            }
            if t == at + 40 + release_after_dups {
                rig.owner.push_key(18, false);
                release_at.set(Some(t));
            }
        }
        rig.owner.step();
        if t.is_multiple_of(5) {
            let had = rig.turns.observed_at.contains_key("creator-micro");
            rig.main();
            if watchdog_at.is_none() && had && !rig.turns.observed_at.contains_key("creator-micro")
            {
                watchdog_at = Some(t);
            }
            if let Some(cue) = rig.engine.treatments().get(&enter_addr())
                && release_at.get().is_none_or(|r| t < r + 100)
            {
                revived.push((t - press, cue.color));
            }
        }
    }
    assert!(
        watchdog_at.is_some(),
        "{case}: capture-history watchdog actually ran"
    );
    assert_eq!(dups, 2, "{case}: duplicates injected after the watchdog");
    assert!(
        release_at.get().is_some(),
        "{case}: physical release delivered"
    );
    assert!(
        rig.calls.borrow().is_empty(),
        "{case}: no tap/hold/replay: {:?}",
        rig.calls.borrow()
    );
    assert!(
        revived.is_empty(),
        "{case}: no revived white/blue: {revived:?}"
    );
    assert!(
        !rig.engine.held_for(&enter_addr()),
        "{case}: physical release cleared membership"
    );
    // Fresh gestures work (not permanently quarantined).
    let base = press + 1601;
    rig.owner.push_key(18, true);
    for t in base..base + 1000 {
        match t - base {
            80 => rig.owner.push_key(18, false),
            200 => rig.owner.push_key(18, true),
            900 => rig.owner.push_key(18, false),
            _ => {}
        }
        separated_tick(&mut rig, start, t, 5);
    }
    assert_eq!(
        chord_posts(&rig, ENTER),
        [true, false],
        "{case}: fresh tap: {:?}",
        rig.calls.borrow()
    );
    assert_eq!(
        chord_posts(&rig, CMD_ENTER),
        [true, false],
        "{case}: fresh hold: {:?}",
        rig.calls.borrow()
    );
    stop_owner(&mut rig);
}
#[test]
fn enter_final_hard_cancel_capture_reset_duplicate_down_short_window_no_tap() {
    hard_cancel_then_capture_history_reset("short", 20);
}
#[test]
fn enter_final_hard_cancel_capture_reset_duplicate_down_held_no_hold() {
    hard_cancel_then_capture_history_reset("held", 500);
}

// ---- native-readiness bottleneck reproducer (reports/enter-native-readiness-bottleneck-plan.md) ----
// Production `HidDevice::write` = hidapi `hid_write` -> `IOHIDDeviceSetReport` (Apple: "behaves synchronously and
// will block until the report has been issued"). A lighting frame is several 64-byte reports (each RPC JSON chunked
// at 61 bytes), so a frame write occupies the Actor thread for reports x per-report latency, with no reads meanwhile.
// This models that latency on the REAL Actor/frontend/controller and records, per owner step, which Ready
// predicate is false. It does not change production code.
#[derive(Debug, Default)]
#[allow(dead_code)] // `held`/`write_step_ms` are read via Debug output in RED/sweep diagnostics.
struct NativeLatencyRun {
    held: u64,
    write_step_ms: u64,
    posts: Vec<(u64, bool)>,
    timing_cancels: usize,
    capture_expired: usize,
    ready_seen: usize,
    empty_read_gaps: Vec<u64>,
    max_owner_step_ms: u64,
    reports_per_frame_max: usize,
    /// Reports written from the press to D (the white-cue frame and any refresh): frame size in HID reports.
    reports_press_to_d: usize,
    blockers_after_d_minus_20: std::collections::BTreeMap<&'static str, usize>,
    /// (rel ms, RPC method) of each completed write from the press on.
    writes: Vec<(u64, String)>,
}
fn native_latency_run(held: u64, write_step_ms: u64) -> NativeLatencyRun {
    native_latency_run_with_enter_cues(held, write_step_ms, true)
}
fn native_latency_run_with_enter_cues(
    held: u64,
    write_step_ms: u64,
    enter_cues: bool,
) -> NativeLatencyRun {
    let start = Instant::now();
    let mut rig = rex_input_rig_with_config(start, enter_config(enter_cues));
    rig.start();
    for tick in 0..1000 {
        separated_tick(&mut rig, start, tick, 5);
    }
    rig.owner.set_write_step(ms(write_step_ms));
    let capture = diag::Capture::start();
    let mut run = NativeLatencyRun {
        held,
        write_step_ms,
        ..Default::default()
    };
    rig.owner.push_key(18, true);
    let p = 1000u64;
    let mut t = start + ms(p);
    let end = start + ms(p + held + 400);
    let mut next_main = t;
    let mut released = false;
    while t < end {
        let rel = t.duration_since(start + ms(p)).as_millis() as u64;
        if !released && rel >= held {
            rig.owner.push_key(18, false);
            released = true;
        }
        rig.clock.set(t);
        let before_writes = rig.owner.write_reports();
        let methods_before = rig.owner.written_methods().len();
        rig.owner.step();
        for m in rig.owner.written_methods().into_iter().skip(methods_before) {
            run.writes.push((rel, m));
        }
        // A synchronous write advances the shared fake clock: the owner step really took this long.
        let after = rig.clock.now();
        run.max_owner_step_ms = run
            .max_owner_step_ms
            .max(after.duration_since(t).as_millis() as u64);
        run.reports_per_frame_max = run
            .reports_per_frame_max
            .max(rig.owner.write_reports() - before_writes);
        if rel < 300 {
            run.reports_press_to_d += rig.owner.write_reports() - before_writes;
        }
        if (290..=310).contains(&rel) && rig.turns.requests.contains_key("creator-micro") {
            for b in rig.owner.ready_blockers() {
                *run.blockers_after_d_minus_20.entry(b).or_default() += 1;
            }
        }
        t = after.max(t + ms(1));
        if t >= next_main {
            rig.clock.set(t);
            rig.main();
            if let Some(r) = rig.turns.requests.get("creator-micro")
                && rig
                    .displays
                    .capture_evidence("creator-micro", r.id)
                    .is_some()
            {
                run.ready_seen += 1;
            }
            for rec in capture.records() {
                match rec.code {
                    Code::TimingCancel => run.timing_cancels += 1,
                    Code::CaptureExpired => run.capture_expired += 1,
                    Code::EmptyReadGap => run.empty_read_gaps.push(rec.value),
                    _ => {}
                }
            }
            next_main = t + ms(5);
        }
        for (_, down) in rig.calls.borrow().iter().skip(run.posts.len()) {
            run.posts.push((rel, *down));
        }
    }
    stop_owner(&mut rig);
    run
}

// RED (ignored so the suite stays green): with a slow synchronous native write (each 64-byte HID report blocks the
// Actor; Apple: IOHIDDeviceSetReport "behaves synchronously and will block") the corrected hold never fires. At 30-40
// ms/report this reproduces PID52639's shape: decision captures expire and a typed TimingCancel ends the hold.
// At 60 ms it also reproduces the ~60 ms EmptyReadGap cadence. The per-report latency is a MODEL, not a measurement.
#[test]
#[ignore = "RED reproducer: synchronous native LED writes starve the decision capture (live PID52639)"]
fn native_latency_red_hold_never_fires_with_slow_synchronous_writes() {
    let run = native_latency_run(1000, 30);
    println!("[native-latency hold] {run:?}");
    assert_eq!(
        run.posts.iter().map(|p| p.1).collect::<Vec<_>>(),
        [true, false],
        "hold fires once: {run:?}"
    );
}

// Control: a short tap still posts on release under the same latency (taps never need a capture).
#[test]
fn native_latency_control_tap_posts_on_release() {
    let run = native_latency_run(120, 5);
    println!("[native-latency tap] {run:?}");
    assert_eq!(
        run.posts.iter().map(|p| p.1).collect::<Vec<_>>(),
        [true, false],
        "{run:?}"
    );
    assert!(
        run.posts[0].0 >= 120 && run.posts[0].0 < 120 + 60,
        "{run:?}"
    );
}

#[test]
#[ignore = "configuration assessment RED: remove only Enter cues, retain normal lighting and measured write latency"]
fn native_latency_without_enter_cues_hold_reliable_with_periodic_lighting() {
    let run = native_latency_run_with_enter_cues(1000, 30, false);
    println!("[native-latency Enter-cues-off] {run:?}");
    assert!(
        run.writes
            .iter()
            .any(|(_, method)| method == "v.oai.thstatus"),
        "periodic agent/mic lighting must remain enabled"
    );
    assert_eq!(
        run.posts.iter().map(|p| p.1).collect::<Vec<_>>(),
        [true, false],
        "held Cmd+Enter must fire once without Enter cues: {run:?}"
    );
}

#[test]
#[ignore = "diagnostic, prints only"]
fn native_latency_write_schedule() {
    let run = native_latency_run(1000, 0);
    println!("[writes] {:?}", run.writes);
}

#[test]
#[ignore = "diagnostic sweep, prints only"]
fn native_latency_sweep() {
    for step in [0u64, 5, 10, 15, 20, 25, 30, 40, 60] {
        let run = native_latency_run(1000, step);
        println!(
            "[sweep] write_step={step}ms posts={:?} cancels={} expired={} ready={} reports_press_to_D={} gaps={} blockers={:?}",
            run.posts,
            run.timing_cancels,
            run.capture_expired,
            run.ready_seen,
            run.reports_press_to_d,
            run.empty_read_gaps.len(),
            run.blockers_after_d_minus_20
        );
    }
}

// ---- native-I/O diagnostics (reports/enter-native-readiness-instrumentation-review.md) ----
fn write_records(recs: &[diag::Record]) -> Vec<diag::Record> {
    recs.iter()
        .filter(|r| r.code == Code::ActorWrite)
        .copied()
        .collect()
}
fn wcount(flags: u16) -> Option<u16> {
    (flags & (1 << 5) != 0).then_some(flags >> 6)
}
/// Drive one Enter hold of `held` ms under `write_ms` per native report, collecting ALL typed records.
fn io_diag_run(
    held: u64,
    write_ms: u64,
    script: &dyn Fn(u64, &mut Rig),
) -> (Vec<diag::Record>, Rig, Instant, diag::Capture) {
    let start = Instant::now();
    let capture = diag::Capture::start();
    let mut rig = rex_input_rig_with_config(start, enter_config(true));
    rig.start();
    for tick in 0..1000 {
        separated_tick(&mut rig, start, tick, 5);
    }
    let _ = capture.records();
    rig.owner.set_write_step(ms(write_ms));
    rig.owner.push_key(18, true);
    let mut t = start + ms(1000);
    let end = start + ms(1000 + held + 400);
    let mut next_main = t;
    let mut released = false;
    let mut recs = vec![];
    while t < end {
        let rel = t.duration_since(start + ms(1000)).as_millis() as u64;
        if !released && rel >= held {
            rig.owner.push_key(18, false);
            released = true;
        }
        rig.clock.set(t);
        script(rel, &mut rig);
        rig.owner.step();
        let after = rig.clock.now();
        t = after.max(t + ms(1));
        if t >= next_main {
            rig.clock.set(t);
            rig.main();
            next_main = t + ms(5);
        }
        recs.extend(capture.records());
    }
    (recs, rig, start, capture)
}

#[test]
fn io_diag_new_codes_append_after_timing_cancel_preserving_ordinals() {
    let enum_src = include_str!("../input_diagnostics.rs");
    let body = enum_src
        .split("pub enum Code {")
        .nth(1)
        .unwrap()
        .split("\n}")
        .next()
        .unwrap();
    let names: Vec<&str> = body
        .lines()
        .map(str::trim)
        .filter(|l| !l.starts_with("//") && l.ends_with(','))
        .map(|l| l.trim_end_matches(','))
        .collect();
    assert_eq!(names.len(), 75);
    assert_eq!(
        &names[71..],
        [
            "TimingCancel",
            "ActorWrite",
            "CaptureMiss",
            "DeviceReplyError"
        ]
    );
    assert_eq!(Code::TimingCancel as u16, 71);
    assert_eq!(Code::DeviceReplyError as u16, 74);
}

#[test]
fn io_diag_actor_write_30ms_waveform_distinct_commands_with_original_identity() {
    let (recs, mut rig, _start, _cap) = io_diag_run(1000, 30, &|_, _| {});
    let writes = write_records(&recs);
    let cmds = rig.owner.written_commands();
    assert!(writes.len() >= 2, "{writes:?}");
    for w in &writes {
        let span = w.extra[0].expect("span known");
        let max = w.extra[1].expect("max call known");
        let n = wcount(w.flags).expect("count valid");
        assert_eq!(max, 30_000, "max single call = 30 ms model: {w:?}");
        assert!(
            n >= 1 && span >= (u64::from(n) - 1) * 30_000 && span >= max,
            "span covers all attempts: {w:?}"
        );
        if n > 1 {
            assert!(
                span > max,
                "multi-report span is distinct from the max call: {w:?}"
            );
        }
        assert_eq!(w.flags & 0b11000, 0, "complete outcome");
        assert!(w.extra[2].is_some(), "original revision present");
        assert!(w.context.epoch.is_some() && w.context.frontier.is_some());
        assert!(
            cmds.iter().any(|(id, _)| *id as u64 == w.value),
            "value = the command's RPC id: {w:?} {cmds:?}"
        );
    }
    let ids: std::collections::BTreeSet<_> = writes.iter().map(|w| w.value).collect();
    assert_eq!(ids.len(), writes.len(), "one terminal record per command");
    stop_owner(&mut rig);
}

#[test]
fn io_diag_actor_write_failed_and_aborted_terminal_before_retirement() {
    // A native write error after the cue frame's first report: one FAILED terminal record with the attempts so
    // far, emitted before the existing OutputFault/fail path retires the command.
    let seen = std::cell::Cell::new(None);
    let (recs, mut rig, _s, _c) = io_diag_run(200, 0, &|_, rig: &mut Rig| {
        let n = rig.owner.write_reports();
        match seen.get() {
            None => seen.set(Some(n)),
            Some(base) if n == base + 1 => rig.owner.set_write_error(true),
            _ => {}
        }
    });
    rig.owner.set_write_error(false);
    let w = write_records(&recs);
    let failed: Vec<_> = w.iter().filter(|w| w.flags & 0b11000 == 1 << 3).collect();
    assert_eq!(failed.len(), 1, "one FAILED terminal record: {w:?}");
    assert_eq!(
        wcount(failed[0].flags),
        Some(2),
        "first report ok + the failing attempt: {:?}",
        failed[0]
    );
    let fi = recs.iter().position(|r| r == failed[0]).unwrap();
    let oi = recs
        .iter()
        .position(|r| r.code == Code::OutputFault)
        .expect("existing OutputFault path unchanged");
    assert!(
        fi < oi,
        "terminal emitted before the fault retires the command"
    );
    stop_owner(&mut rig);
}

#[test]
fn io_diag_blocked_write_has_no_terminal_record_and_no_zero_latency() {
    // A native call that never returns (Pending): no ActorWrite for that command, never a 0-latency success.
    let (recs, mut rig, _s, _c) = io_diag_run(150, 0, &|rel, rig: &mut Rig| {
        if rel == 2 {
            rig.owner.set_gate(Gate::Write, true);
        }
    });
    for w in write_records(&recs) {
        assert_ne!(w.extra[1], Some(0), "no fabricated zero call time: {w:?}");
    }
    rig.owner.set_gate(Gate::Write, false);
    stop_owner(&mut rig);
}

#[test]
fn io_diag_capture_miss_only_for_accepted_decision_with_original_d() {
    let (recs, mut rig, start, cap) = io_diag_run(1000, 30, &|_, _| {});
    let misses: Vec<_> = recs
        .iter()
        .filter(|r| r.code == Code::CaptureMiss)
        .collect();
    let cancels = recs.iter().filter(|r| r.code == Code::TimingCancel).count();
    let expired = recs
        .iter()
        .filter(|r| r.code == Code::CaptureExpired)
        .count();
    assert_eq!(
        cancels, 1,
        "the 30 ms model still fails closed (diagnostics change nothing)"
    );
    assert_eq!(
        misses.len(),
        1,
        "exactly one miss: the decision request, not background leases ({expired} expiries)"
    );
    let m = misses[0];
    let d_us = m.extra[0].expect("original D known");
    // Record `elapsed_us` is the sink's REAL clock; D and the sample are Actor/main FAKE-clock instants expressed
    // from the same origin. The press was at fake start+1000 ms (+ up to 1 ms delivery); D is that +300 ms.
    let press_fake_us = (start + ms(1000))
        .saturating_duration_since(cap.origin())
        .as_micros() as i64;
    let d_rel = d_us as i64 - press_fake_us;
    assert!(
        (300_000..=301_500).contains(&d_rel),
        "D = original press + 300 ms: {d_rel} ({m:?})"
    );
    let sample = m.extra[1];
    assert!(sample.is_some(), "sample time labelled: {m:?}");
    assert!(m.context.epoch.is_some() && m.value > 0);
    assert_eq!(
        m.flags & diag::miss::UNKNOWN,
        0,
        "an uncontended same-epoch snapshot exists: {m:?}"
    );
    assert!(m.extra[2].is_some(), "known sample has its revision: {m:?}");
    // CONTRACT: the snapshot is the latest retained one taken no later than D+10 and is labelled by its own time
    // (here BEFORE D, as the owner was inside a 30 ms synchronous write across D). It names the actual blocker at
    // that sample (output/job in flight, revision pending) and is NOT claimed to be the state at D.
    let s_us = sample.unwrap();
    println!(
        "[miss] sample-D={}us flags={:#06x}",
        s_us as i64 - d_us as i64,
        m.flags
    );
    assert!(s_us <= d_us + 10_000, "sample at or before D+10: {m:?}");
    assert!(
        m.flags
            & (diag::miss::OUTPUT_INFLIGHT
                | diag::miss::JOB_INFLIGHT
                | diag::miss::REVISION_PENDING)
            != 0,
        "real blocker named: {m:?}"
    );
    let _ = cap.origin();
    stop_owner(&mut rig);
}

#[test]
fn io_diag_capture_miss_contended_snapshot_is_unknown_not_clear() {
    let (recs, mut rig, _s, _c) = io_diag_run(1000, 30, &|rel, rig: &mut Rig| {
        if (300..=312).contains(&rel) {
            // Contend the owner state exactly when the controller would sample it (main runs after this step).
            let _ = rig.owner.with_shared_locked(|| {
                rig.displays
                    .diagnostic_readiness("creator-micro", rig.clock.now())
            });
        }
    });
    // The lock is released before main; assert only the type contract on whatever the miss recorded.
    for m in recs.iter().filter(|r| r.code == Code::CaptureMiss) {
        if m.flags & diag::miss::UNKNOWN != 0 {
            assert!(
                m.flags & 0x1FFF == 0 || m.flags & diag::miss::SAMPLE_IDENTITY_MISMATCH != 0,
                "unknown carries no fake blocker bits: {m:?}"
            );
        }
        assert!(
            m.extra[0].is_some(),
            "D stays known independently of the snapshot"
        );
    }
    assert_eq!(
        rig.owner.with_shared_locked(|| rig
            .displays
            .diagnostic_readiness("creator-micro", rig.clock.now())),
        Err(crate::display::DiagnosticReadinessError::LockBusy),
        "a contended read reports LOCK_BUSY, never stale-as-current"
    );
    stop_owner(&mut rig);
}

#[test]
fn io_diag_no_miss_for_tap_or_working_hold() {
    {
        let (recs, mut rig, _s, _c) = io_diag_run(120, 30, &|_, _| {});
        assert!(
            recs.iter().all(|r| r.code != Code::CaptureMiss),
            "tap: no decision request"
        );
        stop_owner(&mut rig);
    }
    let (recs, mut rig, _s, _c) = io_diag_run(1000, 0, &|_, _| {});
    assert!(!rig.calls.borrow().is_empty(), "fast hold fires");
    assert!(
        recs.iter().all(|r| r.code != Code::CaptureMiss),
        "consumed decision: no miss"
    );
    stop_owner(&mut rig);
}

#[test]
fn io_diag_disabled_changes_no_control_outcome() {
    // Same scenarios with and without a capture: identical posts (diagnostics have no authority).
    for (held, step) in [(120u64, 5u64), (1000, 0), (1000, 30)] {
        let with = native_latency_run(held, step).posts;
        let without = {
            let start = Instant::now();
            let mut rig = rex_input_rig_with_config(start, enter_config(true));
            rig.start();
            for tick in 0..1000 {
                separated_tick(&mut rig, start, tick, 5);
            }
            rig.owner.set_write_step(ms(step));
            rig.owner.push_key(18, true);
            let mut t = start + ms(1000);
            let end = start + ms(1000 + held + 400);
            let mut next_main = t;
            let mut released = false;
            let mut posts = vec![];
            while t < end {
                let rel = t.duration_since(start + ms(1000)).as_millis() as u64;
                if !released && rel >= held {
                    rig.owner.push_key(18, false);
                    released = true;
                }
                rig.clock.set(t);
                rig.owner.step();
                t = rig.clock.now().max(t + ms(1));
                if t >= next_main {
                    rig.clock.set(t);
                    rig.main();
                    next_main = t + ms(5);
                }
                for (_, d) in rig.calls.borrow().iter().skip(posts.len()) {
                    posts.push((rel, *d));
                }
            }
            stop_owner(&mut rig);
            posts
        };
        assert_eq!(
            with.iter().map(|p| p.1).collect::<Vec<_>>(),
            without.iter().map(|p| p.1).collect::<Vec<_>>(),
            "held={held} step={step}"
        );
    }
}

#[test]
fn io_diag_device_reply_error_redacted_signed_and_original_identity() {
    // After a completed lighting command, the device answers with an error. The record carries the command's
    // ORIGINAL id/revision/epoch, the send-complete -> original receipt interval, and only a numeric code.
    let cases: [(serde_json::Value, Option<i64>); 6] = [
        (
            serde_json::json!({"code": -7, "message": "secret panel text"}),
            Some(-7),
        ),
        (serde_json::json!({"code": 0}), Some(0)),
        (serde_json::json!({"code": 3}), Some(3)),
        (serde_json::json!(-2), Some(-2)),
        (serde_json::json!({"message": "private"}), None),
        (serde_json::json!({"code": "E_BUSY"}), None),
    ];
    for (error, expect) in cases {
        let start = Instant::now();
        let capture = diag::Capture::start();
        let mut rig = rex_input_rig_with_config(start, enter_config(true));
        rig.start();
        for tick in 0..1000 {
            separated_tick(&mut rig, start, tick, 5);
        }
        let _ = capture.records();
        let cmds = rig.owner.written_commands();
        let (id, method) = cmds
            .iter()
            .rev()
            .find(|(_, m)| m == "v.oai.thstatus")
            .cloned()
            .expect("a lighting command");
        rig.clock.set(start + ms(1000));
        rig.owner
            .push_rpc(serde_json::json!({"id": id, "method": method, "error": error}));
        for tick in 1000..1010 {
            separated_tick(&mut rig, start, tick, 5);
        }
        let recs = capture.records();
        let r: Vec<_> = recs
            .iter()
            .filter(|r| r.code == Code::DeviceReplyError)
            .collect();
        assert_eq!(r.len(), 1, "{error}: {recs:?}");
        let r = r[0];
        assert_eq!(r.value, id as u64);
        assert_eq!(r.flags & 0b111, 1, "method thstatus");
        assert_eq!(r.flags & (1 << 3), 0, "optional (lighting) reply");
        assert_eq!(
            r.flags & (1 << 4) != 0,
            expect.is_some(),
            "code-valid bit: {error}"
        );
        assert_eq!(
            r.extra[1].map(diag::unzigzag),
            expect,
            "reversible signed code; None never 0: {error}"
        );
        assert!(
            r.extra[0].is_some(),
            "send-complete -> receipt interval known"
        );
        assert!(r.extra[2].is_some(), "original revision");
        let mut line = vec![];
        diag::write_record_for_tests(&mut line, *r).unwrap();
        let line = String::from_utf8(line).unwrap();
        assert!(
            !line.contains("secret") && !line.contains("private") && !line.contains("E_BUSY"),
            "redacted: {line}"
        );
        drop(capture);
        stop_owner(&mut rig);
    }
}

#[test]
fn io_diag_required_status_error_reply_is_recorded_then_existing_fault() {
    // The required device.status reply carries an error: one DeviceReplyError (required bit) BEFORE the existing
    // BadStatusReply hard-fault path, with the status command's original id.
    let start = Instant::now();
    let capture = diag::Capture::start();
    let (display, mut owner) = creator(enter_config(true), start, FakeContext::new()).unwrap();
    owner.auto_status(false);
    let clock = owner.clock();
    let mut displays = DisplaySet::new(vec![Box::new(display)]);
    assert!(matches!(
        displays.start_transports()[0].1,
        Ok(TransportStart::Started)
    ));
    let mut status_id = None;
    for t in 0..40u64 {
        clock.set(start + ms(t));
        owner.step();
        if status_id.is_none() {
            status_id = owner
                .written_commands()
                .into_iter()
                .find(|(_, m)| m == "device.status")
                .map(|(id, _)| id);
            if let Some(id) = status_id {
                owner.push_rpc(
                    serde_json::json!({"id": id, "error": {"code": 5, "message": "nope"}}),
                );
            }
        }
    }
    let recs = capture.records();
    let id = status_id.expect("status sent");
    let r = recs
        .iter()
        .position(|r| r.code == Code::DeviceReplyError)
        .expect("recorded");
    let b = recs
        .iter()
        .position(|r| r.code == Code::BadStatusReply)
        .expect("existing fault path unchanged");
    assert!(r < b);
    assert_eq!(recs[r].value, id as u64);
    assert_eq!(recs[r].flags & 0b111, 2, "method status");
    assert_ne!(recs[r].flags & (1 << 3), 0, "required");
    assert_eq!(recs[r].extra[1].map(diag::unzigzag), Some(5));
    assert!(
        recs.iter()
            .any(|w| w.code == Code::ActorWrite && w.value == id as u64 && w.flags & 0b111 == 2),
        "status write aggregate"
    );
    owner.stop();
    for _ in 0..20 {
        owner.step();
    }
}

// Pending native writes are not attempts: each terminal count equals the reports the device actually received,
// even when one report's native call stays Pending for several owner steps.
#[test]
fn io_diag_pending_is_not_an_attempt() {
    let n0 = std::cell::Cell::new(None);
    let (recs, mut rig, _s, _c) = io_diag_run(150, 0, &|rel, rig: &mut Rig| {
        let n = rig.owner.write_reports();
        if n0.get().is_none() {
            n0.set(Some(n));
        }
        rig.owner.set_gate(
            Gate::Write,
            n == n0.get().unwrap() + 1 && (2..8).contains(&rel),
        );
    });
    rig.owner.set_gate(Gate::Write, false);
    let per = rig.owner.reports_per_command();
    let writes = write_records(&recs);
    assert!(!writes.is_empty());
    for w in &writes {
        assert_eq!(
            wcount(w.flags).map(usize::from),
            per.get(&(w.value as i64)).copied(),
            "attempts == reports received: {w:?}"
        );
    }
    stop_owner(&mut rig);
}

#[test]
fn io_diag_pre_write_snapshot_names_the_in_flight_command() {
    // A slow (30 ms) cue command: the retained snapshot taken before a write names output/job in flight.
    let seen = std::cell::RefCell::new(vec![]);
    let (_recs, mut rig, _s, _c) = io_diag_run(120, 30, &|rel, rig: &mut Rig| {
        if rel < 60
            && let Ok(Some(s)) = rig
                .displays
                .diagnostic_readiness("creator-micro", rig.clock.now())
        {
            seen.borrow_mut().push(s.3);
        }
    });
    assert!(
        seen.borrow()
            .iter()
            .any(|b| b & (diag::miss::OUTPUT_INFLIGHT | diag::miss::JOB_INFLIGHT) != 0),
        "{:?}",
        seen.borrow()
    );
    assert!(
        _recs.iter().all(|r| r.code != Code::OutputFault),
        "no fault path supplied these snapshots"
    );
    stop_owner(&mut rig);
}

// Both observation points exist: with a 30 ms write, consecutive retained snapshots straddle the write call (one
// taken before it, one after), so a consumer can pick the latest sample at or before a deadline.
#[test]
fn io_diag_readiness_cutoff_across_synchronous_write() {
    let gaps = std::cell::RefCell::new(vec![]);
    let (_recs, mut rig, _s, _c) = io_diag_run(120, 30, &|rel, rig: &mut Rig| {
        if (5..40).contains(&rel) {
            let now = rig.clock.now();
            let before = rig
                .displays
                .diagnostic_readiness("creator-micro", now - ms(1))
                .unwrap();
            let after = rig
                .displays
                .diagnostic_readiness("creator-micro", now)
                .unwrap();
            if let (Some(b), Some(a)) = (before, after) {
                let gap = a.0.saturating_duration_since(b.0);
                gaps.borrow_mut().push(gap.as_millis());
                if gap == ms(30) {
                    let readiness = |cutoff| {
                        rig.displays
                            .diagnostic_readiness("creator-micro", cutoff)
                            .unwrap()
                    };
                    assert_eq!(a.0, now, "latest of two eligible samples");
                    assert_eq!(readiness(b.0), Some(b), "sample at cutoff is eligible");
                    assert_eq!(
                        readiness(b.0 - ms(1)),
                        None,
                        "both retained samples are after the cutoff"
                    );
                }
            }
        }
    });
    // Before-write and after-write samples of the same step are 30 ms apart (the blocked call).
    assert!(gaps.borrow().contains(&30), "{:?}", gaps.borrow());
    stop_owner(&mut rig);
}

#[test]
fn io_diag_zigzag_roundtrip_and_none_is_not_zero() {
    for v in [0i64, 1, -1, 2, -2, i64::MAX, i64::MIN, 12345, -9876] {
        assert_eq!(diag::unzigzag(diag::zigzag(v)), v);
    }
    assert_eq!(diag::zigzag(0), 0);
    assert_eq!(diag::span_us(None, Some(Instant::now())), None);
    let t = Instant::now();
    assert_eq!(
        diag::span_us(Some(t + ms(1)), Some(t)),
        None,
        "backward is unknown, never 0"
    );
    assert_eq!(
        diag::origin_us(Some(t)),
        None,
        "disabled diagnostics: unknown, not 0"
    );
}

// Diagnostic matrix (ignored; prints only): pending cue on/off x LED write latency x periodic refresh.
#[test]
#[ignore = "diagnostic matrix, prints only"]
fn enter_timed_matrix() {
    for (cue, ack, refresh) in [
        (false, 0, None),
        (true, 0, None),
        (true, 5, None),
        (true, 15, None),
        (false, 0, Some(60_000)),
        (true, 0, Some(60_000)),
    ] {
        for held in [127u64, 1000] {
            let run = enter_run_with(cue, held, ack, refresh);
            println!(
                "[enter-matrix] cue={cue} write_ack_ms={ack} refresh_ms={refresh:?} held={held}: posts={:?} expired={} ready_seen={} writes={} quarantined_after_ms={:?} blockers_until_expiry={:?}",
                run.posts,
                run.capture_expired,
                run.ready_seen_while_pending,
                run.write_reports_during_press,
                run.quarantined_after_down,
                run.blockers
            );
        }
    }
}
