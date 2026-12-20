use super::*;
use std::{
    cell::{Cell, RefCell},
    io::{Read, Write},
    rc::Rc,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
};
struct Store(Cell<usize>);

#[test]
fn admission_timing_c2_actual_state_fake_clock_preserves_wakes_and_marks_never_ready() {
    use beckon::{
        display::{
            CaptureRequest, CaptureRequestOutcome, DeviceEvent, DisplaySink, InputBatch,
            InputContinuity, InputPollMode, PublishOutcome, TransportEpoch,
        },
        input_diagnostics::{Capture, Code},
    };
    let rig = NavigationRig::new();
    for (lag_ms, lost) in [(15, false), (0, false), (15, true)] {
        let mut decisions = vec![];
        for enabled in [false, true] {
            let capture = enabled.then(Capture::start);
            let start = Instant::now();
            let time = Rc::new(Cell::new(start));
            let down = Rc::new(Cell::new(false));
            let requests = Rc::new(RefCell::new(vec![]));
            struct Ledger {
                inner: NavigationLedger,
                time: Rc<Cell<Instant>>,
            }
            impl BindingStore for Ledger {
                fn load(&self) -> Result<Option<beckon::core::BindingState>> {
                    self.time.set(self.time.get() + Duration::from_millis(12));
                    self.inner.load()
                }
                fn save(&self, _: &beckon::core::BindingState) -> Result<()> {
                    panic!("read-only timing fixture")
                }
            }
            struct Sink {
                down: Rc<Cell<bool>>,
                requests: Rc<RefCell<Vec<CaptureRequest>>>,
                lost: bool,
            }
            impl DisplaySink for Sink {
                fn id(&self) -> &str {
                    "pad"
                }
                fn publish(&mut self, _: &beckon::render::RenderPlan) -> Result<PublishOutcome> {
                    Ok(PublishOutcome::Unchanged)
                }
                fn transport_epoch(&self) -> Option<TransportEpoch> {
                    Some(TransportEpoch {
                        actor: 51,
                        connection: 1,
                        selector: 1,
                    })
                }
                fn poll_input_batch(
                    &mut self,
                    _: InputPollMode,
                    _: InputPollBudget,
                ) -> Result<InputBatch> {
                    Ok(InputBatch {
                        events: if self.down.get() {
                            vec![DeviceEvent::Key {
                                address: "pad:6".to_string().try_into().unwrap(),
                                pressed: true,
                            }]
                        } else {
                            vec![]
                        },
                        continuity: if self.down.get() && self.lost {
                            InputContinuity::Lost
                        } else {
                            InputContinuity::Continuous
                        },
                        transport_epoch: self.transport_epoch(),
                        event_frontier: Some(if self.down.get() { 77 } else { 0 }),
                        ..Default::default()
                    })
                }
                fn request_capture(&mut self, r: CaptureRequest) -> CaptureRequestOutcome {
                    self.requests.borrow_mut().push(r);
                    CaptureRequestOutcome::Pending
                }
                // This component never produces Ready; do not fabricate evidence.
            }
            let config = rig.state.config.clone();
            let poster = NavigationPoster::default();
            let engine = Switches::new(&config.devices, poster.clone()).unwrap();
            let jobs = SourceJobs::spawn(|| |_: SourceWork, _| Ok(SourceResult::Executed)).unwrap();
            let mut state = State::new(
                config,
                engine,
                DisplaySet::new(vec![Box::new(Sink {
                    down: down.clone(),
                    requests: requests.clone(),
                    lost,
                })]),
                jobs,
                Ledger {
                    inner: rig.state.store.clone(),
                    time: time.clone(),
                },
            )
            .unwrap();
            state
                .refresh_due
                .insert("fixture".into(), start + Duration::from_secs(60));
            let first = state.step_with_clock(&rig.listener, vec![], || time.get());
            time.set(first + Duration::from_millis(lag_ms));
            down.set(true);
            let second = state.step_with_clock(&rig.listener, vec![], || time.get());
            assert!(state.pending.is_none());
            assert!(poster.calls.borrow().is_empty());
            decisions.push((
                first.duration_since(start),
                second.duration_since(start),
                requests
                    .borrow()
                    .iter()
                    .map(|r| {
                        (
                            r.id.sequence,
                            r.requested_at.duration_since(start),
                            r.expires_at.duration_since(start),
                        )
                    })
                    .collect::<Vec<_>>(),
            ));
            if let Some(capture) = capture {
                let records = capture.records();
                let get = |code| records.iter().find(|r| r.code == code).unwrap();
                if lost {
                    let unknown = get(Code::TimingUnknown);
                    assert_eq!(unknown.context.frontier, Some(77));
                    assert_eq!(unknown.extra[..2], [None, None]);
                    assert_eq!(
                        unknown.value, 8,
                        "lost batch without Reset cannot attribute old request history"
                    );
                } else {
                    let request = get(Code::TimingRequest);
                    let issue = get(Code::TimingIssue);
                    let wake = get(Code::TimingWake);
                    let ready = get(Code::TimingReady);
                    assert_eq!(request.value, 1);
                    assert_eq!(request.context.frontier, Some(77));
                    assert_eq!(
                        request.extra[2].unwrap() - request.extra[0].unwrap(),
                        10_000
                    );
                    assert_eq!(issue.extra[1].unwrap() - issue.extra[0].unwrap(), 12_000);
                    assert_eq!(wake.extra[0].unwrap() - issue.extra[2].unwrap(), 5_000);
                    assert_eq!(
                        wake.extra[1].unwrap() - wake.extra[0].unwrap(),
                        lag_ms * 1_000
                    );
                    assert_eq!(ready.value, 1);
                    assert_eq!(&ready.extra[..2], &[None, None]);
                    assert_eq!(
                        get(Code::TimingAdmission).value,
                        if lag_ms == 0 { 3 } else { 2 }
                    );
                }
            }
        }
        assert_eq!(
            decisions[0], decisions[1],
            "enabled diagnostics cannot change actual State wake/request/control decisions"
        );
    }
}

