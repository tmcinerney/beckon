//! Ordinary-input trust gates (forward plan v2 + review-v2 amendments). The
//! scripted sink supplies exactly the owner metadata contract; ONE coherent
//! clock is shared by sink, controller decision time and Switches.
use super::*;
use crate::display::*;
use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    rc::Rc,
};

const EPOCH: TransportEpoch = TransportEpoch {
    actor: 41,
    connection: 1,
    selector: 1,
};
fn ms(v: u64) -> Duration {
    Duration::from_millis(v)
}
fn addr(id: u8) -> Address {
    format!("pad:{id}").try_into().unwrap()
}

/// One owner poll result. `None` liveness models try-lock contention.
#[derive(Clone, Default)]
struct Poll {
    events: Vec<DeviceEvent>,
    downs: DownReceipts,
    last_empty: Option<Instant>,
    continuity: Option<InputContinuity>,
    epoch_missing: bool,
    /// Liveness snapshot epoch differs from the delivered-prefix epoch.
    snapshot_epoch: Option<TransportEpoch>,
}
struct Script {
    at: Rc<Cell<Instant>>,
    queue: Rc<RefCell<VecDeque<Poll>>>,
    frontier: Cell<u64>,
    epoch: Rc<Cell<TransportEpoch>>,
    /// Default healthy liveness when nothing is scripted.
    healthy: Rc<Cell<bool>>,
    /// Timed capture: produce genuine Ready evidence for each request.
    capture: Rc<Cell<bool>>,
    request: Option<CaptureRequest>,
    claimed: bool,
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
    fn request_capture(&mut self, request: CaptureRequest) -> CaptureRequestOutcome {
        self.request = Some(request);
        CaptureRequestOutcome::Pending
    }
    fn capture_evidence(&self, id: CaptureId) -> Option<CaptureEvidence> {
        if !self.capture.get() {
            return None;
        }
        let now = self.at.get();
        let request = self
            .request
            .filter(|r| r.id == id && now >= r.not_before && now < r.expires_at)?;
        Some(CaptureEvidence {
            request,
            command_revision: 1,
            ingress_frontier: 0,
            event_frontier: 0,
            started_at: request.not_before,
            observed_at: now,
            completed_at: now,
            lease_until: request.expires_at,
            raw_frames: 0,
            partial_frame: false,
            backlog: false,
            continuity: InputContinuity::Continuous,
        })
    }
    fn try_claim_capture(&mut self, evidence: CaptureEvidence, _: Instant) -> CaptureClaim {
        self.claimed = true;
        CaptureClaim::Claimed(CaptureToken { evidence })
    }
    fn consume_capture(&mut self, _: CaptureToken, _: u64, _: Instant) -> CaptureConsume {
        assert!(self.claimed);
        self.claimed = false;
        CaptureConsume::Consumed
    }
    fn release_capture(&mut self, _: CaptureToken) {
        self.request = None;
        self.claimed = false;
    }
    fn poll_input_batch(
        &mut self,
        _: InputPollMode,
        _: InputPollBudget,
    ) -> anyhow::Result<InputBatch> {
        let now = self.at.get();
        let poll = self.queue.borrow_mut().pop_front().unwrap_or_else(|| Poll {
            last_empty: self.healthy.get().then_some(now),
            ..Default::default()
        });
        let frontier = self.frontier.get() + poll.events.len() as u64;
        self.frontier.set(frontier);
        let reset = poll
            .events
            .iter()
            .any(|e| matches!(e, DeviceEvent::Reset { .. }));
        // A real owner records every edge's original receipt (enter-timing-forward); this script uses the
        // scripted down receipt for downs and the poll instant for ups. Unscripted downs carry none.
        let mut oldest = poll.downs.oldest;
        let key_receipts = if poll.epoch_missing {
            vec![]
        } else {
            poll.events
                .iter()
                .map(|e| match e {
                    DeviceEvent::Key { pressed: true, .. } => oldest.take().or(poll.downs.newest),
                    DeviceEvent::Key { pressed: false, .. } => Some(now),
                    _ => None,
                })
                .collect()
        };
        Ok(InputBatch {
            key_receipts,
            continuity: poll.continuity.unwrap_or(if reset {
                InputContinuity::Reset
            } else {
                InputContinuity::Continuous
            }),
            transport_epoch: (!poll.epoch_missing).then_some(self.epoch.get()),
            event_frontier: Some(frontier),
            liveness: poll
                .last_empty
                .map(|at| (poll.snapshot_epoch.unwrap_or(self.epoch.get()), at)),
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
/// pad:6 key1 binding, pad:7/pad:8 one two-member binding, pad:16 Hold mic,
/// pad:17 Toggle, pad:18 TapHoldChords, pad:19 legacy Chord TapHold.
const CONFIG: &str = "adapter='test'
[keys.nav]\nmembers=['pad:6']\nbinding='key1'
[keys.pair]\nmembers=['pad:7','pad:8']\nbinding='key2'
[keys.mic]\nmembers=['pad:16']\naction='mic'
[keys.toggle]\nmembers=['pad:17']\naction='toggle'
[keys.send]\nmembers=['pad:18']\naction='send'
[keys.legacy]\nmembers=['pad:19']\naction='legacy'
[actions.mic]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'
[actions.toggle]\nkind='chord'\nkeys=['f1']\nmode='toggle'
[actions.send]\nkind='tap-hold-chords'\ntap_keys=['enter']\nhold_keys=['shift','enter']\nhold_ms=300
[actions.legacy]\nkind='chord'\nkeys=['a']\nmode='tap-hold'\ntap_ms=300";

struct Rig {
    start: Instant,
    at: Rc<Cell<Instant>>,
    queue: Rc<RefCell<VecDeque<Poll>>>,
    epoch: Rc<Cell<TransportEpoch>>,
    healthy: Rc<Cell<bool>>,
    capture: Rc<Cell<bool>>,
    displays: DisplaySet,
    turns: TurnController,
    engine: Switches<Recorder>,
    calls: Rc<RefCell<Vec<(String, bool)>>>,
    deny_up: Rc<Cell<u32>>,
    activations: Vec<BindingActivation>,
}
impl Rig {
    fn new() -> Self {
        let cfg = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition: toml::from_str(CONFIG).unwrap(),
        };
        cfg.validate(&["key1".into(), "key2".into()]).unwrap();
        let start = Instant::now();
        let at = Rc::new(Cell::new(start));
        let queue = Rc::new(RefCell::new(VecDeque::new()));
        let epoch = Rc::new(Cell::new(EPOCH));
        let healthy = Rc::new(Cell::new(true));
        let capture = Rc::new(Cell::new(false));
        let calls = Rc::new(RefCell::new(vec![]));
        let deny_up = Rc::new(Cell::new(0));
        let displays = DisplaySet::new(vec![Box::new(Script {
            at: at.clone(),
            queue: queue.clone(),
            frontier: Cell::new(0),
            epoch: epoch.clone(),
            healthy: healthy.clone(),
            capture: capture.clone(),
            request: None,
            claimed: false,
        })]);
        let mut rig = Self {
            start,
            at,
            queue,
            epoch,
            healthy,
            capture,
            displays,
            turns: TurnController::new(std::slice::from_ref(&cfg)),
            engine: Switches::new(&[cfg], Recorder(calls.clone(), deny_up.clone())).unwrap(),
            calls,
            deny_up,
            activations: vec![],
        };
        rig.turn(0);
        rig
    }
    /// Production order: service, (publish elided), request captures last.
    fn turn(&mut self, at_ms: u64) {
        let now = self.start + ms(at_ms);
        self.at.set(now);
        let at = self.at.clone();
        let outcome = self.turns.service_transports(
            &mut self.engine,
            &mut self.displays,
            vec![],
            InputPollBudget {
                deadline: now + ms(5),
                max_raw_frames: 128,
            },
            move || at.get(),
            false,
        );
        self.activations.extend(outcome.activations);
        self.turns
            .request_captures(&mut self.engine, &mut self.displays, now);
    }
    fn script(&self, poll: Poll) {
        self.queue.borrow_mut().push_back(poll);
    }
    fn key(&self, id: u8, pressed: bool, received_ms: Option<u64>, live_ms: u64) {
        let mut downs = DownReceipts::default();
        if let Some(r) = received_ms {
            downs.record(self.start + ms(r));
        }
        self.script(Poll {
            events: vec![DeviceEvent::Key {
                address: addr(id),
                pressed,
            }],
            downs,
            last_empty: Some(self.start + ms(live_ms)),
            ..Default::default()
        });
    }
    fn posts(&self) -> Vec<bool> {
        self.calls.borrow().iter().map(|(_, d)| *d).collect()
    }
}

#[test]
fn ordinary_gate_contention_keeps_owned_mic_until_cached_liveness_expires() {
    let mut rig = Rig::new();
    rig.key(16, true, Some(10), 10);
    rig.turn(10);
    assert_eq!(
        rig.posts(),
        [true],
        "precondition: fresh ordinary mic accepted"
    );
    // Contention: liveness unavailable on every poll from 15ms.
    rig.healthy.set(false);
    rig.key(6, true, Some(20), 0);
    rig.queue.borrow_mut().back_mut().unwrap().last_empty = None;
    for t in [15, 20, 30, 40, 55] {
        rig.turn(t);
        assert!(
            rig.engine.output_down(),
            "transient unavailability is not loss at {t}ms"
        );
    }
    assert!(
        rig.activations.is_empty(),
        "no new authority without coherent liveness"
    );
    rig.turn(61);
    assert_eq!(
        rig.posts(),
        [true, false],
        "cached evidence older than 50ms finally releases owned mic exactly once"
    );
    // Recovery never replays the physically held, quarantined key1.
    rig.healthy.set(true);
    for t in [65, 70, 75] {
        rig.turn(t);
    }
    assert!(rig.activations.is_empty());
    rig.key(6, false, None, 80);
    rig.turn(80);
    rig.key(6, true, Some(85), 85);
    rig.turn(85);
    assert_eq!(rig.activations.len(), 1, "fresh released gesture recovers");
}

#[test]
fn ordinary_gate_future_backward_and_epoch_mismatch_liveness_grant_nothing() {
    for case in ["future", "backward", "epoch", "snapshot-epoch"] {
        let mut rig = Rig::new();
        rig.turn(10);
        let mut poll = Poll {
            events: vec![DeviceEvent::Key {
                address: addr(6),
                pressed: true,
            }],
            ..Default::default()
        };
        poll.downs.record(rig.start + ms(20));
        match case {
            "future" => poll.last_empty = Some(rig.start + ms(25)),
            "backward" => poll.last_empty = Some(rig.start + ms(5)),
            "epoch" => {
                poll.last_empty = Some(rig.start + ms(20));
                poll.epoch_missing = true;
            }
            _ => {
                poll.last_empty = Some(rig.start + ms(20));
                poll.snapshot_epoch = Some(TransportEpoch {
                    selector: 9,
                    ..EPOCH
                });
            }
        }
        rig.healthy.set(false);
        rig.script(poll);
        rig.turn(20);
        assert!(rig.activations.is_empty(), "{case}: no authority");
        // The cache was not renewed: it still expires from the 10ms evidence.
        rig.turn(59);
        rig.turn(61);
        assert!(
            !rig.turns.live.contains_key("pad"),
            "{case}: invalid evidence never renewed liveness cache"
        );
    }
}

#[test]
fn ordinary_gate_capture_starvation_scopes_cleanup_to_timed_controls_and_recaptures() {
    let mut rig = Rig::new();
    rig.capture.set(true);
    for t in (5..=60).step_by(5) {
        rig.turn(t);
    }
    assert!(
        rig.turns.admitted.contains("pad"),
        "precondition: genuine capture admitted"
    );
    let mut poll = Poll {
        events: [16, 17, 19]
            .map(|id| DeviceEvent::Key {
                address: addr(id),
                pressed: true,
            })
            .to_vec(),
        last_empty: Some(rig.start + ms(65)),
        ..Default::default()
    };
    for _ in 0..3 {
        poll.downs.record(rig.start + ms(65));
    }
    rig.script(poll);
    rig.turn(65);
    rig.script(Poll {
        events: vec![DeviceEvent::Key {
            address: addr(18),
            pressed: true,
        }],
        downs: {
            let mut d = DownReceipts::default();
            d.record(rig.start + ms(70));
            d
        },
        last_empty: Some(rig.start + ms(70)),
        ..Default::default()
    });
    rig.turn(70);
    let before = rig.calls.borrow().clone();
    assert_eq!(
        before.iter().filter(|(_, d)| *d).count(),
        3,
        "mic hold, toggle pulse and legacy immediate down posted: {before:?}"
    );
    assert!(
        rig.engine.next_hold_deadline("pad").is_some(),
        "TapHoldChords pending"
    );
    // Capture starvation: no Ready for >50ms while the owner stays healthy.
    rig.capture.set(false);
    for t in (75..=135).step_by(5) {
        rig.turn(t);
    }
    let after = rig.calls.borrow().clone();
    let mic = "Chord { code: 2, modifiers: 3 }";
    assert!(
        rig.engine.held_for(&addr(16)) && rig.engine.output_down(),
        "healthy ordinary mic ownership untouched by timed-history loss"
    );
    assert!(
        !after.iter().any(|(c, d)| c == mic && !*d),
        "mic never released by capture starvation: {after:?}"
    );
    let legacy_released = after
        .iter()
        .filter(|(c, d)| c.contains("code: 0,") && !*d)
        .count();
    assert_eq!(
        legacy_released, 1,
        "legacy stale-capture cleanup retained: {after:?}"
    );
    // enter-timing-forward contract change (design §1.3): capture-history starvation with healthy liveness
    // no longer cancels a pending TapHoldChords gesture; it stays pending and still cannot fire without proof.
    assert!(
        rig.engine.tap_hold_pending("pad"),
        "healthy TapHoldChords stays pending across non-decisional capture starvation"
    );
    assert!(
        !after
            .iter()
            .any(|(c, _)| c.contains("code: 36, modifiers: 4")),
        "no hold chord"
    );
    // Restored original intent ("never fired"): even past D (370) and D+10, a starved-then-unproven pending
    // gesture never fires and is cancelled by its own decision window, not replayed.
    for t in (140..=395).step_by(5) {
        rig.turn(t);
    }
    assert!(
        !rig.calls
            .borrow()
            .iter()
            .any(|(c, _)| c.contains("code: 36")),
        "TapHoldChords never fired without a covering proof: {:?}",
        rig.calls.borrow()
    );
    assert!(
        rig.engine.next_hold_deadline("pad").is_none() && !rig.engine.tap_hold_pending("pad"),
        "decision window ended: TapHoldChords cancelled, never fired"
    );
    // Genuine recapture restores timed trust; stale gesture is not replayed.
    rig.capture.set(true);
    for t in (400..=460).step_by(5) {
        rig.turn(t);
    }
    assert!(
        rig.turns.admitted.contains("pad"),
        "timed trust re-established"
    );
    assert_eq!(
        rig.calls.borrow().len(),
        after.len(),
        "no stale timed/legacy replay"
    );
}

#[test]
fn ordinary_gate_down_receipts_complete_nonfuture_and_bounded_releases_independent() {
    // (name, receipts, expected activation)
    let mut cases: Vec<(&str, Vec<Option<u64>>, bool)> = vec![
        ("exact 50ms", vec![Some(50)], true),
        ("51ms stale", vec![Some(49)], false),
        ("future", vec![Some(101)], false),
        ("fresh+stale sibling", vec![Some(99), Some(40)], false),
        ("valid+future sibling", vec![Some(99), Some(101)], false),
        ("valid+missing sibling", vec![Some(99), None], false),
    ];
    cases.push(("both fresh", vec![Some(95), Some(99)], true));
    for (name, receipts, expected) in cases {
        let mut rig = Rig::new();
        for t in (10..=95).step_by(5) {
            rig.turn(t);
        }
        let mut downs = DownReceipts::default();
        let events = receipts
            .iter()
            .enumerate()
            .map(|(i, r)| {
                if let Some(r) = r {
                    downs.record(rig.start + ms(*r));
                }
                DeviceEvent::Key {
                    address: addr(if i == 0 { 6 } else { 7 }),
                    pressed: true,
                }
            })
            .collect();
        rig.script(Poll {
            events,
            downs,
            last_empty: Some(rig.start + ms(100)),
            ..Default::default()
        });
        rig.turn(100);
        assert_eq!(!rig.activations.is_empty(), expected, "{name}");
        // Release-only batch with NO receipts and stale liveness snapshot still cleans.
        rig.script(Poll {
            events: vec![
                DeviceEvent::Key {
                    address: addr(6),
                    pressed: false,
                },
                DeviceEvent::Key {
                    address: addr(7),
                    pressed: false,
                },
            ],
            last_empty: Some(rig.start + ms(105)),
            ..Default::default()
        });
        rig.turn(105);
        assert!(
            !rig.engine.held_for(&addr(6)) && !rig.engine.held_for(&addr(7)),
            "{name}"
        );
        let before = rig.activations.len();
        rig.key(6, true, Some(110), 110);
        rig.turn(110);
        assert_eq!(
            rig.activations.len(),
            before + 1,
            "{name}: chordless quarantine cleared by release; fresh down navigates"
        );
    }
}

#[test]
fn ordinary_gate_mic_release_cleans_even_in_invalid_batch_and_reset_split_never_replays() {
    let mut rig = Rig::new();
    rig.key(16, true, Some(10), 10);
    rig.turn(10);
    // Release delivered in a batch with missing receipts, Lost continuity.
    rig.script(Poll {
        events: vec![DeviceEvent::Key {
            address: addr(16),
            pressed: false,
        }],
        continuity: Some(InputContinuity::Lost),
        ..Default::default()
    });
    rig.turn(15);
    assert_eq!(
        rig.posts(),
        [true, false],
        "release wins in an invalid batch"
    );
    // Split Reset: Reset batch then a held-down batch; the reset-batch down never activates.
    rig.script(Poll {
        events: vec![
            DeviceEvent::Reset {
                device: "pad".into(),
            },
            DeviceEvent::Key {
                address: addr(6),
                pressed: true,
            },
        ],
        downs: {
            let mut d = DownReceipts::default();
            d.record(rig.start + ms(20));
            d
        },
        last_empty: Some(rig.start + ms(20)),
        ..Default::default()
    });
    rig.turn(20);
    rig.epoch.set(TransportEpoch {
        selector: 2,
        ..EPOCH
    });
    rig.turn(25);
    rig.turn(30);
    assert!(
        rig.activations.is_empty(),
        "same-batch Reset+down and epoch change never activate"
    );
    rig.key(6, false, None, 35);
    rig.turn(35);
    rig.key(6, true, Some(40), 40);
    rig.turn(40);
    assert_eq!(rig.activations.len(), 1, "fresh gesture after recovery");
    assert_eq!(
        rig.activations[0].accepted_at,
        rig.start + ms(40),
        "original receipt"
    );
    assert_eq!(rig.activations[0].expires_at, rig.start + ms(90));
}

// AIDEV-NOTE: review fix 1 RED. A controller-only liveness-expiry cleanup must not
// forget keys that are STILL physically held: a duplicate down delivered with
// healthy metadata before the physical release must not reassert or navigate.
#[test]
fn ordinary_review_controller_watchdog_keeps_held_members_quarantined_until_release() {
    for (id, deny) in [(16u8, 0u32), (16, 1), (6, 0)] {
        let case = format!("pad:{id} deny_up={deny}");
        let mut rig = Rig::new();
        rig.key(id, true, Some(10), 10);
        rig.turn(10);
        let first_activations = rig.activations.len();
        assert_eq!(
            first_activations,
            usize::from(id == 6),
            "{case}: accepted down"
        );
        rig.deny_up.set(deny);
        rig.healthy.set(false);
        for t in [15, 30, 45, 61] {
            rig.turn(t);
        }
        assert!(
            !rig.turns.live.contains_key("pad"),
            "{case}: cached liveness expired"
        );
        // Coherent healthy metadata returns with a duplicate down for the SAME,
        // still physically held key (no release has been observed).
        rig.healthy.set(true);
        rig.key(id, true, Some(65), 65);
        rig.turn(65);
        rig.turn(70);
        let downs = rig.posts().iter().filter(|d| **d).count();
        assert_eq!(
            (downs, rig.activations.len()),
            (usize::from(id == 16), first_activations),
            "{case}: no reasserted output or navigation before physical release: {:?}",
            rig.calls.borrow()
        );
        assert!(
            rig.engine.held_for(&addr(id)),
            "{case}: physical hold still known"
        );
        rig.key(id, false, None, 75);
        rig.turn(75);
        assert!(
            !rig.engine.held_for(&addr(id)),
            "{case}: physical release clears membership"
        );
        assert!(
            !rig.engine.output_down(),
            "{case}: owned output released (retry if denied)"
        );
        if id == 16 {
            assert_eq!(
                rig.posts(),
                [true, false],
                "{case}: exactly one successful up"
            );
        }
        rig.key(id, true, Some(80), 80);
        rig.turn(80);
        assert_eq!(
            (
                rig.posts().iter().filter(|d| **d).count(),
                rig.activations.len()
            ),
            (
                usize::from(id == 16) * 2,
                first_activations + usize::from(id == 6)
            ),
            "{case}: genuinely fresh press works"
        );
    }
}
