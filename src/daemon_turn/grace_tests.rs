//! Hold-grace contract gates (sustained-mic-configurable-grace-plan-review). Scripted owner
//! supplies the reviewed metadata contract (liveness, hard generation, drain fence, typed
//! soft boundaries) on ONE coherent clock shared by sink, controller and Switches.
use super::*;
use crate::display::*;
use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    rc::Rc,
};

const EPOCH: TransportEpoch = TransportEpoch {
    actor: 51,
    connection: 1,
    selector: 1,
};
fn ms(v: u64) -> Duration {
    Duration::from_millis(v)
}
fn addr(id: u8) -> Address {
    format!("pad:{id}").try_into().unwrap()
}

/// Owner state the sink reports each poll unless a scripted poll overrides it.
#[derive(Clone, Copy)]
struct Owner {
    healthy: bool,
    hard: u64,
    drain_seq: u64,
    /// Records the owner has enqueued but main has not been delivered (drain fence ahead).
    backlog: u64,
    /// Liveness still reported, but no owner status (hard generation/drain) at all.
    no_status: bool,
    /// Fence time relative to now (ms, may be negative); None = now.
    fence_skew_ms: Option<i64>,
}
#[derive(Clone, Default)]
struct Poll {
    events: Vec<DeviceEvent>,
    downs: DownReceipts,
    continuity: Option<InputContinuity>,
    /// None = contention (no snapshot at all).
    unavailable: bool,
}
struct Script {
    at: Rc<Cell<Instant>>,
    queue: Rc<RefCell<VecDeque<Poll>>>,
    frontier: Cell<u64>,
    owner: Rc<Cell<Owner>>,
    epoch: Rc<Cell<TransportEpoch>>,
}
impl DisplaySink for Script {
    fn id(&self) -> &str {
        "pad"
    }
    fn publish(&mut self, _: &crate::render::RenderPlan) -> anyhow::Result<PublishOutcome> {
        Ok(PublishOutcome::Unchanged)
    }
    fn transport_epoch(&self) -> Option<TransportEpoch> {
        Some(self.epoch.get())
    }
    fn request_capture(&mut self, _: CaptureRequest) -> CaptureRequestOutcome {
        CaptureRequestOutcome::Pending
    }
    fn poll_input_batch(
        &mut self,
        _: InputPollMode,
        _: InputPollBudget,
    ) -> anyhow::Result<InputBatch> {
        let now = self.at.get();
        let poll = self.queue.borrow_mut().pop_front().unwrap_or_default();
        let frontier = self.frontier.get() + poll.events.len() as u64;
        self.frontier.set(frontier);
        let mut owner = self.owner.get();
        let epoch = self.epoch.get();
        let fence_at = match owner.fence_skew_ms {
            Some(skew) if skew >= 0 => now + ms(skew as u64),
            Some(skew) => now - ms(skew.unsigned_abs()),
            None => now,
        };
        let live = !poll.unavailable && owner.healthy;
        let snapshot = live.then(|| {
            owner.drain_seq += 1;
            self.owner.set(owner);
            OwnerStatus {
                epoch,
                hard_generation: owner.hard,
                drain: Some(DrainFence {
                    seq: owner.drain_seq,
                    at: fence_at,
                    frontier: frontier + owner.backlog,
                }),
            }
        });
        let boundary = poll.events.iter().any(DeviceEvent::is_boundary);
        Ok(InputBatch {
            continuity: poll.continuity.unwrap_or(if boundary {
                InputContinuity::Lost
            } else {
                InputContinuity::Continuous
            }),
            transport_epoch: Some(epoch),
            event_frontier: Some(frontier),
            liveness: live.then_some((epoch, now)),
            owner: snapshot.filter(|_| !owner.no_status),
            downs: poll.downs,
            events: poll.events,
            ..Default::default()
        })
    }
}
#[derive(Clone)]
struct Recorder(Rc<RefCell<Vec<(String, bool)>>>, Rc<Cell<u32>>);
impl Emitter for Recorder {
    fn emit(&mut self, chord: &crate::chord::Chord, down: bool) -> anyhow::Result<()> {
        if !down && self.1.get() > 0 {
            self.1.set(self.1.get() - 1);
            anyhow::bail!("fixture denied release");
        }
        self.0.borrow_mut().push((format!("{chord:?}"), down));
        Ok(())
    }
}
/// mic (pad:16+17, Hold, grace G1), mic2 (pad:20, Hold, grace G2), plain (pad:21, Hold,
/// no grace), toggle (pad:22), legacy tap-hold (pad:23), nav binding (pad:6).
fn config(g1: Option<u64>, g2: Option<u64>) -> String {
    let grace = |g: Option<u64>| g.map_or(String::new(), |g| format!("\nhold_grace_ms={g}"));
    format!(
        "adapter='test'
[keys.nav]\nmembers=['pad:6']\nbinding='key1'
[keys.mic]\nmembers=['pad:16','pad:17']\naction='mic'
[keys.mic2]\nmembers=['pad:20']\naction='mic2'
[keys.plain]\nmembers=['pad:21']\naction='plain'
[keys.toggle]\nmembers=['pad:22']\naction='toggle'
[keys.legacy]\nmembers=['pad:23']\naction='legacy'
[actions.mic]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'{}
[actions.mic2]\nkind='chord'\nkeys=['f2']\nmode='hold'{}
[actions.plain]\nkind='chord'\nkeys=['f3']\nmode='hold'
[actions.toggle]\nkind='chord'\nkeys=['f1']\nmode='toggle'
[actions.legacy]\nkind='chord'\nkeys=['a']\nmode='tap-hold'\ntap_ms=300",
        grace(g1),
        grace(g2)
    )
}
struct Rig<E: Emitter = Recorder> {
    start: Instant,
    at: Rc<Cell<Instant>>,
    queue: Rc<RefCell<VecDeque<Poll>>>,
    owner: Rc<Cell<Owner>>,
    epoch: Rc<Cell<TransportEpoch>>,
    displays: DisplaySet,
    turns: TurnController,
    engine: Switches<E>,
    calls: Rc<RefCell<Vec<(String, bool)>>>,
    deny_up: Rc<Cell<u32>>,
    activations: usize,
}
impl Rig {
    fn new(g1: Option<u64>, g2: Option<u64>) -> Self {
        Self::with_config(&config(g1, g2))
    }
    fn with_config(text: &str) -> Self {
        let calls = Rc::new(RefCell::new(vec![]));
        let deny_up = Rc::new(Cell::new(0));
        Rig::with_emitter(
            text,
            Recorder(calls.clone(), deny_up.clone()),
            calls,
            deny_up,
        )
    }
}
impl<E: Emitter> Rig<E> {
    fn with_emitter(
        text: &str,
        emitter: E,
        calls: Rc<RefCell<Vec<(String, bool)>>>,
        deny_up: Rc<Cell<u32>>,
    ) -> Self {
        let cfg = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition: toml::from_str(text).unwrap(),
        };
        cfg.validate(&["key1".into()]).unwrap();
        let start = Instant::now();
        let at = Rc::new(Cell::new(start));
        let queue = Rc::new(RefCell::new(VecDeque::new()));
        let owner = Rc::new(Cell::new(Owner {
            healthy: true,
            hard: 7,
            drain_seq: 0,
            backlog: 0,
            no_status: false,
            fence_skew_ms: None,
        }));
        let epoch = Rc::new(Cell::new(EPOCH));
        let mut rig = Self {
            start,
            displays: DisplaySet::new(vec![Box::new(Script {
                at: at.clone(),
                queue: queue.clone(),
                frontier: Cell::new(0),
                owner: owner.clone(),
                epoch: epoch.clone(),
            })]),
            at,
            queue,
            owner,
            epoch,
            turns: TurnController::new(std::slice::from_ref(&cfg)),
            engine: Switches::new(&[cfg], emitter).unwrap(),
            calls,
            deny_up,
            activations: 0,
        };
        rig.turn(0);
        rig
    }
    fn turn(&mut self, at_ms: u64) {
        let now = self.start + ms(at_ms);
        self.at.set(now);
        let at = self.at.clone();
        self.activations += self
            .turns
            .service_transports(
                &mut self.engine,
                &mut self.displays,
                vec![],
                InputPollBudget {
                    deadline: now + ms(5),
                    max_raw_frames: 128,
                },
                move || at.get(),
                false,
            )
            .activations
            .len();
    }
    fn run(&mut self, from: u64, to: u64) {
        for t in (from..=to).step_by(5) {
            self.turn(t);
        }
    }
    fn edges(&self, edges: &[(u8, bool)], at: u64) {
        let mut downs = DownReceipts::default();
        for (_, pressed) in edges {
            if *pressed {
                downs.record(self.start + ms(at));
            }
        }
        self.queue.borrow_mut().push_back(Poll {
            events: edges
                .iter()
                .map(|(id, pressed)| DeviceEvent::Key {
                    address: addr(*id),
                    pressed: *pressed,
                })
                .collect(),
            downs,
            ..Default::default()
        });
    }
    fn soft(&self, pre_gap_ms: u64, extra: Vec<DeviceEvent>) {
        let mut events = extra;
        events.insert(
            0,
            DeviceEvent::SoftReset {
                device: "pad".into(),
                pre_gap: self.start + ms(pre_gap_ms),
            },
        );
        self.queue.borrow_mut().push_back(Poll {
            events,
            ..Default::default()
        });
    }
    /// Press the given members at `at` (normal cadence afterwards).
    fn press(&mut self, ids: &[u8], at: u64) {
        self.edges(&ids.iter().map(|id| (*id, true)).collect::<Vec<_>>(), at);
        self.turn(at);
    }
    fn posts(&self, chord_code: &str) -> Vec<bool> {
        self.calls
            .borrow()
            .iter()
            .filter(|(c, _)| c.contains(chord_code))
            .map(|(_, d)| *d)
            .collect()
    }
    fn set(&self, f: impl FnOnce(&mut Owner)) {
        let mut o = self.owner.get();
        f(&mut o);
        self.owner.set(o);
    }
    fn red(&self, id: u8) -> bool {
        self.engine.treatments().contains_key(&addr(id))
            || (self.engine.held_for(&addr(id)) && self.engine.output_down())
    }
}
const MIC: &str = "code: 2, modifiers: 3";
const MIC2: &str = "code: 120,";
const PLAIN: &str = "code: 99,";

