//! Real Actor/frontend/controller with State's publish/work/capture/wake order.
use super::*;
use crate::{
    creator_micro::test_support::{FakeContext, creator, device_config},
    input_diagnostics::{Capture, Code},
};
use std::{cell::RefCell, rc::Rc};

struct Poster(Rc<RefCell<Vec<bool>>>);
impl Emitter for Poster {
    fn emit(&mut self, _: &crate::chord::Chord, down: bool) -> anyhow::Result<()> {
        self.0.borrow_mut().push(down);
        Ok(())
    }
}
struct Outcome {
    activations: usize,
    records: Vec<diag::Record>,
    failures: Vec<crate::display::DiagnosticCode>,
    calls: Vec<bool>,
    expired_in_work: usize,
    ready_before_expiry: usize,
    decisions: Vec<Decision>,
}
#[derive(Debug, PartialEq, Eq)]
struct Decision {
    entry_ms: u64,
    wake_ms: u64,
    request: Option<(u64, u128, u128)>,
    admitted: bool,
    observed_ms: Option<u128>,
}
fn production_order(request_last: bool, work_ms: u64, delivery_lag: u64, mic: bool) -> Outcome {
    production_order_diagnostics(request_last, work_ms, delivery_lag, mic, true)
}
fn production_order_diagnostics(
    request_last: bool,
    work_ms: u64,
    delivery_lag: u64,
    mic: bool,
    enabled: bool,
) -> Outcome {
    production_order_config(
        device_config(),
        request_last,
        work_ms,
        delivery_lag,
        mic,
        enabled,
    )
}
/// AG6 as a LEGACY Chord TapHold control: its capture-gated admission is
/// deliberately unchanged by the ordinary-input repair (explicitly deferred).
fn legacy_taphold_config() -> DeviceConfig {
    let mut config = device_config();
    let key = config.definition.keys.get_mut("key1").unwrap();
    key.binding = None;
    key.action = Some("legacy".into());
    config.definition.actions.insert(
        "legacy".into(),
        Action::Chord {
            keys: vec!["enter".into()],
            mode: crate::device::Mode::TapHold,
            tap_ms: Some(300),
            hold_grace_ms: None,
        },
    );
    config
}
fn legacy_order(request_last: bool, work_ms: u64, delivery_lag: u64) -> Outcome {
    production_order_config(
        legacy_taphold_config(),
        request_last,
        work_ms,
        delivery_lag,
        false,
        true,
    )
}
fn production_order_config(
    config: DeviceConfig,
    request_last: bool,
    work_ms: u64,
    delivery_lag: u64,
    mic: bool,
    enabled: bool,
) -> Outcome {
    let capture = enabled.then(Capture::start);
    let start = Instant::now();
    let (display, mut owner) = creator(config.clone(), start, FakeContext::new()).unwrap();
    let clock = owner.clock();
    let mut displays = DisplaySet::new(vec![Box::new(display)]);
    let mut turns = TurnController::new(std::slice::from_ref(&config));
    let calls = Rc::new(RefCell::new(vec![]));
    let mut engine = Switches::new(&[config], Poster(calls.clone())).unwrap();
    let mut plan = crate::render::render(&crate::render::DisplayConfig::default(), &[]).unwrap();
    for (i, key) in plan.keys.iter_mut().take(6).enumerate() {
        key.key = format!("key{}", i + 1);
        key.source = Some("rex".into());
        key.state = Some(crate::render::AgentState::Idle);
    }
    displays.start_transports();
    let mut tick = 0u64;
    let mut next_main = 0u64;
    let mut activations = 0;
    let mut failures = vec![];
    let mut expired_in_work = 0;
    let mut ready_before_expiry = 0;
    let mut decisions = vec![];
    while tick <= 400 {
        clock.set(start + Duration::from_millis(tick));
        if tick == 160 {
            owner.push_key(6, true);
        }
        if tick == 205 {
            owner.push_key(6, false);
        }
        if mic && tick == 250 {
            owner.push_key(16, true);
        }
        if mic && tick == 350 {
            owner.push_key(16, false);
        }
        owner.step();
        if let Some(f) = displays.diagnostics()["creator-micro"]
            .last_failure
            .as_ref()
        {
            failures.push(f.code);
        }
        if tick == next_main {
            let at = clock.now();
            diag::timing::turn_entry(at);
            activations += turns
                .service_transports(
                    &mut engine,
                    &mut displays,
                    vec![],
                    InputPollBudget {
                        deadline: at + Duration::from_millis(5),
                        max_raw_frames: 128,
                    },
                    || clock.now(),
                    false,
                )
                .activations
                .len();
            displays.publish_feedback(&plan, &engine.treatments());
            if !request_last {
                turns.request_captures(&mut engine, &mut displays, clock.now());
            }
            let request_before_work = turns.requests.get("creator-micro").copied();
            // Ordinary sample/ledger/model/IPC/completion work runs on main but
            // does not stop the exclusive Actor. No native reads/faults are mocked.
            for _ in 0..work_ms {
                tick += 1;
                clock.set(start + Duration::from_millis(tick));
                if tick == 160 {
                    owner.push_key(6, true);
                }
                if tick == 205 {
                    owner.push_key(6, false);
                }
                if mic && tick == 250 {
                    owner.push_key(16, true);
                }
                if mic && tick == 350 {
                    owner.push_key(16, false);
                }
                owner.step();
                if let Some(f) = displays.diagnostics()["creator-micro"]
                    .last_failure
                    .as_ref()
                {
                    failures.push(f.code);
                }
                if request_before_work.is_some_and(|request| {
                    displays
                        .capture_evidence("creator-micro", request.id)
                        .is_some()
                }) {
                    ready_before_expiry += 1;
                }
            }
            if request_before_work.is_some_and(|request| clock.now() >= request.expires_at) {
                expired_in_work += 1;
            }
            if request_last {
                diag::timing::body_end(clock.now());
                turns.request_captures(&mut engine, &mut displays, clock.now());
            } else {
                diag::timing::body_end(clock.now());
            }
            // Same State default: earliest pending hold/capture wake,10ms fallback,
            // clamped to receipt time if work has already spent the requested wake.
            let now = clock.now();
            let next = engine
                .next_deadline()
                .into_iter()
                .chain(turns.next_capture_wake())
                .min()
                .map_or(now + Duration::from_millis(10), |at| {
                    at.min(now + Duration::from_millis(10))
                })
                .max(now);
            next_main = next.duration_since(start).as_millis() as u64 + delivery_lag;
            diag::timing::turn_return(now, next);
            decisions.push(Decision {
                entry_ms: at.duration_since(start).as_millis() as u64,
                wake_ms: next.duration_since(start).as_millis() as u64,
                request: turns.requests.get("creator-micro").map(|r| {
                    (
                        r.id.sequence,
                        r.requested_at.duration_since(start).as_millis(),
                        r.expires_at.duration_since(start).as_millis(),
                    )
                }),
                admitted: turns.admitted.contains("creator-micro"),
                observed_ms: turns
                    .observed_at
                    .get("creator-micro")
                    .map(|at| at.duration_since(start).as_millis()),
            });
            if next_main == tick {
                continue;
            }
        }
        if let Some(f) = displays.diagnostics()["creator-micro"]
            .last_failure
            .as_ref()
        {
            failures.push(f.code);
        }
        tick += 1;
    }
    let records = capture.as_ref().map_or_else(Vec::new, Capture::records);
    let posted = calls.borrow().clone();
    if let Some(capture) = capture {
        assert_eq!(capture.dropped(), 0);
    }
    Outcome {
        activations,
        records,
        failures,
        calls: posted,
        expired_in_work,
        ready_before_expiry,
        decisions,
    }
}