#[test]
fn admission_rearm_actual_state_requests_capture_after_sample_work_not_before_it() {
    use beckon::display::{
        CaptureRequest, CaptureRequestOutcome, DisplaySink, InputBatch, InputContinuity,
        InputPollMode, PublishOutcome, TransportEpoch,
    };
    let rig = NavigationRig::new();
    let order = Rc::new(RefCell::new(Vec::<&'static str>::new()));
    struct Ledger {
        inner: NavigationLedger,
        order: Rc<RefCell<Vec<&'static str>>>,
    }
    impl BindingStore for Ledger {
        fn load(&self) -> Result<Option<beckon::core::BindingState>> {
            self.order.borrow_mut().push("sample");
            self.inner.load()
        }
        fn save(&self, _: &beckon::core::BindingState) -> Result<()> {
            panic!("sample cannot write")
        }
    }
    struct Sink(Rc<RefCell<Vec<&'static str>>>);
    impl DisplaySink for Sink {
        fn id(&self) -> &str {
            "pad"
        }
        fn publish(&mut self, _: &beckon::render::RenderPlan) -> Result<PublishOutcome> {
            self.0.borrow_mut().push("publish");
            Ok(PublishOutcome::Unchanged)
        }
        fn transport_epoch(&self) -> Option<TransportEpoch> {
            Some(TransportEpoch {
                actor: 1,
                connection: 1,
                selector: 1,
            })
        }
        fn poll_input_batch(&mut self, _: InputPollMode, _: InputPollBudget) -> Result<InputBatch> {
            self.0.borrow_mut().push("poll");
            Ok(InputBatch {
                continuity: InputContinuity::Continuous,
                transport_epoch: self.transport_epoch(),
                event_frontier: Some(0),
                ..Default::default()
            })
        }
        fn request_capture(&mut self, _: CaptureRequest) -> CaptureRequestOutcome {
            self.0.borrow_mut().push("request");
            CaptureRequestOutcome::Pending
        }
    }
    for busy in [false, true] {
        order.borrow_mut().clear();
        let config = rig.state.config.clone();
        let switches = Switches::new(&config.devices, NavigationPoster::default()).unwrap();
        let (release, gate) = mpsc::channel();
        let jobs = SourceJobs::spawn(move || {
            move |_: SourceWork, _| {
                let _ = gate.recv();
                Ok(SourceResult::Executed)
            }
        })
        .unwrap();
        let mut state = State::new(
            config,
            switches,
            DisplaySet::new(vec![Box::new(Sink(order.clone()))]),
            jobs,
            Ledger {
                inner: rig.state.store.clone(),
                order: order.clone(),
            },
        )
        .unwrap();
        state
            .refresh_due
            .insert("fixture".into(), Instant::now() + Duration::from_secs(60));
        if busy {
            state
                .submit(
                    SourceWork::Commands(state.config.clone(), vec![]),
                    Pending::Metadata,
                    Instant::now(),
                )
                .unwrap();
        }
        let wake = state.step(&rig.listener, vec![]);
        let calls = order.borrow();
        let request = calls.iter().position(|op| *op == "request").unwrap();
        let sample = calls.iter().position(|op| *op == "sample").unwrap();
        assert!(
            request > sample,
            "actual State must not spend a10ms capture lease inside its own unbudgeted sampling work: {calls:?}"
        );
        assert_eq!(
            state.jobs.is_busy(),
            busy,
            "capture scheduling must not wait for/replace a source worker"
        );
        assert!(wake <= Instant::now() + Duration::from_millis(10));
        if busy {
            release.send(()).unwrap();
        }
    }
}

#[test]
fn diagnostics_actual_state_submission_and_rejection_emit_typed_phases() {
    use beckon::input_diagnostics::{Capture, Code};
    let capture = Capture::start();
    let mut rig = NavigationRig::new();
    rig.step(&[("pad:6", true)]);
    let records = capture.records();
    for code in [
        Code::ControllerAccepted,
        Code::StateValidate,
        Code::StatePrepare,
        Code::StateLedger,
        Code::StateTarget,
        Code::StateSubmit,
        Code::JobSubmitted,
    ] {
        assert!(
            records.iter().any(|r| r.code == code),
            "missing actual stage {code:?}: {records:?}"
        );
    }
    assert!(matches!(
        rig.state.pending,
        Some((_, Pending::Navigation { .. }))
    ));
    drop(rig);
    let mut rig = NavigationRig::new();
    let activation = rig.activation_at(Instant::now());
    rig.state.config.sources.clear();
    assert!(rig.state.navigate_input(activation).is_err());
    assert!(
        capture
            .records()
            .iter()
            .any(|r| r.code == Code::StateRejected)
    );
}

#[test]
fn diagnostics_blocked_writer_does_not_block_actual_state_navigation_submission() {
    let capture = beckon::input_diagnostics::Capture::start();
    let mut rig = NavigationRig::new();
    capture.with_blocked_writer(|| rig.step(&[("pad:6", true)]));
    assert!(matches!(
        rig.state.pending,
        Some((_, Pending::Navigation { .. }))
    ));
    assert!(matches!(
        rig.seen.recv_timeout(Duration::from_secs(2)).unwrap(),
        SourceWork::Commands(_, _)
    ));
    assert!(capture.dropped() > 0);
    assert!(rig.poster.calls.borrow().is_empty());
}

#[test]
fn diagnostics_actual_navigation_job_completion_failure_and_timeout_use_job_identity() {
    use beckon::input_diagnostics::{Capture, Code};
    for expected in [
        Code::JobSuccess,
        Code::JobFailed,
        Code::JobTimedOut,
        Code::JobStopped,
    ] {
        let capture = Capture::start();
        let mut rig = NavigationRig::new();
        if expected == Code::JobFailed {
            rig.state.jobs =
                SourceJobs::spawn(|| |_: SourceWork, _| Err("private-source-error".to_string()))
                    .unwrap();
        }
        if expected == Code::JobStopped {
            rig.state.jobs = SourceJobs::spawn(|| {
                |_: SourceWork, _| -> Result<SourceResult, String> {
                    panic!("expected isolated worker stop")
                }
            })
            .unwrap();
        }
        rig.step(&[("pad:6", true)]);
        let mut records = capture.records();
        let submitted = *records
            .iter()
            .find(|r| r.code == Code::JobSubmitted)
            .unwrap();
        if expected == Code::JobSuccess {
            rig.release.send(()).unwrap();
        }
        let until = Instant::now() + Duration::from_secs(2);
        while rig.state.pending.is_some() {
            rig.state.complete(if expected == Code::JobTimedOut {
                Instant::now() + Duration::from_secs(2)
            } else {
                Instant::now()
            });
            assert!(Instant::now() < until);
            std::thread::yield_now();
        }
        records.extend(capture.records());
        let outcome = records
            .iter()
            .find(|r| r.code == expected)
            .unwrap_or_else(|| panic!("missing {expected:?}: {records:?}"));
        assert_eq!(outcome.value, submitted.value);
        assert!(!format!("{records:?}").contains("private-source-error"));
    }
}

#[test]
fn diagnostics_actual_cleanup_failure_and_recovery_are_not_posting_success() {
    use beckon::input_diagnostics::{Capture, Code};
    let capture = Capture::start();
    let mut rig = NavigationRig::new();
    rig.poster.allow.set(true);
    let address = "pad:16".to_string().try_into().unwrap();
    rig.state
        .switches
        .event(&address, true, Instant::now())
        .unwrap();
    rig.poster.fail_up.set(true);
    assert!(
        rig.state
            .switches
            .event(&address, false, Instant::now())
            .is_err()
    );
    assert!(
        capture
            .records()
            .iter()
            .any(|r| r.code == Code::CleanupPending)
    );
    rig.poster.fail_up.set(false);
    rig.step(&[]);
    assert!(
        capture
            .records()
            .iter()
            .any(|r| r.code == Code::CleanupSuccess)
    );
    assert!(!rig.state.switches.output_down());
}
impl BindingStore for Store {
    fn load(&self) -> Result<Option<beckon::core::BindingState>> {
        self.0.set(self.0.get() + 1);
        Ok(None)
    }
    fn save(&self, _: &beckon::core::BindingState) -> Result<()> {
        panic!("read-only/stale request must never save")
    }
}
struct Poster;
impl Emitter for Poster {
    fn emit(&mut self, _: &beckon::chord::Chord, _: bool) -> Result<()> {
        panic!("read-only/stale request must never post")
    }
}
fn fixture_config(name: &str) -> (std::path::PathBuf, Config) {
    fixture_config_in(&std::env::temp_dir(), name)
}
fn fixture_config_in(parent: &std::path::Path, _name: &str) -> (std::path::PathBuf, Config) {
    use std::os::unix::fs::DirBuilderExt;
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    // AIDEV-NOTE: Darwin AF_UNIX limits the entire path, including sandbox TMPDIR.
    // Compact names plus exclusive creation preserve ownership without long labels.
    let root = loop {
        let sequence = NEXT.fetch_add(1, Ordering::Relaxed);
        let candidate = parent.join(format!("b{:x}-{sequence:x}", std::process::id()));
        match std::fs::DirBuilder::new().mode(0o700).create(&candidate) {
            Ok(()) => break candidate,
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => panic!("reserve private fixture root: {error}"),
        }
    };
    std::fs::write(
        root.join("config.toml"),
        include_str!("../../templates/config.toml"),
    )
    .unwrap();
    let config = beckon::config::load_at(&root.join("config.toml")).unwrap();
    (root, config)
}
fn cleanup(root: std::path::PathBuf) {
    std::fs::remove_file(root.join("config.toml")).unwrap();
    std::fs::remove_dir(root).unwrap();
}

#[derive(Clone)]
struct NavigationLedger(Rc<RefCell<beckon::core::BindingState>>);
impl BindingStore for NavigationLedger {
    fn load(&self) -> Result<Option<beckon::core::BindingState>> {
        Ok(Some(self.0.borrow().clone()))
    }
    fn save(&self, _: &beckon::core::BindingState) -> Result<()> {
        panic!("physical navigation must not reconcile/save the ledger")
    }
}
#[derive(Clone, Default)]
struct NavigationPoster {
    calls: Rc<RefCell<Vec<bool>>>,
    allow: Rc<Cell<bool>>,
    fail_up: Rc<Cell<bool>>,
}
impl Emitter for NavigationPoster {
    fn emit(&mut self, _: &beckon::chord::Chord, down: bool) -> Result<()> {
        assert!(self.allow.get(), "navigation-only must never post a chord");
        self.calls.borrow_mut().push(down);
        if !down && self.fail_up.get() {
            bail!("fixture release debt")
        }
        Ok(())
    }
}
struct NavigationRig {
    state: State<NavigationPoster, NavigationLedger>,
    listener: UnixListener,
    seen: mpsc::Receiver<SourceWork>,
    release: mpsc::Sender<()>,
    root: std::path::PathBuf,
    poster: NavigationPoster,
}
impl NavigationRig {
    fn new() -> Self {
        let (root, mut config) = fixture_config("physical-navigation");
        config.bindings = vec!["key1".into(), "key2".into()];
        config.display.keys = config
            .bindings
            .iter()
            .map(|id| beckon::render::KeyDisplay {
                id: id.clone(),
                color: "#123456".parse().unwrap(),
            })
            .collect();
        config.sources = vec![beckon::config::AgentSourceConfig {
            id: "fixture".into(),
            list: vec!["not-executed".into()],
            focus: vec![],
            activate: vec![],
            identity: None,
            refresh_ms: 1000,
        }];
        config.devices=vec![beckon::device::DeviceConfig{id:"pad".into(),path:"private-navigation-fixture.toml".into(),definition:toml::from_str("adapter='test'\n[keys.left]\nmembers=['pad:6']\nbinding='key1'\n[keys.right]\nmembers=['pad:7']\nbinding='key2'\n[keys.mic]\nmembers=['pad:16']\naction='mic'\n[actions.mic]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'").unwrap()}];
        let ledger = NavigationLedger(Rc::new(RefCell::new(beckon::core::BindingState {
            state_version: beckon::core::STATE_VERSION,
            bindings: (1..=2)
                .map(|i| beckon::core::Binding {
                    source: "fixture".into(),
                    session: "scope".into(),
                    pane_id: format!("pane-{i}"),
                    key: format!("key{i}"),
                })
                .collect(),
        })));
        let (sent, seen) = mpsc::channel();
        let (release, gate) = mpsc::channel();
        let jobs = SourceJobs::spawn(move || {
            move |work: SourceWork, _| {
                sent.send(work).unwrap();
                gate.recv().unwrap();
                Ok(SourceResult::Executed)
            }
        })
        .unwrap();
        let poster = NavigationPoster::default();
        let engine = Switches::new(&config.devices, poster.clone()).unwrap();
        let mut state = State::new(config, engine, DisplaySet::default(), jobs, ledger).unwrap();
        state
            .refresh_due
            .insert("fixture".into(), Instant::now() + Duration::from_secs(60));
        let now = Instant::now();
        let mut source = beckon::source_observation::SourceObservation::unknown("fixture");
        source.availability = beckon::source_observation::SourceAvailability::Available;
        source.observed_at = Some(now);
        source.last_success = Some(now);
        source.observed_sessions.insert("scope".into());
        source.agents=(1..=2).map(|i|beckon::source_observation::AgentObservation{agent:serde_json::from_value(serde_json::json!({"source":"fixture","session":"scope","pane_id":format!("pane-{i}"),"agent_status":"idle","focused":false})).unwrap(),available:true,observed_at:now,title:None,title_at:None,scope_title:None,scope_title_at:None}).collect();
        state.sources.apply(vec![source]);
        let listener = UnixListener::bind(root.join("fixture.sock")).unwrap();
        listener.set_nonblocking(true).unwrap();
        let mut rig = Self {
            state,
            listener,
            seen,
            release,
            root,
            poster,
        };
        rig.step(&[]);
        rig
    }
    fn batch(edges: &[(&str, bool)]) -> DeviceInputBatch {
        DeviceInputBatch {
            device: "pad".into(),
            completed_at: Instant::now(),
            failure: None,
            batch: beckon::display::InputBatch {
                events: edges
                    .iter()
                    .map(|(address, pressed)| beckon::display::DeviceEvent::Key {
                        address: address.to_string().try_into().unwrap(),
                        pressed: *pressed,
                    })
                    .collect(),
                drained: true,
                continuity: beckon::display::InputContinuity::Continuous,
                ..Default::default()
            },
        }
    }
    fn step(&mut self, edges: &[(&str, bool)]) {
        self.state.step(&self.listener, vec![Self::batch(edges)]);
    }
    fn activation_at(&mut self, at: Instant) -> BindingActivation {
        let mut batch = Self::batch(&[("pad:6", true)]);
        batch.completed_at = at;
        let mut outcome = self.state.turns.service_transports(
            &mut self.state.switches,
            &mut self.state.displays,
            vec![batch],
            InputPollBudget {
                deadline: at + Duration::from_millis(5),
                max_raw_frames: 128,
            },
            || at,
            false,
        );
        assert_eq!(
            outcome.activations.len(),
            1,
            "actual controller must accept the physical binding fixture"
        );
        outcome.activations.remove(0)
    }
}
impl Drop for NavigationRig {
    fn drop(&mut self) {
        let _ = self.release.send(());
        std::fs::remove_file(self.root.join("fixture.sock")).unwrap();
        cleanup(self.root.clone());
    }
}

#[test]
fn navigation_r1_actual_state_submits_once_for_its_held_binding_only_trigger() {
    let mut rig = NavigationRig::new();
    rig.step(&[("pad:6", true)]);
    assert!(
        rig.state
            .switches
            .held_for(&"pad:6".to_string().try_into().unwrap())
    );
    assert!(!rig.state.switches.output_down());
    assert!(
        matches!(rig.state.pending, Some((_, Pending::Navigation { .. }))),
        "accepted controller binding down must reach actual State source submission while its trigger is held"
    );
    let SourceWork::Commands(config, commands) =
        rig.seen.recv_timeout(Duration::from_secs(2)).unwrap()
    else {
        panic!("navigation must not dispatch a source refresh")
    };
    assert_eq!(config.sources[0].id, "fixture");
    assert_eq!(commands.len(), 1);
    let SourceCommand::Navigate {
        reference,
        key,
        confirm,
    } = &commands[0]
    else {
        panic!("physical input must submit Navigate only")
    };
    assert_eq!(
        (
            reference.source.as_str(),
            reference.session.as_str(),
            reference.pane_id.as_str(),
            key.as_str()
        ),
        ("fixture", "scope", "pane-1", "key1")
    );
    assert!(confirm.is_none());
    assert!(rig.poster.calls.borrow().is_empty());
    assert!(
        rig.state.sources.take_commands().is_empty(),
        "no binding-token reconcile or metadata command staging"
    );
    rig.step(&[("pad:6", true)]);
    rig.step(&[("pad:6", false)]);
    rig.step(&[]);
    assert!(
        rig.seen.try_recv().is_err(),
        "repeat/release must not replay navigation"
    );
}

#[test]
fn navigation_r1_mic_and_other_binding_hold_still_block_without_release_replay() {
    for conflict in ["pad:16", "pad:7"] {
        let mut rig = NavigationRig::new();
        rig.poster.allow.set(true);
        rig.step(&[(conflict, true), ("pad:6", true)]);
        assert!(
            rig.state.pending.is_none(),
            "{conflict}: only the trigger, not another held control, can be exempt"
        );
        assert!(rig.seen.try_recv().is_err());
        rig.step(&[(conflict, false), ("pad:6", false)]);
        rig.step(&[]);
        assert!(
            rig.seen.try_recv().is_err(),
            "release cannot retry the rejected activation"
        );
        assert!(!rig.state.switches.output_down());
        rig.step(&[("pad:6", true)]);
        assert!(
            matches!(rig.state.pending, Some((_, Pending::Navigation { .. }))),
            "fresh input after real release must work"
        );
        assert!(rig.state.sources.take_commands().is_empty());
    }
}

#[test]
fn navigation_r1_ipc_key_string_cannot_use_the_physical_trigger_exception() {
    let mut rig = NavigationRig::new();
    let activation = rig.activation_at(Instant::now());
    assert!(
        rig.state
            .request(
                999,
                Request::FocusKey { key: "key1".into() },
                Instant::now()
            )
            .is_err()
    );
    assert!(rig.state.pending.is_none());
    assert!(rig.seen.try_recv().is_err());
    rig.state.navigate_input(activation).unwrap();
    assert!(matches!(
        rig.state.pending,
        Some((_, Pending::Navigation { .. }))
    ));
    assert!(rig.state.sources.take_commands().is_empty());
    assert!(rig.poster.calls.borrow().is_empty());
}

#[test]
fn navigation_r1_stale_changed_released_or_unconfigured_activation_is_rejected() {
    for cause in [
        "expired", "binding", "member", "release", "reset", "identity", "source",
    ] {
        let mut rig = NavigationRig::new();
        let activation = if cause == "expired" {
            let at = Instant::now() - Duration::from_secs(1);
            rig.state.turns = TurnController::new(&rig.state.config.devices);
            let mut warm = NavigationRig::batch(&[]);
            warm.completed_at = at - Duration::from_millis(1);
            rig.state.turns.service_transports(
                &mut rig.state.switches,
                &mut rig.state.displays,
                vec![warm],
                InputPollBudget {
                    deadline: at + Duration::from_millis(4),
                    max_raw_frames: 128,
                },
                || at - Duration::from_millis(1),
                false,
            );
            rig.activation_at(at)
        } else {
            rig.activation_at(Instant::now())
        };
        match cause {
            "binding" => {
                rig.state.config.devices[0]
                    .definition
                    .keys
                    .get_mut("left")
                    .unwrap()
                    .binding = Some("key2".into())
            }
            "member" => rig.state.config.devices[0]
                .definition
                .keys
                .get_mut("left")
                .unwrap()
                .members
                .clear(),
            "release" => {
                rig.state
                    .switches
                    .event(
                        &"pad:6".to_string().try_into().unwrap(),
                        false,
                        Instant::now(),
                    )
                    .unwrap();
            }
            "reset" => {
                rig.state.switches.reset_device("pad").unwrap();
            }
            "identity" => rig.state.store.0.borrow_mut().bindings[0].pane_id = "gone".into(),
            "source" => rig.state.config.sources.clear(),
            _ => {}
        }
        assert!(
            rig.state.navigate_input(activation).is_err(),
            "{cause}: stale physical origin cannot authorize submission"
        );
        assert!(rig.state.pending.is_none());
        assert!(rig.seen.try_recv().is_err());
        assert!(rig.state.sources.take_commands().is_empty());
        assert!(rig.poster.calls.borrow().is_empty());
    }
}

#[test]
fn navigation_r1_busy_worker_and_active_navigation_keep_their_exclusive_lease() {
    for navigation in [false, true] {
        let mut rig = NavigationRig::new();
        let pending = if navigation {
            Pending::Navigation {
                peer: None,
                arm: None,
            }
        } else {
            Pending::Metadata
        };
        rig.state
            .submit(
                SourceWork::Commands(rig.state.config.clone(), vec![]),
                pending,
                Instant::now(),
            )
            .unwrap();
        rig.seen.recv_timeout(Duration::from_secs(2)).unwrap();
        rig.step(&[("pad:6", true)]);
        rig.step(&[("pad:6", false)]);
        assert!(
            rig.seen.try_recv().is_err(),
            "busy work cannot be replaced by physical input"
        );
        assert!(rig.state.jobs.is_busy());
        assert_eq!(rig.state.navigation_active(), navigation);
        assert!(rig.poster.calls.borrow().is_empty());
    }
}

#[test]
fn navigation_r1_cleanup_debt_blocks_even_after_mic_physical_release() {
    let mut rig = NavigationRig::new();
    rig.poster.allow.set(true);
    rig.state
        .switches
        .event(
            &"pad:16".to_string().try_into().unwrap(),
            true,
            Instant::now(),
        )
        .unwrap();
    rig.poster.fail_up.set(true);
    assert!(
        rig.state
            .switches
            .event(
                &"pad:16".to_string().try_into().unwrap(),
                false,
                Instant::now()
            )
            .is_err()
    );
    assert!(rig.state.switches.posting_observation().cleanup_pending);
    rig.step(&[("pad:6", true)]);
    assert!(rig.state.pending.is_none());
    assert!(rig.seen.try_recv().is_err());
    rig.poster.fail_up.set(false);
    rig.step(&[("pad:6", false)]);
    assert!(!rig.state.switches.posting_observation().cleanup_pending);
    assert!(!rig.state.switches.output_down());
    assert!(rig.seen.try_recv().is_err());
    rig.step(&[("pad:6", true)]);
    assert!(matches!(
        rig.state.pending,
        Some((_, Pending::Navigation { .. }))
    ));
}

#[test]
fn ring_daemon_samples_real_command_attention_without_ledger_or_source_io_on_main() {
    use beckon::{
        core::{Binding, BindingState, STATE_VERSION},
        render::{AgentState, attention::AttentionState},
        source_jobs::SourceExecutor,
    };
    struct Ledger {
        mode: Cell<u8>,
        bindings: Vec<Binding>,
    }
    impl BindingStore for Ledger {
        fn load(&self) -> Result<Option<BindingState>> {
            match self.mode.get() {
                0 => Ok(None),
                1 => bail!("fixture read error"),
                2 => Ok(Some(BindingState {
                    state_version: 0,
                    bindings: vec![],
                })),
                4 => Ok(Some(BindingState {
                    state_version: STATE_VERSION,
                    bindings: vec![],
                })),
                _ => Ok(Some(BindingState {
                    state_version: STATE_VERSION,
                    bindings: self.bindings.clone(),
                })),
            }
        }
        fn save(&self, _: &BindingState) -> Result<()> {
            panic!("sampling must not save/reconcile")
        }
    }
    let (root, mut config) = fixture_config("ring-ledger");
    config.herdr.enabled = false;
    config.bindings = (1..=6).map(|i| format!("key{i}")).collect();
    config.display.keys = config
        .bindings
        .iter()
        .map(|id| beckon::render::KeyDisplay {
            id: id.clone(),
            color: "#123456".parse().unwrap(),
        })
        .collect();
    config.sources = vec![beckon::config::AgentSourceConfig {
        id: "sample-source".into(),
        list: vec![
            "/bin/cat".into(),
            root.join("rows.json").to_str().unwrap().into(),
        ],
        focus: vec![],
        activate: vec![],
        identity: None,
        refresh_ms: 1000,
    }];
    let mut rows = (1..=6)
        .map(
            |i| serde_json::json!({"scope":"s","id":format!("p{i}"),"state":"idle","focused":true}),
        )
        .collect::<Vec<_>>();
    rows.push(serde_json::json!({"scope":"other-session","id":"unbound","state":"blocked","focused":false}));
    std::fs::write(root.join("rows.json"), serde_json::to_vec(&rows).unwrap()).unwrap();
    let SourceResult::Refreshed(observations) = SourceExecutor::default()
        .execute(
            SourceWork::Refresh(config.clone()),
            Instant::now() + Duration::from_secs(1),
        )
        .unwrap()
    else {
        panic!("refresh")
    };
    // Removing the producer input makes any accidental main-thread list fail.
    std::fs::remove_file(root.join("rows.json")).unwrap();
    let bindings = (1..=6)
        .map(|i| Binding {
            source: "sample-source".into(),
            session: "s".into(),
            pane_id: format!("p{i}"),
            key: format!("key{i}"),
        })
        .collect();
    let jobs = SourceJobs::spawn(|| {
        move |_: SourceWork, _| panic!("sample must not dispatch source work")
    })
    .unwrap();
    let mut state = State::new(
        config,
        Switches::new(&[], Poster).unwrap(),
        DisplaySet::default(),
        jobs,
        Ledger {
            mode: Cell::new(0),
            bindings,
        },
    )
    .unwrap();
    state.sources.apply(observations);
    for mode in [0, 1, 2, 4, 3] {
        state.store.mode.set(mode);
        let now = Instant::now();
        state.sample(now).unwrap();
        assert_eq!(
            state
                .plan
                .source_attention
                .get("sample-source")
                .map(|a| a.at(now)),
            Some(AttentionState::Observed(AgentState::Blocked)),
            "ledger mode {mode}"
        );
        assert!(state.sources.take_commands().is_empty());
    }
    assert_eq!(
        state
            .plan
            .keys
            .iter()
            .filter(|k| k.state == Some(AgentState::Idle))
            .count(),
        6
    );
    let keys = state.plan.keys.clone();
    state.store.mode.set(1);
    state
        .sources
        .mark_unavailable(["sample-source".into()], Instant::now());
    let now = Instant::now();
    state.sample(now).unwrap();
    assert_eq!(
        state.plan.source_attention["sample-source"].at(now),
        AttentionState::Unknown
    );
    assert_eq!(
        state.plan.keys, keys,
        "unavailable ledger keeps the prior key plan"
    );
    drop(state);
    cleanup(root);
}

#[test]
fn fixture_socket_roots_fit_long_private_sandbox_parent_and_remain_unique() {
    use std::os::unix::{ffi::OsStrExt, fs::DirBuilderExt, net::SocketAddr};
    // Reserve a private parent atomically; never adopt/remove an existing path.
    let mut sequence = 0u64;
    let private = loop {
        let candidate =
            std::env::temp_dir().join(format!("n{:x}-{sequence:x}", std::process::id()));
        match std::fs::DirBuilder::new().mode(0o700).create(&candidate) {
            Ok(()) => break candidate,
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => sequence += 1,
            Err(error) => panic!("reserve private fixture parent: {error}"),
        }
    };
    let padding = 72usize
        .saturating_sub(private.as_os_str().as_bytes().len() + 1)
        .max(1);
    let parent = private.join("s".repeat(padding));
    std::fs::create_dir(&parent).unwrap();
    let roots = [
        fixture_config_in(&parent, "unknown-ledger-refresh").0,
        fixture_config_in(&parent, "unknown-ledger-refresh").0,
    ];
    let distinct = roots[0] != roots[1];
    let mut failures = Vec::new();
    for root in roots {
        assert_eq!(root.parent(), Some(parent.as_path()));
        let path = root.join("fixture.sock");
        match SocketAddr::from_pathname(&path).and_then(|_| UnixListener::bind(&path)) {
            Ok(listener) => {
                drop(listener);
                std::fs::remove_file(path).unwrap();
            }
            Err(error) => failures.push(format!(
                "{} bytes: {error}",
                path.as_os_str().as_bytes().len()
            )),
        }
        cleanup(root);
    }
    std::fs::remove_dir(parent).unwrap();
    std::fs::remove_dir(private).unwrap();
    assert!(distinct, "each fixture owns a separate root");
    assert!(
        failures.is_empty(),
        "sandbox-style parent must permit real AF_UNIX binds: {failures:?}"
    );
}

#[test]
fn backend_review_r2_only_explicit_navigation_suppresses_gestures_for_entire_worker_lease() {
    let (root, config) = fixture_config("job-navigation-scope");
    let (release, gate) = mpsc::sync_channel(1);
    let (started, seen) = mpsc::sync_channel(1);
    let jobs = SourceJobs::spawn(move || {
        move |_: SourceWork, _| {
            started.send(()).unwrap();
            let _ = gate.recv();
            Ok(SourceResult::Executed)
        }
    })
    .unwrap();
    let mut state = State::new(
        config,
        Switches::new(&[], Poster).unwrap(),
        DisplaySet::default(),
        jobs,
        Store(Cell::new(0)),
    )
    .unwrap();
    for kind in ["periodic", "metadata", "mutation", "navigation"] {
        let pending = match kind {
            "periodic" => Pending::Periodic {
                source: "fixture".into(),
            },
            "metadata" => Pending::Metadata,
            "mutation" => Pending::Mutation {
                peer: 999,
                request: Request::Refresh {},
                revision: "fixture".into(),
            },
            _ => Pending::Navigation {
                peer: None,
                arm: None,
            },
        };
        let now = Instant::now();
        state
            .submit(
                SourceWork::Commands(state.config.clone(), vec![]),
                pending,
                now,
            )
            .unwrap();
        seen.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(
            state.navigation_active(),
            kind == "navigation",
            "{kind} is not explicit navigation"
        );
        assert!(
            state
                .submit(
                    SourceWork::Commands(state.config.clone(), vec![]),
                    Pending::Metadata,
                    now
                )
                .is_err()
        );
        state.complete(now + Duration::from_secs(2));
        assert_eq!(
            state.navigation_active(),
            kind == "navigation",
            "timeout does not retire an executing navigation lease"
        );
        release.send(()).unwrap();
        let limit = Instant::now() + Duration::from_secs(5);
        while state.jobs.is_busy() {
            state.complete(Instant::now());
            assert!(Instant::now() < limit);
            std::thread::yield_now();
        }
        assert!(!state.navigation_active());
    }
    drop(state);
    cleanup(root);
}

#[test]
fn daemon_periodic_refresh_rotates_sources_and_scopes_failure_without_losing_other_evidence() {
    let (root, mut config) = fixture_config("source-fairness");
    config.herdr.enabled = false;
    config.sources = ["blocked", "healthy"]
        .into_iter()
        .map(|id| beckon::config::AgentSourceConfig {
            id: id.into(),
            list: vec!["not-executed".into()],
            focus: vec![],
            activate: vec![],
            identity: None,
            refresh_ms: 1000,
        })
        .collect();
    let (sent, seen) = mpsc::sync_channel(4);
    let jobs = SourceJobs::spawn(move || {
        move |work: SourceWork, _| {
            let SourceWork::Refresh(config) = work else {
                panic!("unexpected metadata job")
            };
            let ids = config
                .sources
                .iter()
                .map(|source| source.id.clone())
                .collect::<Vec<_>>();
            sent.send(ids.clone()).unwrap();
            if ids == ["healthy"] {
                let mut source = beckon::source_observation::SourceObservation::unknown("healthy");
                source.availability = beckon::source_observation::SourceAvailability::Available;
                source.observed_at = Some(Instant::now());
                source.last_success = source.observed_at;
                Ok(SourceResult::Refreshed(vec![source]))
            } else {
                Err("fake unavailable source".into())
            }
        }
    })
    .unwrap();
    let listener = UnixListener::bind(root.join("fixture.sock")).unwrap();
    listener.set_nonblocking(true).unwrap();
    let mut state = State::new(
        config,
        Switches::new(&[], Poster).unwrap(),
        DisplaySet::default(),
        jobs,
        Store(Cell::new(0)),
    )
    .unwrap();
    state.step(&listener, vec![]);
    assert_eq!(
        seen.recv_timeout(Duration::from_secs(5)).unwrap(),
        ["blocked"],
        "periodic work gets one source's own deadline, never a serial all-source job"
    );
    let limit = Instant::now() + Duration::from_secs(5);
    while state
        .sources
        .observations()
        .iter()
        .all(|source| source.id != "healthy" || source.last_success.is_none())
    {
        state.step(&listener, vec![]);
        assert!(Instant::now() < limit);
        std::thread::yield_now();
    }
    assert_eq!(
        seen.recv_timeout(Duration::from_secs(5)).unwrap(),
        ["healthy"]
    );
    let observations = state.sources.observations();
    assert!(
        observations
            .iter()
            .find(|source| source.id == "blocked")
            .unwrap()
            .last_failure
            .as_ref()
            .unwrap()
            .active
    );
    assert!(
        observations
            .iter()
            .find(|source| source.id == "healthy")
            .unwrap()
            .last_failure
            .is_none()
    );
    drop(state);
    drop(listener);
    std::fs::remove_file(root.join("fixture.sock")).unwrap();
    cleanup(root);
}

#[test]
fn daemon_holds_binding_led_colors_during_long_mic_press() {
    let mut rig = NavigationRig::new();
    rig.poster.allow.set(true);
    let initial = rig.state.plan.keys.clone();
    assert!(initial.iter().all(|key| key.state.is_some()));

    rig.step(&[("pad:16", true)]);
    assert!(rig.state.switches.input_active());
    let after_expiry = Instant::now() + Duration::from_secs(16);
    rig.state.sample(after_expiry).unwrap();
    assert!(rig.state.sources.panes_at(after_expiry).is_empty());
    assert_eq!(rig.state.plan.keys, initial);

    rig.step(&[("pad:16", false)]);
    assert!(!rig.state.switches.input_active());
    rig.state.sample(after_expiry).unwrap();
    assert!(rig.state.plan.keys.iter().all(|key| key.state.is_none()));

    let mut refreshed = rig.state.sources.observations();
    for source in &mut refreshed {
        for row in &mut source.agents {
            row.observed_at = after_expiry;
        }
    }
    rig.state.sources.apply(refreshed);
    rig.state.sample(after_expiry).unwrap();
    assert_eq!(rig.state.plan.keys, initial);
}

#[test]
fn daemon_periodic_source_refresh_does_not_establish_an_authoritative_empty_ledger() {
    let (root, mut config) = fixture_config("unknown-ledger-refresh");
    config.herdr.enabled = false;
    config.sources = vec![beckon::config::AgentSourceConfig {
        id: "fake".into(),
        list: vec!["not-executed".into()],
        focus: vec![],
        activate: vec![],
        identity: None,
        refresh_ms: 1000,
    }];
    let jobs = SourceJobs::spawn(|| {
        move |_: SourceWork, _| {
            let mut observation = beckon::source_observation::SourceObservation::unknown("fake");
            observation.availability = beckon::source_observation::SourceAvailability::Available;
            Ok(SourceResult::Refreshed(vec![observation]))
        }
    })
    .unwrap();
    let listener = UnixListener::bind(root.join("fixture.sock")).unwrap();
    listener.set_nonblocking(true).unwrap();
    let mut state = State::new(
        config,
        Switches::new(&[], Poster).unwrap(),
        DisplaySet::default(),
        jobs,
        Store(Cell::new(0)),
    )
    .unwrap();
    state.step(&listener, vec![]);
    let limit = Instant::now() + Duration::from_secs(5);
    while state.pending.is_some() {
        state.step(&listener, vec![]);
        assert!(Instant::now() < limit);
        std::thread::yield_now();
    }
    state.sample(Instant::now()).unwrap();
    assert!(!state.snapshot.as_ref().unwrap().ledger_available);
    drop(state);
    drop(listener);
    std::fs::remove_file(root.join("fixture.sock")).unwrap();
    cleanup(root);
}

#[test]
fn daemon_start_refuses_a_missing_transport_owner_instead_of_legacy_main_hid() {
    struct Legacy;
    impl beckon::display::DisplaySink for Legacy {
        fn id(&self) -> &str {
            "creator-micro"
        }
        fn publish(
            &mut self,
            _: &beckon::render::RenderPlan,
        ) -> Result<beckon::display::PublishOutcome> {
            panic!("must not fall back to legacy main HID")
        }
    }
    let (root, mut config) = fixture_config("owner-required");
    config.devices.push(beckon::device::DeviceConfig {
        id: "creator-micro".into(),
        path: "candidate.toml".into(),
        definition: toml::from_str(include_str!(
            "../../tests/fixtures/creator-micro-enter.toml"
        ))
        .unwrap(),
    });
    let jobs = SourceJobs::spawn(|| move |_: SourceWork, _| Err("unused fake job".into())).unwrap();
    let engine = Switches::new(&config.devices, Poster).unwrap();
    let mut state = State::new(
        config,
        engine,
        DisplaySet::new(vec![Box::new(Legacy)]),
        jobs,
        Store(Cell::new(0)),
    )
    .unwrap();
    assert!(
        state
            .start()
            .unwrap_err()
            .to_string()
            .contains("refusing legacy")
    );
    drop(state);
    cleanup(root);
}

#[test]
fn daemon_turn_actor_barrier_actual_owner_keeps_mic_release_ahead_of_stalled_jobs_and_ipc() {
    struct Record(Rc<RefCell<Vec<bool>>>);
    impl Emitter for Record {
        fn emit(&mut self, _: &beckon::chord::Chord, down: bool) -> Result<()> {
            self.0.borrow_mut().push(down);
            Ok(())
        }
    }
    let (root, mut config) = fixture_config("turn-pressure");
    config.sources.push(beckon::config::AgentSourceConfig {
        id: "blocked-fixture".into(),
        list: vec!["not-executed".into()],
        focus: vec![],
        activate: vec![],
        identity: None,
        refresh_ms: 1000,
    });
    config.display.keys = (1..=10)
        .map(|i| beckon::render::KeyDisplay {
            id: format!("f{i}"),
            color: "#123456".parse().unwrap(),
        })
        .collect();
    config.devices.push(beckon::device::DeviceConfig{id:"mic".into(),path:"mic.toml".into(),definition:toml::from_str("adapter='test'\n[keys.mic]\nmembers=['mic:16']\naction='mic'\n[actions.mic]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'").unwrap()});
    let calls = Rc::new(RefCell::new(Vec::new()));
    let engine = Switches::new(&config.devices, Record(calls.clone())).unwrap();
    let (release, gate) = mpsc::sync_channel(1);
    let (started, seen) = mpsc::sync_channel(1);
    let jobs = SourceJobs::spawn(move || {
        move |_: SourceWork, _| {
            started.send(()).unwrap();
            let _ = gate.recv();
            Ok(SourceResult::Executed)
        }
    })
    .unwrap();
    let listener = UnixListener::bind(root.join("fixture.sock")).unwrap();
    listener.set_nonblocking(true).unwrap();
    struct BlockedStatus {
        gate: mpsc::Receiver<()>,
        entered: mpsc::SyncSender<()>,
        writes: Arc<std::sync::Mutex<Vec<beckon::hid::StatusSnapshot>>>,
    }
    impl beckon::hid::StatusWriter for BlockedStatus {
        fn write_snapshot(&mut self, snapshot: beckon::hid::StatusSnapshot) -> Result<()> {
            if snapshot.sequence == 0 {
                self.entered.send(()).unwrap();
                let _ = self.gate.recv();
            }
            self.writes.lock().unwrap().push(snapshot);
            Ok(())
        }
    }
    let (status_release, status_gate) = mpsc::sync_channel(1);
    let (status_entered, status_seen) = mpsc::sync_channel(1);
    let writes = Arc::new(std::sync::Mutex::new(Vec::new()));
    let display = beckon::display::Glove80UsbDisplay::new(BlockedStatus {
        gate: status_gate,
        entered: status_entered,
        writes: writes.clone(),
    });
    let mut state = State::new(
        config,
        engine,
        DisplaySet::new(vec![Box::new(display)]),
        jobs,
        Store(Cell::new(0)),
    )
    .unwrap();
    state.start().unwrap();
    state.step(&listener, vec![]);
    seen.recv_timeout(Duration::from_secs(5)).unwrap();
    status_seen.recv_timeout(Duration::from_secs(5)).unwrap();
    let mut clients = Vec::new();
    for _ in 0..8 {
        let (server, client) = UnixStream::pair().unwrap();
        state.peers.admit_unix(server, Instant::now()).unwrap();
        clients.push(client);
    }
    assert_eq!(state.peers.len(), 8);
    for pressed in [true, false] {
        let at = Instant::now();
        let batch = DeviceInputBatch {
            device: "mic".into(),
            completed_at: at,
            failure: None,
            batch: beckon::display::InputBatch {
                events: vec![beckon::display::DeviceEvent::Key {
                    address: "mic:16".to_string().try_into().unwrap(),
                    pressed,
                }],
                drained: true,
                continuity: beckon::display::InputContinuity::Continuous,
                ..Default::default()
            },
        };
        state.step(&listener, vec![batch]);
    }
    assert_eq!(*calls.borrow(), vec![true, false]);
    assert!(!state.switches.output_down());
    assert!(state.jobs.is_busy());
    state.plan.keys[0].state = Some(beckon::render::AgentState::Working);
    state.step(&listener, vec![]);
    state.plan.keys[0].state = Some(beckon::render::AgentState::Done);
    state.step(&listener, vec![]);
    assert!(writes.lock().unwrap().is_empty());
    status_release.send(()).unwrap();
    let limit = Instant::now() + Duration::from_secs(5);
    while writes
        .lock()
        .unwrap()
        .last()
        .is_none_or(|snapshot| snapshot.slots[0] != beckon::hid::Status::Done)
    {
        state.step(&listener, vec![]);
        assert!(Instant::now() < limit);
        std::thread::yield_now();
    }
    assert_eq!(writes.lock().unwrap().len(), 2);
    assert_eq!(*calls.borrow(), vec![true, false]);
    release.send(()).unwrap();
    state.stop();
    drop(state);
    drop(listener);
    drop(clients);
    std::fs::remove_file(root.join("fixture.sock")).unwrap();
    cleanup(root);
}
#[test]
fn daemon_pane_resolution_requires_its_own_complete_refresh() {
    use beckon::{core::BindingState, source_jobs::SourceExecutor};
    use serde_json::{Value, json};

    #[derive(Default)]
    struct Ledger {
        state: RefCell<Option<BindingState>>,
        saves: Cell<usize>,
    }
    impl BindingStore for Ledger {
        fn load(&self) -> Result<Option<BindingState>> {
            Ok(self.state.borrow().clone())
        }
        fn save(&self, state: &BindingState) -> Result<()> {
            self.saves.set(self.saves.get() + 1);
            self.state.replace(Some(state.clone()));
            Ok(())
        }
    }

    let (root, mut config) = fixture_config("explicit-pane-cohort");
    let ready = root.join("second-source-ready");
    let first_failed = root.join("first-source-failed");
    config.bindings = vec!["key1".into()];
    for (id, script) in [
        (
            "first",
            r#"test ! -f "$2" && printf '%s\n' '[{"scope":"shared","id":"x","state":"idle"}]'"#,
        ),
        ("second", r#"test -f "$1" && printf '[]\n'"#),
    ] {
        config.sources.push(beckon::config::AgentSourceConfig {
            id: id.into(),
            list: vec![
                "/bin/sh".into(),
                "-c".into(),
                script.into(),
                "fixture".into(),
                ready.to_str().unwrap().into(),
                first_failed.to_str().unwrap().into(),
            ],
            focus: vec![],
            activate: vec![],
            identity: None,
            refresh_ms: 1000,
        });
    }
    assert!(!config.herdr.enabled, "no live discovery in this fixture");
    let jobs = SourceJobs::spawn(|| {
        let mut executor = SourceExecutor::default();
        move |work, deadline| {
            executor
                .execute(work, deadline)
                .map_err(|err| format!("{err:#}"))
        }
    })
    .unwrap();
    let mut state = State::new(
        config,
        Switches::new(&[], Poster).unwrap(),
        DisplaySet::default(),
        jobs,
        Ledger::default(),
    )
    .unwrap();
    let mut request = |wire: Value| {
        let (server, mut client) = UnixStream::pair().unwrap();
        let at = Instant::now();
        let peer = state.peers.admit_unix(server, at).unwrap();
        writeln!(client, "{wire}").unwrap();
        let incoming = state.peers.poll(at).unwrap();
        assert_eq!(incoming.id, peer);
        state
            .request(peer, serde_json::from_slice(&incoming.bytes).unwrap(), at)
            .unwrap();
        assert!(state.pending.is_some(), "must use the async mutation path");
        while state.pending.is_some() {
            assert!(at.elapsed() < Duration::from_secs(5));
            state.complete(Instant::now());
            std::thread::sleep(Duration::from_millis(1));
        }
        client.set_nonblocking(true).unwrap();
        let mut bytes = Vec::new();
        let mut buffer = [0; 4096];
        while !bytes.ends_with(b"\n") {
            assert!(at.elapsed() < Duration::from_secs(5));
            state.peers.poll(Instant::now());
            match client.read(&mut buffer) {
                Ok(0) => panic!("peer closed without a complete reply"),
                Ok(count) => bytes.extend_from_slice(&buffer[..count]),
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::yield_now()
                }
                Err(error) => panic!("read fixture reply: {error}"),
            }
        }
        let reply: Value = serde_json::from_slice(&bytes).unwrap();
        assert!(
            state
                .sources
                .observations()
                .iter()
                .all(|row| !row.listing_complete)
        );
        let ledger = state.store.state.borrow().clone();
        (reply, ledger, state.store.saves.get())
    };

    let mut expected_ledger = None;
    let mut expected_saves = 0;
    for session in [Value::Null, json!("shared")] {
        let bind = json!({"op":"bind", "pane_id":"x", "session":session});
        let release = json!({"op":"release_pane", "pane_id":"x", "session":session});
        let (reply, before, saves_before) = request(bind.clone());
        assert_eq!(reply["type"], "error", "partial bind: {reply}");
        assert!(
            reply["message"].as_str().unwrap().contains("second"),
            "{reply}"
        );
        assert_eq!(before, expected_ledger);
        assert_eq!(saves_before, expected_saves);

        std::fs::write(&ready, []).unwrap();
        let (reply, bound, saves_bound) = request(bind);
        assert_eq!(reply["type"], "ok", "complete bind: {reply}");
        assert_eq!(bound.as_ref().unwrap().bindings[0].source, "first");
        assert!(saves_bound > saves_before);

        std::fs::remove_file(&ready).unwrap();
        let (reply, still_bound, saves_after) = request(release.clone());
        assert_eq!(reply["type"], "error", "partial release: {reply}");
        assert_eq!(still_bound, bound);
        assert_eq!(saves_after, saves_bound);

        std::fs::write(&ready, []).unwrap();
        let (reply, released, saves) = request(release);
        assert_eq!(reply["data"]["changed"], true, "complete release: {reply}");
        assert!(released.as_ref().unwrap().bindings.is_empty());
        (expected_ledger, expected_saves) = (released, saves);
        std::fs::remove_file(&ready).unwrap();
    }
    // Session-less qualification narrows the required cohort to the requested
    // source, but still needs a fresh listing to resolve the session.
    let qualified_bind = json!({"op":"bind", "pane_id":"x", "source":"first"});
    let qualified_release = json!({"op":"release_pane", "pane_id":"x", "source":"first"});
    let (reply, bound, saves_bound) = request(qualified_bind.clone());
    assert_eq!(reply["data"]["session"], "shared", "{reply}");
    std::fs::write(&ready, []).unwrap();
    std::fs::write(&first_failed, []).unwrap();
    for wire in [qualified_release.clone(), qualified_bind] {
        let (reply, ledger, saves) = request(wire);
        assert_eq!(reply["type"], "error", "{reply}");
        assert!(
            reply["message"]
                .as_str()
                .unwrap()
                .contains("source first did not return a complete listing"),
            "{reply}"
        );
        assert_eq!(ledger, bound);
        assert_eq!(saves, saves_bound);
    }
    std::fs::remove_file(&first_failed).unwrap();
    std::fs::remove_file(&ready).unwrap();
    let (reply, _, _) = request(qualified_release);
    assert_eq!(reply["data"]["changed"], true, "{reply}");

    for release in [
        json!({"op":"release_pane", "pane_id":"x", "session":"shared", "source":"first"}),
        json!({"op":"release_key", "key":"key1"}),
        json!({"op":"release_all"}),
    ] {
        let (reply, _, _) = request(
            json!({"op":"bind", "pane_id":"x", "session":"shared", "source":"first", "key":"key1"}),
        );
        assert_eq!(reply["type"], "ok", "source-qualified bind: {reply}");
        let (reply, ledger, _) = request(release);
        assert_eq!(reply["type"], "ok", "{reply}");
        assert!(ledger.unwrap().bindings.is_empty());
    }
    drop(state);
    cleanup(root);
}

#[test]
fn daemon_staged_mutation_expired_client_never_saves_or_replays() {
    let (root, config) = fixture_config("expired-mutation");
    let jobs =
        SourceJobs::spawn(|| move |_: SourceWork, _| Ok(SourceResult::Refreshed(vec![]))).unwrap();
    let mut state = State::new(
        config,
        Switches::new(&[], Poster).unwrap(),
        DisplaySet::default(),
        jobs,
        Store(Cell::new(0)),
    )
    .unwrap();
    let (server, mut client) = UnixStream::pair().unwrap();
    client.write_all(b"{}\n").unwrap();
    let now = Instant::now();
    let id = state.peers.admit_unix(server, now).unwrap();
    state.peers.poll(now).unwrap();
    state.request(id, Request::ReleaseAll {}, now).unwrap();
    state.complete(now + Duration::from_secs(2));
    assert_eq!(
        state.store.0.get(),
        0,
        "expired staged work must not even load/reconcile the ledger"
    );
    assert!(state.pending.is_none());
    drop(state);
    cleanup(root);
}

#[test]
fn daemon_failed_explicit_refresh_does_not_invent_failures_for_unobserved_sources() {
    let (root, mut config) = fixture_config("refresh-no-invented-failure");
    config.sources.push(beckon::config::AgentSourceConfig {
        id: "healthy".into(),
        list: vec!["not-executed".into()],
        focus: vec![],
        activate: vec![],
        identity: None,
        refresh_ms: 1000,
    });
    let jobs = SourceJobs::spawn(|| {
        move |_: SourceWork, _| Err("aggregate fixture job failed before returning evidence".into())
    })
    .unwrap();
    let mut state = State::new(
        config,
        Switches::new(&[], Poster).unwrap(),
        DisplaySet::default(),
        jobs,
        Store(Cell::new(0)),
    )
    .unwrap();
    let at = Instant::now();
    let mut healthy = beckon::source_observation::SourceObservation::unknown("healthy");
    healthy.availability = beckon::source_observation::SourceAvailability::Available;
    healthy.observed_at = Some(at);
    healthy.last_success = Some(at);
    state.sources.apply(vec![healthy]);
    let (server, mut client) = UnixStream::pair().unwrap();
    client.write_all(b"{}\n").unwrap();
    let peer = state.peers.admit_unix(server, at).unwrap();
    state.peers.poll(at).unwrap();
    state.request(peer, Request::Refresh {}, at).unwrap();
    let limit = Instant::now() + Duration::from_secs(5);
    while state.pending.is_some() {
        state.complete(Instant::now());
        assert!(Instant::now() < limit);
        std::thread::yield_now();
    }
    let cached = &state.sources.observations()[0];
    assert_eq!(cached.last_success, Some(at));
    assert!(
        cached.last_failure.is_none(),
        "job failure is not new source-specific unavailability evidence"
    );
    assert_eq!(
        cached.observed_at,
        Some(at),
        "keep original evidence ages; natural staleness still applies"
    );
    drop(state);
    cleanup(root);
}
#[test]
fn actual_daemon_runtime_status_are_cache_only_and_advertise_implemented_capabilities() {
    let (root, config) = fixture_config("read-only-owner");
    let started = Arc::new(AtomicUsize::new(0));
    let worker_count = started.clone();
    let jobs = SourceJobs::spawn(move || {
        move |_: SourceWork, _| {
            worker_count.fetch_add(1, Ordering::SeqCst);
            Err("unexpected command job".into())
        }
    })
    .unwrap();
    let mut state = State::new(
        config,
        Switches::new(&[], Poster).unwrap(),
        DisplaySet::default(),
        jobs,
        Store(Cell::new(0)),
    )
    .unwrap();
    state.sample(Instant::now()).unwrap();
    assert_eq!(state.store.0.get(), 1);
    for request in [
        Request::RuntimeSnapshot { version: 1 },
        Request::Status {},
        Request::RuntimeSnapshot { version: 999 },
    ] {
        let (server, mut client) = UnixStream::pair().unwrap();
        client.set_nonblocking(true).unwrap();
        client.write_all(b"{}\n").unwrap();
        let now = Instant::now();
        let id = state.peers.admit_unix(server, now).unwrap();
        assert_eq!(state.peers.poll(now).unwrap().id, id);
        state.request(id, request, now).unwrap();
        state.peers.poll(now);
        let mut bytes = Vec::new();
        let mut buffer = [0u8; 65536];
        for _ in 0..256 {
            if let Ok(count) = client.read(&mut buffer) {
                bytes.extend_from_slice(&buffer[..count]);
            }
            if bytes.ends_with(b"\n") {
                break;
            }
            state.peers.poll(now);
        }
        let wire: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        if let Some(capabilities) = wire.pointer("/data/configuration/capabilities") {
            assert_eq!(
                capabilities["runtime_snapshot_versions"],
                serde_json::json!([1])
            );
            assert_eq!(capabilities["status_read_only"], true);
        }
    }
    assert_eq!(state.store.0.get(), 1);
    assert_eq!(started.load(Ordering::SeqCst), 0);
    drop(state);
    cleanup(root);
}

// AIDEV-NOTE: review correction 6, deterministic. ONE injected decision clock drives
// turn admission/activation creation AND every navigation freshness check, including
// the final check after the ledger read. The fake ledger advances that clock. Bounded
// original-receipt authority: <=50ms (inclusive) submits exactly once, >50ms never.
#[test]
fn ordinary_input_navigation_submission_shared_clock_accepts_within_50ms_rejects_beyond() {
    struct ClockLedger {
        inner: NavigationLedger,
        time: Rc<Cell<Instant>>,
        advance: Rc<Cell<Duration>>,
    }
    impl BindingStore for ClockLedger {
        fn load(&self) -> Result<Option<beckon::core::BindingState>> {
            self.time
                .set(self.time.get() + self.advance.replace(Duration::ZERO));
            self.inner.load()
        }
        fn save(&self, _: &beckon::core::BindingState) -> Result<()> {
            panic!("physical navigation must not save the ledger")
        }
    }
    let rig = NavigationRig::new();
    let mut submitted = vec![];
    for ledger_ms in [0, 12, 50, 51, 60] {
        let (sent, seen) = mpsc::channel();
        let jobs = SourceJobs::spawn(move || {
            move |work: SourceWork, _| {
                sent.send(work).unwrap();
                Ok(SourceResult::Executed)
            }
        })
        .unwrap();
        let start = Instant::now();
        let time = Rc::new(Cell::new(start));
        let advance = Rc::new(Cell::new(Duration::ZERO));
        let config = rig.state.config.clone();
        let engine = Switches::new(&config.devices, NavigationPoster::default()).unwrap();
        let mut state = State::new(
            config,
            engine,
            DisplaySet::default(),
            jobs,
            ClockLedger {
                inner: rig.state.store.clone(),
                time: time.clone(),
                advance: advance.clone(),
            },
        )
        .unwrap();
        let clock = time.clone();
        state.clock = Rc::new(move || clock.get());
        state
            .refresh_due
            .insert("fixture".into(), start + Duration::from_secs(60));
        let mut source = beckon::source_observation::SourceObservation::unknown("fixture");
        source.availability = beckon::source_observation::SourceAvailability::Available;
        source.observed_at = Some(start);
        source.last_success = Some(start);
        source.observed_sessions.insert("scope".into());
        source.agents=(1..=2).map(|i|beckon::source_observation::AgentObservation{agent:serde_json::from_value(serde_json::json!({"source":"fixture","session":"scope","pane_id":format!("pane-{i}"),"agent_status":"idle","focused":false})).unwrap(),available:true,observed_at:start,title:None,title_at:None,scope_title:None,scope_title_at:None}).collect();
        state.sources.apply(vec![source]);
        let batch = |edges: &[(&str, bool)], at: Instant| {
            let mut batch = NavigationRig::batch(edges);
            batch.completed_at = at;
            batch
        };
        state.step(&rig.listener, vec![batch(&[], start)]);
        time.set(start + Duration::from_millis(5));
        advance.set(Duration::from_millis(ledger_ms));
        state.step(
            &rig.listener,
            vec![batch(&[("pad:6", true)], start + Duration::from_millis(5))],
        );
        assert_eq!(
            time.get(),
            start + Duration::from_millis(5 + ledger_ms),
            "the ledger read advanced the shared decision clock exactly once"
        );
        let navigations = std::iter::from_fn(|| seen.recv_timeout(Duration::from_millis(300)).ok())
            .filter(|work| {
                matches!(work, SourceWork::Commands(_, commands)
                    if matches!(commands.as_slice(), [SourceCommand::Navigate { .. }]))
            })
            .count();
        submitted.push((ledger_ms, navigations));
    }
    assert_eq!(
        submitted,
        [(0, 1), (12, 1), (50, 1), (51, 0), (60, 0)],
        "final post-ledger check: exactly one Navigate within 50ms of the accepted edge, none beyond"
    );
}

// AIDEV-NOTE: final exact-trigger/cleanup/exclusivity guard runs at the ACTUAL
// submission site after preparation; a change after pre-ledger checks rejects.
#[test]
fn ordinary_input_final_submission_rejects_changes_after_preparation() {
    use beckon::display::{DisplaySink, PublishOutcome, TransportEpoch};
    struct Epoch;
    impl DisplaySink for Epoch {
        fn id(&self) -> &str {
            "pad"
        }
        fn publish(&mut self, _: &beckon::render::RenderPlan) -> Result<PublishOutcome> {
            Ok(PublishOutcome::Unchanged)
        }
        fn transport_epoch(&self) -> Option<TransportEpoch> {
            Some(TransportEpoch {
                actor: 9,
                connection: 2,
                selector: 1,
            })
        }
    }
    let causes = [
        "other-control",
        "release",
        "busy-worker",
        "expired",
        "epoch",
        "config",
        "debt",
        "boundary",
        "none",
    ];
    for cause in causes {
        let mut rig = NavigationRig::new();
        rig.poster.allow.set(true);
        let at = Instant::now();
        let time = Rc::new(Cell::new(at));
        let clock = time.clone();
        rig.state.clock = Rc::new(move || clock.get());
        let activation = rig.activation_at(at);
        let reference = rig.state.store.0.borrow().bindings[0].reference();
        let mic = "pad:16".to_string().try_into().unwrap();
        match cause {
            "other-control" => rig
                .state
                .switches
                .event(&"pad:7".to_string().try_into().unwrap(), true, at)
                .unwrap(),
            "release" => rig
                .state
                .switches
                .event(&"pad:6".to_string().try_into().unwrap(), false, at)
                .unwrap(),
            "busy-worker" => rig
                .state
                .submit(
                    SourceWork::Commands(rig.state.config.clone(), vec![]),
                    Pending::Metadata,
                    at,
                )
                .unwrap(),
            "expired" => time.set(at + Duration::from_millis(51)),
            "boundary" => time.set(at + Duration::from_millis(50)),
            "epoch" => rig.state.displays = DisplaySet::new(vec![Box::new(Epoch)]),
            "config" => {
                rig.state.config.devices[0]
                    .definition
                    .keys
                    .get_mut("left")
                    .unwrap()
                    .binding = Some("key2".into())
            }
            "debt" => {
                rig.state.switches.event(&mic, true, at).unwrap();
                rig.poster.fail_up.set(true);
                assert!(rig.state.switches.event(&mic, false, at).is_err());
                assert!(rig.state.switches.output_down(), "release debt retained");
            }
            _ => {}
        }
        let result = rig
            .state
            .submit_navigation("key1".into(), reference, None, Some(activation));
        let accept = matches!(cause, "none" | "boundary");
        assert_eq!(result.is_ok(), accept, "{cause}: {result:?}");
        let navigated = std::iter::from_fn(|| rig.seen.recv_timeout(Duration::from_millis(200)).ok())
            .inspect(|_| {
                let _ = rig.release.send(());
            })
            .filter(|work| matches!(work, SourceWork::Commands(_, c) if matches!(c.as_slice(), [SourceCommand::Navigate { .. }])))
            .count();
        assert_eq!(navigated, usize::from(accept), "{cause}");
    }
}