/// Stall `len` ms after `at` with nothing serviced, then the owner reports a typed soft
/// gap anchored at its last pre-gap observation `at`.
fn stall_with_soft_gap<E: Emitter>(rig: &mut Rig<E>, at: u64, len: u64) {
    rig.soft(at, vec![]);
    rig.turn(at + len);
}

#[test]
fn grace_gate_per_control_deadlines_and_default_off_siblings() {
    // mic G=250, mic2 G=100, plain no grace: one device, one soft gap.
    let mut rig = Rig::new(Some(250), Some(100));
    rig.press(&[16, 17, 20, 21], 10);
    rig.run(15, 100);
    assert_eq!(
        (rig.posts(MIC), rig.posts(MIC2), rig.posts(PLAIN)),
        (vec![true], vec![true], vec![true])
    );
    rig.owner.set(Owner {
        healthy: false,
        ..rig.owner.get()
    });
    stall_with_soft_gap(&mut rig, 100, 60);
    assert_eq!(
        rig.posts(PLAIN),
        [true, false],
        "default-off Hold keeps existing cleanup"
    );
    assert_eq!(rig.posts(MIC2), [true], "mic2 within its own 100ms grace");
    assert_eq!(rig.posts(MIC), [true]);
    // Owner stays unavailable: mic2 expires at anchor+100, mic at anchor+250, independently.
    rig.turn(199);
    assert_eq!(rig.posts(MIC2), [true], "199 < 100+100");
    rig.turn(200);
    assert_eq!(
        rig.posts(MIC2),
        [true, false],
        "expiry at now >= anchor+G (inclusive)"
    );
    assert_eq!(rig.posts(MIC), [true], "mic unaffected by sibling expiry");
    rig.turn(349);
    assert_eq!(rig.posts(MIC), [true], "349 < 100+250");
    rig.turn(350);
    assert_eq!(rig.posts(MIC), [true, false], "350 = anchor+250 expires");
    // No reassert while physically held; release + fresh press works.
    rig.owner.set(Owner {
        healthy: true,
        ..rig.owner.get()
    });
    rig.edges(&[(16, true)], 355);
    rig.turn(355);
    assert_eq!(
        rig.posts(MIC),
        [true, false],
        "duplicate down while held never reasserts"
    );
    rig.edges(&[(16, false), (17, false)], 360);
    rig.run(360, 380);
    rig.press(&[16], 385);
    assert_eq!(
        rig.posts(MIC),
        [true, false, true],
        "fresh press after real release"
    );
}