#[test]
fn admission_timing_c2_actual_actor_distinguishes_work_spending_from_late_callback() {
    for (last, work, lag) in [(false, 12, 0), (true, 0, 15)] {
        // AIDEV-NOTE: ordinary downs no longer quarantine on capture timing, so the
        // capture-timing journal is exercised through the unchanged legacy gate.
        let result = legacy_order(last, work, lag);
        assert!(
            result.calls.is_empty(),
            "capture-starved legacy down never posts"
        );
        let request = result
            .records
            .iter()
            .find(|r| r.code == Code::TimingRequest)
            .expect("actual ordinary quarantine must include original request timing");
        let issue = result
            .records
            .iter()
            .find(|r| r.code == Code::TimingIssue)
            .unwrap();
        let wake = result
            .records
            .iter()
            .find(|r| r.code == Code::TimingWake)
            .unwrap();
        let ready = result
            .records
            .iter()
            .find(|r| r.code == Code::TimingReady)
            .unwrap();
        println!("offline last={last} work_ms={work} callback_lag_ms={lag}");
        for r in result.records.iter().filter(|r| {
            matches!(
                r.code,
                Code::TimingRequest
                    | Code::TimingReady
                    | Code::TimingIssue
                    | Code::TimingWake
                    | Code::TimingAdmission
                    | Code::TimingReturn
                    | Code::TimingUnknown
            )
        }) {
            println!("{r:?}");
        }
        assert_eq!(
            ready.value, 2,
            "actual Ready must remain observed after endpoint expiry"
        );
        let expiry = request.extra[2].unwrap();
        if last {
            assert!(
                issue.extra[1].unwrap() < expiry,
                "late callback is not own-turn lease spending"
            );
            assert!(wake.extra[1].unwrap() > wake.extra[0].unwrap());
            assert!(wake.extra[1].unwrap() >= expiry);
        } else {
            assert!(
                issue.extra[1].unwrap() >= expiry,
                "own work spent the original lease"
            );
        }
        assert!(ready.extra[0].unwrap() < expiry);
        assert!(ready.extra[1].unwrap() <= expiry);
    }
}