#[test]
fn grace_gate_boundary_249_250_251_and_late_resumption_cannot_renew() {
    for (late, expect_up) in [(249u64, false), (250, true), (251, true), (900, true)] {
        let mut rig = Rig::new(Some(250), None);
        rig.press(&[16, 17], 10);
        rig.run(15, 100);
        // Process stall: next service only at 100+late, with a FRESH healthy post-stall
        // drain available in the same poll. Expiry is checked first.
        rig.soft(100, vec![]);
        rig.turn(100 + late);
        let up = rig.posts(MIC) == [true, false];
        assert_eq!(up, expect_up, "late={late}");
        rig.run(100 + late + 5, 100 + late + 200);
        assert_eq!(
            rig.posts(MIC).iter().filter(|d| **d).count(),
            1,
            "late={late}: never reasserted"
        );
        assert_eq!(
            rig.posts(MIC).last() == Some(&false),
            expect_up,
            "late={late}: recovered episodes keep the hold"
        );
    }
}

#[test]
fn grace_gate_nested_soft_gaps_and_polls_never_reanchor() {
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    rig.owner.set(Owner {
        healthy: false,
        ..rig.owner.get()
    });
    rig.soft(100, vec![]);
    rig.turn(160);
    // Later nested soft gaps with LATER pre-gap anchors and repeated polls.
    for t in (165..=340).step_by(5) {
        if t % 40 == 0 {
            rig.soft(t - 10, vec![]);
        }
        rig.turn(t);
    }
    assert_eq!(rig.posts(MIC), [true], "349 < 100+250");
    rig.turn(350);
    assert_eq!(
        rig.posts(MIC),
        [true, false],
        "deadline fixed at the ORIGINAL anchor"
    );
}

#[test]
fn grace_gate_recovery_requires_newer_applied_drain_and_unchanged_hard_generation() {
    // Healthy post-gap drain recovers: hold continues well beyond 250ms.
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    stall_with_soft_gap(&mut rig, 100, 120);
    rig.run(225, 900);
    assert_eq!(rig.posts(MIC), [true], "recovered: no cutoff");
    assert!(rig.turns.episodes.is_empty(), "episode ended by recovery");
    // Hard generation changed (hard fault queued behind the soft marker): immediate cleanup.
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    rig.soft(100, vec![]);
    let mut o = rig.owner.get();
    o.hard += 1;
    rig.owner.set(o);
    rig.turn(160);
    assert_eq!(rig.posts(MIC), [true, false], "hard dominates soft");
    rig.run(165, 400);
    assert_eq!(
        rig.posts(MIC),
        [true, false],
        "no reassert after hard cleanup"
    );
}

#[test]
fn grace_gate_hard_reset_and_hard_markers_clean_immediately_during_grace() {
    for case in [
        "reset-after-soft",
        "reset-before-soft",
        "unknown-reset-only",
    ] {
        let mut rig = Rig::new(Some(250), None);
        rig.press(&[16, 17], 10);
        rig.run(15, 100);
        let reset = DeviceEvent::Reset {
            device: "pad".into(),
        };
        match case {
            "reset-after-soft" => rig.soft(100, vec![reset]),
            "reset-before-soft" => rig.queue.borrow_mut().push_back(Poll {
                events: vec![
                    reset,
                    DeviceEvent::SoftReset {
                        device: "pad".into(),
                        pre_gap: rig.start + ms(100),
                    },
                ],
                ..Default::default()
            }),
            _ => rig.queue.borrow_mut().push_back(Poll {
                events: vec![reset],
                ..Default::default()
            }),
        }
        rig.turn(160);
        assert_eq!(rig.posts(MIC), [true, false], "{case}: hard cleans at once");
        rig.run(165, 500);
        assert_eq!(rig.posts(MIC), [true, false], "{case}: no reassert");
    }
}

#[test]
fn grace_gate_physical_ups_apply_immediately_partial_then_last() {
    for case in [
        "up-before-soft",
        "up-during",
        "partial-then-last",
        "after-recovery",
    ] {
        let mut rig = Rig::new(Some(250), None);
        rig.press(&[16, 17], 10);
        rig.run(15, 100);
        let up = |id| DeviceEvent::Key {
            address: addr(id),
            pressed: false,
        };
        match case {
            "up-before-soft" => {
                rig.queue.borrow_mut().push_back(Poll {
                    events: vec![
                        up(16),
                        up(17),
                        DeviceEvent::SoftReset {
                            device: "pad".into(),
                            pre_gap: rig.start + ms(100),
                        },
                    ],
                    ..Default::default()
                });
                rig.turn(160);
                assert_eq!(rig.posts(MIC), [true, false], "{case}");
            }
            "up-during" => {
                rig.owner.set(Owner {
                    healthy: false,
                    ..rig.owner.get()
                });
                stall_with_soft_gap(&mut rig, 100, 60);
                assert_eq!(rig.posts(MIC), [true], "{case}: preserved");
                rig.queue.borrow_mut().push_back(Poll {
                    events: vec![up(16), up(17)],
                    unavailable: true,
                    ..Default::default()
                });
                rig.turn(170);
                assert_eq!(rig.posts(MIC), [true, false], "{case}: up applies at once");
            }
            "partial-then-last" => {
                rig.owner.set(Owner {
                    healthy: false,
                    ..rig.owner.get()
                });
                stall_with_soft_gap(&mut rig, 100, 60);
                rig.queue.borrow_mut().push_back(Poll {
                    events: vec![up(17)],
                    unavailable: true,
                    ..Default::default()
                });
                rig.turn(170);
                assert_eq!(rig.posts(MIC), [true], "{case}: first up keeps owner");
                assert!(rig.red(16), "{case}: red stays while 16 held");
                rig.queue.borrow_mut().push_back(Poll {
                    events: vec![up(16)],
                    unavailable: true,
                    ..Default::default()
                });
                rig.turn(175);
                assert_eq!(rig.posts(MIC), [true, false], "{case}: last up cleans");
            }
            _ => {
                stall_with_soft_gap(&mut rig, 100, 120);
                rig.run(225, 400);
                rig.edges(&[(16, false), (17, false)], 405);
                rig.turn(405);
                assert_eq!(rig.posts(MIC), [true, false], "{case}");
            }
        }
        assert!(!rig.engine.output_down(), "{case}: nothing owned");
        rig.run(410, 700);
        assert_eq!(
            rig.posts(MIC).iter().filter(|d| **d).count(),
            1,
            "{case}: no stale member restoration"
        );
    }
}

#[test]
fn grace_gate_expiry_denied_up_retries_and_new_downs_navigation_denied_during_grace() {
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    rig.owner.set(Owner {
        healthy: false,
        ..rig.owner.get()
    });
    stall_with_soft_gap(&mut rig, 100, 60);
    // New downs/navigation during uncertainty are denied (owner stays unavailable, and an
    // available-but-in-episode snapshot would also deny).
    rig.edges(&[(6, true), (21, true)], 165);
    rig.turn(165);
    assert_eq!(rig.activations, 0, "navigation denied during grace");
    assert!(
        rig.posts(PLAIN).is_empty(),
        "new Hold down denied during grace"
    );
    // Every release attempt denied at expiry: debt is retained (existing advance retries
    // run each turn); once posting is allowed again the debt clears exactly once.
    rig.deny_up.set(u32::MAX);
    rig.turn(350);
    assert!(
        rig.engine.output_down(),
        "denied up keeps cleanup debt at expiry"
    );
    assert!(rig.engine.posting_observation().cleanup_pending);
    rig.deny_up.set(0);
    rig.turn(355);
    assert!(!rig.engine.output_down(), "debt retried");
    assert_eq!(rig.posts(MIC), [true, false]);
    rig.owner.set(Owner {
        healthy: true,
        ..rig.owner.get()
    });
    rig.run(360, 600);
    assert_eq!(rig.posts(MIC), [true, false], "no reassert while held");
}