#[test]
fn admission_timing_c2_actual_actor_control_decisions_identical_enabled_and_disabled() {
    for (last, work, lag, mic) in [
        (false, 12, 0, false),
        (true, 0, 15, false),
        (true, 12, 0, true),
        (true, 60, 0, false),
    ] {
        let off = production_order_diagnostics(last, work, lag, mic, false);
        let on = production_order_diagnostics(last, work, lag, mic, true);
        assert!(off.records.is_empty());
        assert_eq!(off.decisions, on.decisions);
        assert_eq!(off.activations, on.activations);
        assert_eq!(off.calls, on.calls);
        assert_eq!(off.failures, on.failures);
    }
}

#[test]
fn admission_rearm_loaded_production_turn_must_accept_clean_navigation() {
    // Retain the original production order as a causal negative control. The
    // paired actual binary-State test enforces the corrected production ordering.
    // Ordinary navigation no longer depends on capture: even the original order
    // with its own-turn lease spending accepts key1 exactly once.
    let ordinary = production_order(false, 12, 0, false);
    assert!(ordinary.failures.is_empty());
    assert_eq!(ordinary.activations, 1);
    // Causal negative control retained on the UNCHANGED capture-gated legacy path.
    let old = legacy_order(false, 12, 0);
    assert!(old.calls.is_empty());
    assert!(old.failures.is_empty());
    assert!(
        old.ready_before_expiry > 0,
        "the real owner must have produced genuine Ready evidence, not a fabricated timeout"
    );
    assert!(
        old.expired_in_work > 0,
        "original requests expire during State-ordered work before the next main admission"
    );
    assert!(
        old.records
            .iter()
            .any(|r| r.code == Code::ControllerQuarantined && r.flags & 0b1_0001_0001 == 0b1_0001)
    );
    for work in [0, 12, 20] {
        let result = production_order(true, work, 0, false);
        assert!(
            result.failures.is_empty(),
            "healthy Actor must not be confused with main receipt starvation"
        );
        assert!(result.calls.is_empty(), "navigation must not post");
        assert_eq!(
            result.activations, 1,
            "capture issued after {work}ms work must rearm real clean key1 input: {:?}",
            result.records
        );
    }
}

#[test]
fn admission_rearm_late_callback_still_cannot_claim_an_expired_capture() {
    let late = legacy_order(true, 0, 15);
    assert!(late.failures.is_empty());
    assert!(
        late.calls.is_empty(),
        "late OS delivery must not manufacture Ready/capture authority for a timed control"
    );
    let ordinary = production_order(true, 0, 15, false);
    assert_eq!(
        ordinary.activations, 1,
        "late OS delivery does not block fresh ordinary navigation"
    );
    assert!(
        late.records
            .iter()
            .any(|r| r.code == Code::ControllerQuarantined)
    );
}

#[test]
fn admission_rearm_loaded_turn_keeps_ordinary_mic_down_and_physical_release() {
    let result = production_order(true, 12, 0, true);
    assert!(result.failures.is_empty());
    assert_eq!(result.activations, 1);
    assert_eq!(
        result.calls,
        [true, false],
        "loaded main work cannot swallow mic down/up or add cleanup replay"
    );
}

#[test]
fn admission_rearm_does_not_weaken_the50ms_controller_watchdog() {
    let result = legacy_order(true, 60, 0);
    assert!(
        result.failures.is_empty(),
        "this is a controller poll gap, not a native read gap"
    );
    assert!(result.calls.is_empty(), "timed control stays gated");
    assert!(
        result
            .records
            .iter()
            .any(|r| r.code == Code::ControllerQuarantined)
    );
}