#[test]
fn grace_gate_toggle_legacy_and_unknown_baseline_take_existing_paths() {
    // Toggle/legacy are never protected; a soft gap resets them exactly like Reset today.
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[22, 23, 16], 10);
    rig.run(15, 100);
    stall_with_soft_gap(&mut rig, 100, 60);
    assert!(
        rig.engine
            .protectable_holds("pad")
            .iter()
            .all(|(n, _)| n == "mic"),
        "only the opted-in Hold is protectable"
    );
    assert_eq!(rig.posts(MIC), [true]);
    // (Unknown baseline: see grace_gate_unknown_or_late_adopted_baseline_never_protects.)
}

#[test]
fn grace_gate_new_downs_denied_while_episode_open_even_with_healthy_snapshot() {
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    // Episode opens; a later fence covering the boundary is not yet APPLIED (backlog),
    // so the episode stays open while snapshots are otherwise healthy and fresh.
    let mut o = rig.owner.get();
    o.backlog = 1;
    rig.owner.set(o);
    stall_with_soft_gap(&mut rig, 100, 60);
    rig.run(165, 180);
    assert!(
        rig.turns.episodes.contains_key("pad"),
        "precondition: still uncertain"
    );
    rig.edges(&[(6, true), (21, true)], 185);
    rig.turn(185);
    assert_eq!(rig.activations, 0, "no navigation while uncertain");
    assert!(
        rig.posts(PLAIN).is_empty(),
        "no new Hold down while uncertain"
    );
}

#[test]
fn grace_gate_recovery_needs_main_applied_through_drain_frontier() {
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    // Healthy, fresh, newer drains keep arriving, but always AHEAD of what main applied.
    let mut o = rig.owner.get();
    o.backlog = 1;
    rig.owner.set(o);
    stall_with_soft_gap(&mut rig, 100, 60);
    rig.run(165, 345);
    assert_eq!(rig.posts(MIC), [true], "within grace");
    rig.turn(350);
    assert_eq!(
        rig.posts(MIC),
        [true, false],
        "an unapplied fence never recovers: expires at anchor+250"
    );
}

#[test]
fn grace_gate_unknown_or_late_adopted_baseline_never_protects() {
    for late_status in [false, true] {
        let mut rig = Rig::new(Some(250), None);
        rig.turns.hard_base.clear();
        rig.turns.hard_seen.clear();
        // Liveness healthy (ordinary down admitted) but NO owner status while it is owned.
        rig.set(|o| o.no_status = true);
        rig.press(&[16, 17], 10);
        rig.run(15, 100);
        assert_eq!(
            rig.posts(MIC),
            [true],
            "precondition: owned without a known baseline"
        );
        if late_status {
            // Status appears only AFTER ownership: must not be adopted as its baseline.
            rig.set(|o| o.no_status = false);
            rig.run(105, 120);
        }
        stall_with_soft_gap(&mut rig, 120, 60);
        assert_eq!(
            rig.posts(MIC),
            [true, false],
            "late_status={late_status}: no baseline => existing cleanup, never preserved"
        );
    }
}

#[test]
fn grace_gate_shared_action_on_several_keys_keeps_independent_controls() {
    let text = config(Some(250), None).replace(
        "[keys.mic2]\nmembers=['pad:20']\naction='mic2'",
        "[keys.mic2]\nmembers=['pad:20']\naction='mic'",
    );
    let mut rig = Rig::with_config(&text);
    rig.press(&[16, 17, 20], 10);
    rig.run(15, 100);
    // Each referencing key is its own control (the real SystemEmitter refcounts the
    // shared OS chord; this recorder logs per control).
    assert_eq!(rig.posts(MIC), [true, true], "one owned down per control");
    let mut names: Vec<_> = rig
        .engine
        .protectable_holds("pad")
        .into_iter()
        .map(|(n, _)| n)
        .collect();
    names.sort();
    assert_eq!(
        names,
        ["mic", "mic2"],
        "action-wide setting: every referencing key is protectable"
    );
    rig.set(|o| o.healthy = false);
    stall_with_soft_gap(&mut rig, 100, 60);
    assert_eq!(rig.posts(MIC), [true, true], "both preserved");
    // Physical release of ONE control: the other control still owns the shared chord.
    rig.queue.borrow_mut().push_back(Poll {
        events: vec![DeviceEvent::Key {
            address: addr(20),
            pressed: false,
        }],
        unavailable: true,
        ..Default::default()
    });
    rig.turn(170);
    assert!(
        rig.red(16) && !rig.engine.held_for(&addr(20)),
        "independent per-control state"
    );
    assert_eq!(
        rig.posts(MIC),
        [true, true, false],
        "only the released control's up"
    );
    rig.turn(349);
    assert!(
        rig.engine.output_down(),
        "remaining control within its own grace"
    );
    rig.turn(350);
    assert!(
        !rig.engine.output_down(),
        "remaining control expires at its own deadline"
    );
}

#[test]
fn grace_gate_prolonged_contention_expires_from_cached_pre_uncertainty_anchor() {
    // No soft marker at all: controller-only watchdog path, contention from 100ms on.
    for (at, expect_up) in [(349u64, false), (350, true)] {
        let mut rig = Rig::new(Some(250), None);
        rig.press(&[16, 17], 10);
        rig.run(15, 100);
        for t in (105..at).step_by(5) {
            rig.queue.borrow_mut().push_back(Poll {
                unavailable: true,
                ..Default::default()
            });
            rig.turn(t);
        }
        rig.queue.borrow_mut().push_back(Poll {
            unavailable: true,
            ..Default::default()
        });
        rig.turn(at);
        assert_eq!(
            rig.posts(MIC) == [true, false],
            expect_up,
            "at={at}: anchor = last coherent 100ms"
        );
    }
}

#[test]
fn grace_gate_epoch_transition_during_grace_cleans_immediately() {
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    rig.set(|o| o.healthy = false);
    stall_with_soft_gap(&mut rig, 100, 60);
    assert_eq!(rig.posts(MIC), [true]);
    rig.epoch.set(TransportEpoch {
        selector: 2,
        ..EPOCH
    });
    rig.turn(165);
    assert_eq!(rig.posts(MIC), [true, false], "epoch change is hard");
    assert!(rig.turns.episodes.is_empty());
    rig.set(|o| o.healthy = true);
    rig.run(170, 600);
    assert_eq!(
        rig.posts(MIC),
        [true, false],
        "no reassert in the new epoch"
    );
}

#[test]
fn grace_gate_split_delivery_hard_reset_queued_behind_soft_in_later_batch() {
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    rig.set(|o| o.healthy = false);
    stall_with_soft_gap(&mut rig, 100, 60);
    assert_eq!(rig.posts(MIC), [true], "soft batch alone preserves");
    rig.queue.borrow_mut().push_back(Poll {
        events: vec![DeviceEvent::Reset {
            device: "pad".into(),
        }],
        unavailable: true,
        ..Default::default()
    });
    rig.turn(165);
    assert_eq!(
        rig.posts(MIC),
        [true, false],
        "hard delivered in the next bounded batch cleans at once"
    );
}

#[test]
fn grace_gate_owner_cleared_bit_before_main_applied_up_never_recovers_or_restores() {
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    // The owner has already read the physical ups (its fence covers them) but main has
    // not received them yet: recovery must wait for main to APPLY them.
    rig.set(|o| o.backlog = 2);
    stall_with_soft_gap(&mut rig, 100, 60);
    rig.run(165, 200);
    assert!(
        rig.turns.episodes.contains_key("pad"),
        "unapplied ups block recovery"
    );
    assert_eq!(rig.posts(MIC), [true]);
    rig.set(|o| o.backlog = 0);
    rig.edges(&[(16, false), (17, false)], 205);
    rig.turn(205);
    assert_eq!(rig.posts(MIC), [true, false], "applied ordered ups clean");
    rig.run(210, 600);
    assert_eq!(
        rig.posts(MIC),
        [true, false],
        "no member restored from any bitmap"
    );
}

#[test]
fn grace_gate_future_or_backward_fences_never_recover() {
    for (case, skew) in [("future", 5i64), ("backward", -200)] {
        let mut rig = Rig::new(Some(250), None);
        rig.press(&[16, 17], 10);
        rig.run(15, 100);
        // future: every fence is ahead of now. backward: fences were current before the
        // gap, then regress (a constant lag would merely be stale, not backward).
        if case == "future" {
            rig.set(|o| o.fence_skew_ms = Some(skew));
            stall_with_soft_gap(&mut rig, 100, 60);
        } else {
            rig.set(|o| o.healthy = false);
            stall_with_soft_gap(&mut rig, 100, 60);
            rig.set(|o| {
                o.healthy = true;
                o.fence_skew_ms = Some(skew);
            });
        }
        rig.run(165, 345);
        assert_eq!(rig.posts(MIC), [true], "{case}: within grace");
        assert!(
            rig.turns.episodes.contains_key("pad"),
            "{case}: no recovery"
        );
        rig.turn(350);
        assert_eq!(
            rig.posts(MIC),
            [true, false],
            "{case}: expires at anchor+250"
        );
    }
}

// AIDEV-NOTE: review fix 2 RED. ONE invalid fence on the exact SoftReset-starting turn,
// then only healthy evidence: the episode must never recover (expiry at anchor+G only).
#[test]
fn grace_gate_single_bad_fence_on_episode_start_poisons_recovery() {
    for (case, skew) in [("future", 5i64), ("backward", -200), ("control-healthy", 0)] {
        let mut rig = Rig::new(Some(250), None);
        rig.press(&[16, 17], 10);
        rig.run(15, 100);
        if skew != 0 {
            rig.set(|o| o.fence_skew_ms = Some(skew));
        }
        rig.soft(100, vec![]);
        rig.turn(160);
        rig.set(|o| o.fence_skew_ms = None);
        rig.run(165, 345);
        if skew == 0 {
            assert!(
                rig.turns.episodes.is_empty(),
                "{case}: healthy fence recovers"
            );
            rig.run(350, 600);
            assert_eq!(rig.posts(MIC), [true], "{case}: hold continues");
            continue;
        }
        assert_eq!(rig.posts(MIC), [true], "{case}: within grace");
        assert!(
            rig.turns.episodes.contains_key("pad"),
            "{case}: poisoned, no recovery"
        );
        rig.turn(350);
        assert_eq!(
            rig.posts(MIC),
            [true, false],
            "{case}: expires at original anchor+250"
        );
        rig.run(355, 700);
        assert_eq!(rig.posts(MIC), [true, false], "{case}: no replay");
    }
}

// AIDEV-NOTE: expiry-timing review fix 1 (reports/sustained-mic-expiry-timing-code-review.md).
// The real controller expiry path with the emitter denying (then allowing) the up: the
// expiry group must state the ACTUAL release outcome, never present a failed attempt as
// a posted up. Posting/debt behaviour is asserted identical with diagnostics on/off.
fn expiry_groups(capture: &diag::Capture) -> Vec<diag::ExpiryTiming> {
    diag::decode_expiry(&capture.records())
}
fn expire_mic(rig: &mut Rig, deny: u32) {
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    rig.set(|o| o.healthy = false);
    stall_with_soft_gap(rig, 100, 60);
    rig.deny_up.set(deny);
    rig.turn(350);
}

#[test]
fn expiry_review_denied_up_is_cleanup_pending_and_retry_success_is_not_an_expiry_release() {
    let mut behaviour = vec![];
    for enabled in [true, false] {
        let capture = enabled.then(diag::Capture::start);
        let mut rig = Rig::new(Some(250), None);
        expire_mic(&mut rig, u32::MAX);
        assert!(rig.engine.output_down(), "denied up keeps debt");
        if let Some(c) = &capture {
            let g = expiry_groups(c);
            assert_eq!(g.len(), 1, "{g:?}");
            assert!(g[0].complete);
            assert_eq!(
                g[0].ownership_released,
                Some(false),
                "a denied up is not a release: {g:?}"
            );
            assert!(g[0].cleanup_pending, "{g:?}");
        }
        rig.deny_up.set(0);
        rig.turn(355);
        assert!(!rig.engine.output_down(), "existing debt retry clears it");
        if let Some(c) = &capture {
            assert!(
                expiry_groups(c).is_empty(),
                "the later debt retry is not an expiry release"
            );
        }
        rig.set(|o| o.healthy = true);
        rig.run(360, 600);
        behaviour.push((rig.posts(MIC), rig.engine.output_down()));
    }
    assert_eq!(
        behaviour[0], behaviour[1],
        "diagnostics never alter posting/debt"
    );
    assert_eq!(behaviour[0].0, [true, false]);
}

#[test]
fn expiry_review_successful_up_is_released_and_already_released_expiry_emits_nothing() {
    let capture = diag::Capture::start();
    let mut rig = Rig::new(Some(250), None);
    expire_mic(&mut rig, 0);
    assert_eq!(rig.posts(MIC), [true, false]);
    let g = expiry_groups(&capture);
    assert_eq!(g.len(), 1);
    assert_eq!(
        (g[0].ownership_released, g[0].cleanup_pending),
        (Some(true), false)
    );
    drop(capture);
    // Already released (physical up applied) before the deadline: nothing to release.
    let capture = diag::Capture::start();
    let mut rig = Rig::new(Some(250), None);
    rig.press(&[16, 17], 10);
    rig.run(15, 100);
    rig.set(|o| o.healthy = false);
    rig.soft(
        100,
        vec![
            DeviceEvent::Key {
                address: addr(16),
                pressed: false,
            },
            DeviceEvent::Key {
                address: addr(17),
                pressed: false,
            },
        ],
    );
    rig.turn(160);
    rig.turn(350);
    assert_eq!(rig.posts(MIC), [true, false]);
    assert!(
        expiry_groups(&capture).is_empty(),
        "no expiry release group"
    );
}

#[test]
fn expiry_review_two_controls_one_failed_up_attribute_each_outcome() {
    let capture = diag::Capture::start();
    let mut rig = Rig::new(Some(250), Some(250));
    rig.press(&[16, 17, 20], 10);
    rig.run(15, 100);
    rig.set(|o| o.healthy = false);
    stall_with_soft_gap(&mut rig, 100, 60);
    rig.deny_up.set(1); // exactly the first expiring control's up is denied
    rig.turn(350);
    let g = expiry_groups(&capture);
    assert_eq!(g.len(), 2, "{g:?}");
    let mut outcomes: Vec<_> = g
        .iter()
        .map(|g| (g.control, g.ownership_released))
        .collect();
    outcomes.sort();
    let controls: Vec<_> = outcomes.iter().map(|o| o.0).collect();
    assert!(
        controls[0] != controls[1] && controls.iter().all(|c| *c > 0),
        "{g:?}"
    );
    assert_eq!(
        outcomes.iter().filter(|o| o.1 == Some(false)).count(),
        1,
        "{g:?}"
    );
    assert_eq!(outcomes.iter().filter(|o| o.1 == Some(true)).count(), 1);
}

// AIDEV-NOTE: expiry-timing final-review fix (reports/sustained-mic-expiry-timing-final-review.md).
// The REAL reference-counting SystemEmitter over a recording KeyPoster: two Hold controls
// own the SAME chord with different graces. The first expiry releases only that control's
// ownership claim (no poster up); the last posts exactly one up. The diagnostic must call
// the first an ownership release, never a posted up; only PosterSuccess proves a post.
#[derive(Clone)]
struct RecordingPoster(Rc<RefCell<Vec<(String, bool)>>>, Rc<Cell<u32>>);
impl crate::switches::KeyPoster for RecordingPoster {
    fn post(&mut self, chord: &crate::chord::Chord, down: bool) -> anyhow::Result<()> {
        if !down && self.1.get() > 0 {
            self.1.set(self.1.get() - 1);
            anyhow::bail!("fixture denied poster up");
        }
        self.0.borrow_mut().push((format!("{chord:?}"), down));
        Ok(())
    }
}
fn shared_chord_rig() -> Rig<crate::switches::SystemEmitter<RecordingPoster>> {
    let text = config(Some(100), Some(250)).replace(
        "[actions.mic]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'\nhold_grace_ms=100",
        "[actions.mic]\nkind='chord'\nkeys=['f2']\nmode='hold'\nhold_grace_ms=100",
    );
    assert!(
        text.contains("keys=['f2']\nmode='hold'\nhold_grace_ms=100"),
        "fixture: same chord"
    );
    let calls = Rc::new(RefCell::new(vec![]));
    let deny_up = Rc::new(Cell::new(0));
    let emitter = crate::switches::SystemEmitter::with_poster(RecordingPoster(
        calls.clone(),
        deny_up.clone(),
    ));
    Rig::with_emitter(&text, emitter, calls, deny_up)
}
fn poster_ups(capture: &[diag::Record]) -> usize {
    capture
        .iter()
        .filter(|r| r.code == Code::PosterSuccess && r.flags == 0)
        .count()
}

#[test]
fn expiry_shared_chord_first_owner_release_is_ownership_only_last_owner_posts_up() {
    let capture = diag::Capture::start();
    let mut rig = shared_chord_rig();
    rig.press(&[16, 17, 20], 10);
    rig.run(15, 100);
    assert_eq!(rig.posts(MIC2), [true], "one OS down for the shared chord");
    rig.set(|o| o.healthy = false);
    stall_with_soft_gap(&mut rig, 100, 60);
    capture.records();
    rig.turn(200); // mic (G=100) expires: drops its claim only.
    let first = capture.records();
    let g = diag::decode_expiry(&first);
    assert_eq!(g.len(), 1, "{g:?}");
    assert_eq!(g[0].ownership_released, Some(true), "{g:?}");
    assert_eq!(
        rig.posts(MIC2),
        [true],
        "NO poster up: the other owner holds the chord"
    );
    assert_eq!(poster_ups(&first), 0, "no typed PosterSuccess(up) evidence");
    assert!(rig.engine.output_down(), "mic2 still owns the OS chord");
    rig.turn(350); // mic2 (G=250) expires: last owner, exactly one real up.
    let last = capture.records();
    let g = diag::decode_expiry(&last);
    assert_eq!(g.len(), 1, "{g:?}");
    assert_eq!(g[0].ownership_released, Some(true));
    assert_eq!(rig.posts(MIC2), [true, false], "exactly one OS up");
    assert_eq!(
        poster_ups(&last),
        1,
        "typed PosterSuccess(up) is the posting proof"
    );
}

#[test]
fn expiry_shared_chord_denied_last_up_is_pending_debt_distinct_from_ownership_release() {
    let capture = diag::Capture::start();
    let mut rig = shared_chord_rig();
    rig.press(&[16, 17, 20], 10);
    rig.run(15, 100);
    rig.set(|o| o.healthy = false);
    stall_with_soft_gap(&mut rig, 100, 60);
    rig.turn(200);
    capture.records();
    rig.deny_up.set(u32::MAX);
    rig.turn(350);
    let records = capture.records();
    let g = diag::decode_expiry(&records);
    assert_eq!(g.len(), 1, "{g:?}");
    assert_eq!(
        (g[0].ownership_released, g[0].cleanup_pending),
        (Some(false), true)
    );
    assert_eq!(poster_ups(&records), 0);
    assert!(
        records
            .iter()
            .any(|r| r.code == Code::PosterUnknown && r.flags == 0),
        "the denied attempt is typed poster evidence"
    );
    assert!(rig.engine.output_down(), "debt retained");
    rig.deny_up.set(0);
    rig.turn(355);
    assert_eq!(
        rig.posts(MIC2),
        [true, false],
        "existing retry posts the one up"
    );
    let retry = capture.records();
    assert_eq!(poster_ups(&retry), 1, "the retry's own PosterSuccess(up)");
    assert!(
        diag::decode_expiry(&retry).is_empty(),
        "retry is not an expiry"
    );
}
