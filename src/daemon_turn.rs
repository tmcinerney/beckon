//! Main-thread input continuity policy. Neither this module nor a timer invents
//! physical key timestamps. Only a fresh, exhausted host sample can grant trust.
#[cfg(test)]
mod actor_integration;
#[cfg(test)]
mod diagnostic_tests;
#[cfg(test)]
mod grace_tests;
#[cfg(test)]
mod ordinary_tests;
#[cfg(test)]
mod rearm_tests;
#[cfg(test)]
mod tests;
use crate::input_diagnostics::{self as diag, Code, Context};
use crate::{
    device::{Action, Address, DeviceConfig},
    display::{
        CaptureClaim, CaptureConsume, CaptureId, CaptureRequest, CaptureRequestOutcome,
        CaptureToken, DeviceEvent, DeviceInputBatch, DisplaySet, DrainFence, InputBatch,
        InputContinuity, InputPollBudget, InputPollMode, TransportEpoch, TypedFailure,
    },
    switches::{ControlFailure, Emitter, Switches, output_diagnostic},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    time::{Duration, Instant},
};

struct Control {
    id: String,
    binding: Option<String>,
    two_chord: bool,
    /// Binding-only or Chord Hold/Toggle: no deadline-sensitive decision, so its
    /// actor downs use ordinary trust, never precision-capture admission.
    ordinary: bool,
    diagnostic_ordinal: u16,
}

/// Ordinary actor trust bound: original receipt and owner liveness age.
const ORDINARY_AGE: Duration = Duration::from_millis(50);
/// TapHoldChords decision window: proof must cover the absolute deadline D within [D, D+DECISION).
const DECISION: Duration = crate::switches::TAP_HOLD_DECISION;
/// Lighting reservation before D (bounded D-lite): [D - RESERVE_BEFORE, D + DECISION).
const RESERVE_BEFORE: Duration = Duration::from_millis(20);

/// AIDEV-NOTE: one bounded soft-uncertainty episode per device. Deadlines are PER
/// opted-in owned Hold control, fixed at `anchor + G` when the episode starts (anchor =
/// last pre-uncertainty observation); never re-anchored or extended. Ends only by
/// per-control expiry (checked first), hard cleanup, physical release or a coherent
/// post-gap drain fence that main has applied (recovery). Grants no new authority.
struct Episode {
    anchor: Instant,
    /// Ordered frontier every soft boundary of this episode is known to be at or before.
    boundary: u64,
    deadlines: BTreeMap<String, Instant>,
    /// Backward/inconsistent/future fence evidence seen: this episode can only end by
    /// expiry, hard cleanup or physical release (fail closed), never by recovery.
    tainted: bool,
}

/// An accepted physical binding edge for immediate owner-thread dispatch only.
/// Private fields and move-only ownership keep IPC/key strings from forging it.
#[derive(Debug)]
pub struct BindingActivation {
    address: Address,
    binding: String,
    /// Original physical receipt of the accepting down (never delivery time).
    accepted_at: Instant,
    /// One-shot authority bound: accepted_at + 50ms, checked at final submission.
    expires_at: Instant,
    epoch: Option<TransportEpoch>,
    diagnostic: Context,
}
impl BindingActivation {
    pub fn address(&self) -> &Address {
        &self.address
    }
    pub fn binding(&self) -> &str {
        &self.binding
    }
    pub fn diagnostic_context(&self) -> Context {
        self.diagnostic
    }
    pub fn is_current(&self, now: Instant, epoch: Option<TransportEpoch>) -> bool {
        self.accepted_at <= now && now <= self.expires_at && self.epoch == epoch
    }
}

struct CaptureLeases<'a> {
    displays: &'a mut DisplaySet,
    tokens: Vec<(String, CaptureToken)>,
}
impl Drop for CaptureLeases<'_> {
    fn drop(&mut self) {
        for (device, token) in &self.tokens {
            self.displays.release_capture(device, *token);
        }
    }
}

struct ActorTurn<'a> {
    devices: &'a BTreeSet<String>,
    prefixes: &'a BTreeMap<String, u64>,
    samples: &'a BTreeMap<String, Instant>,
    /// Devices with a coherent same-epoch owner liveness snapshot THIS turn.
    live: &'a BTreeSet<String>,
}
// Ordered prefix validation is NOT empty-transport or capture admission.
// Actor batches deliberately never set a cached drained=true timing token.
fn ordered_prefix(batch: &InputBatch, budget: InputPollBudget, now: Instant) -> bool {
    !batch.partial_frame
        && batch.continuity == InputContinuity::Continuous
        && batch.raw_frames < budget.max_raw_frames
        && now < budget.deadline
        && !batch.events.iter().any(DeviceEvent::is_boundary)
}

#[derive(Default, Debug)]
pub struct TurnOutcome {
    pub needs_service: bool,
    pub activations: Vec<BindingActivation>,
    pub control_failures: Vec<ControlFailure>,
    pub input_failures: Vec<(String, TypedFailure)>,
}

pub struct TurnController {
    devices: BTreeSet<String>,
    controls: BTreeMap<Address, Control>,
    clean_at: BTreeMap<String, Instant>,
    epochs: BTreeMap<String, TransportEpoch>,
    requests: BTreeMap<String, CaptureRequest>,
    /// DIAGNOSTIC ONLY: the gesture's ORIGINAL decision deadline D for an ACCEPTED decision request (keyed by the
    /// request it was issued as). Never consulted by control; removed with the request.
    decision_tags: BTreeMap<String, (CaptureRequest, Instant)>,
    applied: BTreeMap<String, u64>,
    observed_at: BTreeMap<String, Instant>,
    capture_sequence: u64,
    admitted: BTreeSet<String>,
    /// Last coherent same-epoch owner empty-read time (ownership watchdog only).
    /// Never refreshed by an unavailable, future or backward snapshot.
    live: BTreeMap<String, Instant>,
    /// Known same-epoch hard-fault generation adopted while NOTHING was protected.
    hard_base: BTreeMap<String, u64>,
    /// Latest same-epoch hard generation observed in a coherent owner snapshot.
    hard_seen: BTreeMap<String, u64>,
    /// Latest coherent drain fence observed this epoch.
    drains: BTreeMap<String, DrainFence>,
    /// Ordered frontier main has actually APPLIED (any batch, trusted or not). Recovery
    /// evidence only; never used for capture admission (that stays `applied`).
    processed: BTreeMap<String, u64>,
    episodes: BTreeMap<String, Episode>,
    /// Devices whose owner fence evidence was invalid (future/backward/out-of-order)
    /// in the CURRENT turn; any episode created or joined this turn is poisoned.
    bad_fence: BTreeSet<String>,
}

impl TurnController {
    /// AIDEV-NOTE: a non-decisional capture miss (expired/busy/invalid/claim/consume rejection, capture-history
    /// gap) spares a healthy pending TapHoldChords gesture ONLY with independent fresh owner liveness; without it
    /// everything is cancelled exactly as before.
    fn cancel_nondecisional<E: Emitter>(
        &self,
        engine: &mut Switches<E>,
        device: &str,
        now: Instant,
    ) {
        // A fired, still-held one-shot is never erased by a capture miss (review fix 3).
        engine.cancel_pending_capture_miss(device, self.fresh_live(device, now));
    }
    fn fresh_live(&self, device: &str, now: Instant) -> bool {
        self.live
            .get(device)
            .is_some_and(|at| *at <= now && now.duration_since(*at) <= ORDINARY_AGE)
    }
    /// AIDEV-NOTE: CaptureMiss (diagnostic only). Emitted once, when the controller declares an ACCEPTED decision
    /// request expired, before its metadata is removed. The owner snapshot is time-labelled and may be older than D;
    /// contention, absence or identity mismatch mark the bits UNKNOWN (never "clear"). Reads nothing for control.
    fn capture_miss(&self, displays: &DisplaySet, device: &str, request: CaptureRequest) {
        if !diag::enabled() {
            return;
        }
        let Some((tagged, d)) = self.decision_tags.get(device).copied() else {
            return;
        };
        if tagged != request {
            return;
        }
        use diag::miss;
        let (flags, sample_at, revision) =
            match displays.diagnostic_readiness(device, request.expires_at) {
                Err(crate::display::DiagnosticReadinessError::LockBusy) => {
                    (miss::UNKNOWN | miss::LOCK_BUSY, None, None)
                }
                Err(crate::display::DiagnosticReadinessError::Unavailable) => {
                    (miss::UNKNOWN, None, None)
                }
                Ok(None) => (miss::UNKNOWN, None, None),
                Ok(Some((at, epoch, revision, bits, exhausted))) => {
                    if epoch != request.epoch {
                        (
                            miss::UNKNOWN | miss::SAMPLE_IDENTITY_MISMATCH | miss::EPOCH_MISMATCH,
                            Some(at),
                            Some(revision),
                        )
                    } else {
                        // Exhausted-read coverage judged against the ORIGINAL request bounds, never delivery time.
                        let covered = exhausted
                            .is_some_and(|e| e >= request.not_before && e < request.expires_at);
                        let bits = bits
                            | if covered {
                                0
                            } else {
                                miss::NO_EXHAUSTED_READ_IN_WINDOW
                            };
                        (bits, Some(at), Some(revision))
                    }
                }
            };
        diag::emit_extra(
            Code::CaptureMiss,
            Context {
                epoch: Some(request.epoch),
                frontier: self.applied.get(device).copied(),
                ..Default::default()
            },
            flags,
            request.id.sequence,
            [
                diag::origin_us(Some(d)),
                diag::origin_us(sample_at),
                revision,
            ],
        );
    }
    fn timing_slot(&self, device: &str) -> Option<usize> {
        if !diag::enabled() {
            return None;
        }
        let slot = self
            .devices
            .iter()
            .take(diag::timing::SLOTS)
            .position(|id| id == device);
        if slot.is_none() {
            diag::lost();
        }
        slot
    }
    fn timing_outcome(
        &self,
        device: &str,
        request: CaptureRequest,
        outcome: diag::timing::Outcome,
        reason: u16,
        at: Instant,
        consumed: Option<Instant>,
    ) {
        if let Some(slot) = self.timing_slot(device) {
            diag::timing::outcome(slot, request, outcome, reason, at, consumed);
        }
    }
    pub fn next_capture_wake(&self) -> Option<Instant> {
        self.requests
            .values()
            .map(|request| request.not_before + Duration::from_millis(5))
            .min()
    }
    /// Start (or, if one exists, join WITHOUT re-anchoring) a soft-uncertainty episode.
    /// Returns every control protected at its start, including ones that expired at once
    /// (those got `release_ownership_of`), so the caller excludes them from cleanup.
    fn soft_episode<E: Emitter>(
        &mut self,
        engine: &mut Switches<E>,
        device: &str,
        anchor: Instant,
        boundary: u64,
        now: Instant,
    ) -> BTreeSet<String> {
        if let Some(episode) = self.episodes.get_mut(device) {
            episode.boundary = episode.boundary.max(boundary);
            episode.tainted |= self.bad_fence.contains(device);
        } else {
            // Missing/changed baseline (an unobserved or intervening hard fault) cannot
            // qualify: everything takes the existing cleanup path.
            let baseline = self.hard_base.get(device);
            if baseline.is_none() || baseline != self.hard_seen.get(device) || anchor > now {
                return BTreeSet::new();
            }
            let deadlines: BTreeMap<_, _> = engine
                .protectable_holds(device)
                .into_iter()
                .filter_map(|(name, grace)| anchor.checked_add(grace).map(|at| (name, at)))
                .collect();
            if deadlines.is_empty() {
                return BTreeSet::new();
            }
            self.episodes.insert(
                device.to_owned(),
                Episode {
                    anchor,
                    boundary,
                    deadlines,
                    // AIDEV-NOTE: invalid fence evidence in the very turn that starts
                    // the episode poisons it; a later healthy fence never clears taint.
                    tainted: self.bad_fence.contains(device),
                },
            );
        }
        let keep = self.episodes[device].deadlines.keys().cloned().collect();
        self.expire_episode(engine, device, now);
        keep
    }
    /// Expiry FIRST: `now >= anchor + G` releases that control (`release_ownership`
    /// semantics) and drops it; controls no longer protectable leave without action.
    fn expire_episode<E: Emitter>(&mut self, engine: &mut Switches<E>, device: &str, now: Instant) {
        let Some(episode) = self.episodes.get_mut(device) else {
            return;
        };
        let mut expired = vec![];
        episode.deadlines.retain(|name, deadline| {
            if now >= *deadline {
                expired.push(name.clone());
                false
            } else {
                engine.hold_protectable(device, name)
            }
        });
        let evidence = (!expired.is_empty() && diag::enabled()).then_some((
            episode.anchor,
            episode.tainted,
            episode.boundary,
        ));
        if episode.deadlines.is_empty() {
            self.episodes.remove(device);
        }
        for name in expired {
            // AIDEV-NOTE: diagnostic only. Emitted for an expiry that ATTEMPTED to release
            // owned output, with this control's OWNERSHIP outcome read back after the attempt
            // (a shared chord is only reference-decremented, so this is not a posted up;
            // PosterSuccess is). A denied/failed up is cleanup-pending debt.
            let owned = evidence.is_some() && engine.output_down_for(device, &name);
            let _ = engine.release_ownership_of(device, &name);
            if let Some((anchor, tainted, boundary)) = evidence
                && owned
            {
                let ownership_released = !engine.output_down_for(device, &name);
                self.expiry_evidence(
                    engine,
                    device,
                    &name,
                    anchor,
                    tainted,
                    boundary,
                    ownership_released,
                    now,
                );
            }
        }
    }
    /// Read-only snapshot of the recovery gates at expiry (never consulted by control).
    #[allow(clippy::too_many_arguments)]
    fn expiry_evidence<E: Emitter>(
        &self,
        engine: &Switches<E>,
        device: &str,
        name: &str,
        anchor: Instant,
        tainted: bool,
        boundary: u64,
        ownership_released: bool,
        now: Instant,
    ) {
        let grace = engine.hold_grace(device, name);
        let drain = self.drains.get(device).copied();
        let hard_ok = self.hard_base.contains_key(device)
            && self.hard_base.get(device) == self.hard_seen.get(device);
        let blocked = u16::from(tainted)
            | (u16::from(drain.is_none()) << 1)
            | (u16::from(drain.is_some_and(|d| !(d.at > anchor && d.at <= now))) << 2)
            | (u16::from(drain.is_some_and(|d| d.frontier < boundary)) << 3)
            | (u16::from(
                drain.is_some_and(|d| self.processed.get(device).is_none_or(|p| *p < d.frontier)),
            ) << 4)
            | (u16::from(!hard_ok) << 5);
        let control = self
            .controls
            .iter()
            .find(|(address, control)| address.device == device && control.id == name)
            .map_or(0, |(_, control)| control.diagnostic_ordinal);
        diag::timing::expiry(
            Context {
                epoch: self.epochs.get(device).copied(),
                control,
                ..Default::default()
            },
            diag::timing::Expiry {
                anchor,
                deadline: grace.and_then(|g| anchor.checked_add(g)).unwrap_or(anchor),
                blocked,
                ownership_released,
                hard_generation: self.hard_seen.get(device).copied(),
                drain: drain.map(|d| (d.at, d.frontier)),
            },
        );
    }

    pub fn new(devices: &[DeviceConfig]) -> Self {
        let mut controls = BTreeMap::new();
        for device in devices {
            for (ordinal, (id, key)) in device.definition.keys.iter().enumerate() {
                let action = key
                    .action
                    .as_ref()
                    .and_then(|id| device.definition.actions.get(id));
                let two_chord =
                    action.is_some_and(|action| matches!(action, Action::TapHoldChords { .. }));
                // AIDEV-NOTE: legacy Chord TapHold is deliberately NOT ordinary;
                // its admission/cleanup semantics are unchanged (deferred).
                let ordinary = match action {
                    None => key.action.is_none(),
                    Some(Action::Chord { mode, .. }) => {
                        matches!(
                            mode,
                            crate::device::Mode::Hold | crate::device::Mode::Toggle
                        )
                    }
                    Some(Action::TapHoldChords { .. }) => false,
                };
                for member in &key.members {
                    controls.insert(
                        member.clone(),
                        Control {
                            id: id.clone(),
                            binding: key.binding.clone(),
                            two_chord,
                            ordinary,
                            diagnostic_ordinal: u16::try_from(ordinal + 1).unwrap_or(0),
                        },
                    );
                }
            }
        }
        Self {
            devices: devices.iter().map(|device| device.id.clone()).collect(),
            controls,
            clean_at: BTreeMap::new(),
            epochs: BTreeMap::new(),
            requests: BTreeMap::new(),
            decision_tags: BTreeMap::new(),
            applied: BTreeMap::new(),
            observed_at: BTreeMap::new(),
            capture_sequence: 0,
            admitted: BTreeSet::new(),
            live: BTreeMap::new(),
            hard_base: BTreeMap::new(),
            hard_seen: BTreeMap::new(),
            drains: BTreeMap::new(),
            processed: BTreeMap::new(),
            episodes: BTreeMap::new(),
            bad_fence: BTreeSet::new(),
        }
    }

    pub fn service<E: Emitter>(
        &mut self,
        engine: &mut Switches<E>,
        batches: Vec<DeviceInputBatch>,
        budget: InputPollBudget,
        now: Instant,
        navigation_active: bool,
    ) -> TurnOutcome {
        self.service_input(
            engine,
            batches,
            budget,
            now,
            navigation_active,
            ActorTurn {
                devices: &BTreeSet::new(),
                prefixes: &BTreeMap::new(),
                samples: &BTreeMap::new(),
                live: &BTreeSet::new(),
            },
        )
    }

    /// Sole daemon entry: polling/prefix application, actor admission and ONE
    /// observation-cutoff advance. No publication/IPC/job work spans admission.
    pub fn service_transports<E: Emitter>(
        &mut self,
        engine: &mut Switches<E>,
        displays: &mut DisplaySet,
        mut host_batches: Vec<DeviceInputBatch>,
        budget: InputPollBudget,
        mut clock: impl FnMut() -> Instant,
        navigation_active: bool,
    ) -> TurnOutcome {
        let now = clock();
        let mut early = engine.advance(now, &BTreeSet::new());
        let mut batches = displays.poll_input_batches(InputPollMode::DrainOnly, budget, &mut clock);
        batches.retain(|record| !host_batches.iter().any(|host| host.device == record.device));
        batches.append(&mut host_batches);
        for device in &self.devices {
            // AIDEV-NOTE: None can mean a contended metadata try-lock, not loss.
            // It grants no capture authority; Reset/epoch change/watchdog own cleanup.
            if let Some(epoch) = displays.transport_epoch(device)
                && self.epochs.get(device) != Some(&epoch)
            {
                let _ = engine.reset_device(device);
                self.clean_at.remove(device);
                self.requests.remove(device);
                self.decision_tags.remove(device);
                self.applied.remove(device);
                self.admitted.remove(device);
                self.live.remove(device);
                self.episodes.remove(device);
                self.hard_base.remove(device);
                self.hard_seen.remove(device);
                self.drains.remove(device);
                self.processed.remove(device);
                self.observed_at.insert(device.clone(), now);
                self.epochs.insert(device.clone(), epoch);
                if let Some(slot) = self.timing_slot(device) {
                    diag::timing::epoch(slot, epoch, false);
                }
            }
        }
        let actors: BTreeSet<_> = self.epochs.keys().cloned().collect();
        let now = clock();
        self.bad_fence.clear();
        let mut valid = BTreeMap::new();
        let mut live_now = BTreeSet::new();
        for record in &mut batches {
            if let Some(epoch) = self.epochs.get(&record.device) {
                // AIDEV-NOTE: loss metadata can precede its explicit Reset event.
                // Clear diagnostic attribution now; this grants no control trust.
                if matches!(
                    record.batch.continuity,
                    InputContinuity::Lost | InputContinuity::Reset
                ) && record.batch.transport_epoch == Some(*epoch)
                    && let Some(slot) = self.timing_slot(&record.device)
                {
                    diag::timing::epoch(slot, *epoch, true);
                }
                // AIDEV-NOTE: only a coherent same-epoch, non-future, non-backward
                // owner snapshot renews liveness. Unavailable (None/contention) grants
                // nothing this turn but is NOT itself loss; the cache ages out instead.
                if record.batch.transport_epoch == Some(*epoch)
                    && let Some((snapshot, at)) = record.batch.liveness
                    && snapshot == *epoch
                    && at <= now
                    && self.live.get(&record.device).is_none_or(|old| at >= *old)
                {
                    self.live.insert(record.device.clone(), at);
                    if now.duration_since(at) <= ORDINARY_AGE {
                        live_now.insert(record.device.clone());
                    }
                }
                // AIDEV-NOTE: hard dominance. A changed same-epoch hard generation is a
                // hard fault observed NOW (its Reset may still be queued behind soft
                // records): protected ownership is cleaned immediately.
                if let Some(owner) = record.batch.owner
                    && owner.epoch == *epoch
                {
                    let device = record.device.clone();
                    self.hard_seen.insert(device.clone(), owner.hard_generation);
                    let protecting = self.episodes.contains_key(&device)
                        || !engine.protectable_holds(&device).is_empty();
                    match self.hard_base.get(&device).copied() {
                        Some(base) if base != owner.hard_generation => {
                            // Hard evidence with protected ownership: release now, keeping
                            // still-held members quarantined until physical release (no
                            // reassert from a later completion/duplicate down).
                            if protecting {
                                let _ = engine.release_ownership(&device);
                                engine.cancel_pending(&device);
                            }
                            // AIDEV-NOTE (review fix 1): a changed hard generation is a hard fault even when the
                            // partial was already resolved before this poll (no Reset, Continuous, fresh). Held
                            // TapHoldChords never rely on mic/grace protection: invalidate them BEFORE this poll's
                            // edges are applied or anything advances.
                            for control in engine.invalidate_tap_hold(&device) {
                                diag::emit(
                                    Code::TimingCancel,
                                    Context {
                                        epoch: Some(*epoch),
                                        control,
                                        ..Default::default()
                                    },
                                    1,
                                    owner.hard_generation,
                                );
                            }
                            self.episodes.remove(&device);
                            self.hard_base.insert(device.clone(), owner.hard_generation);
                        }
                        None if !protecting => {
                            self.hard_base.insert(device.clone(), owner.hard_generation);
                        }
                        _ => {}
                    }
                    // A drain is acceptable only if not in the future and monotonic
                    // with the previous one (same identity, or newer in BOTH seq and
                    // time). Anything else is bad-clock evidence: drop it and taint any
                    // open episode so it cannot recover.
                    let previous = self.drains.get(&device).copied();
                    let consistent = owner.drain.is_some_and(|drain| {
                        drain.at <= now
                            && previous.is_none_or(|old| {
                                drain == old || (drain.seq > old.seq && drain.at >= old.at)
                            })
                    });
                    match owner.drain {
                        Some(drain) if consistent => {
                            self.drains.insert(device, drain);
                        }
                        Some(_) => {
                            self.drains.remove(&device);
                            self.bad_fence.insert(device.clone());
                            if let Some(episode) = self.episodes.get_mut(&device) {
                                episode.tainted = true;
                            }
                        }
                        None => {
                            self.drains.remove(&device);
                        }
                    }
                }
                let Some(frontier) = record.batch.event_frontier else {
                    record.batch.drained = false;
                    continue;
                };
                if record.batch.transport_epoch != Some(*epoch) || {
                    self.applied
                        .get(&record.device)
                        .is_some_and(|old| frontier < *old)
                } {
                    record.batch.drained = false;
                } else if ordered_prefix(&record.batch, budget, now) {
                    valid.insert(record.device.clone(), frontier);
                }
            }
        }
        let mut claimed = Vec::new();
        for device in &actors {
            // Expiry FIRST, before any fresh post-stall evidence can recover.
            self.expire_episode(engine, device, now);
            // Ownership watchdog: the last COHERENT owner liveness evidence expired.
            // This is demonstrated transport silence, so the device-wide reset stays.
            if let Some(anchor) = self
                .live
                .get(device)
                .copied()
                .filter(|at| now.duration_since(*at) > ORDINARY_AGE)
            {
                // AIDEV-NOTE: controller-only watchdog. The owner may still be
                // Continuous and has NOT quarantined keys still physically held, so
                // release owned output but keep those members quarantined until their
                // physical release (a genuine shared Reset keeps reset_device below).
                // Opted-in owned Holds get their bounded grace from the cached
                // PRE-uncertainty observation (never the post-gap one).
                let boundary = self.processed.get(device).copied().unwrap_or(0);
                let keep = self.soft_episode(engine, device, anchor, boundary, now);
                let _ = engine.release_ownership_except(device, &keep);
                engine.cancel_pending(device);
                self.live.remove(device);
                self.clean_at.remove(device);
                self.observed_at.remove(device);
                self.admitted.remove(device);
                live_now.remove(device);
                valid.remove(device);
                for record in &mut batches {
                    if &record.device == device {
                        record.batch.drained = false;
                    }
                }
            }
            let previous = self.observed_at.get(device).copied();
            if previous
                .is_some_and(|at| now < at || now.duration_since(at) > Duration::from_millis(50))
            {
                // AIDEV-NOTE: capture starvation is TIMED-only history loss. Reset
                // timed controls (TapHoldChords + legacy Chord TapHold, unchanged
                // semantics) and clear timed history so a genuine capture can
                // re-establish trust; healthy ordinary ownership is untouched.
                let _ = engine.reset_timed_capture_loss(device, self.fresh_live(device, now));
                self.cancel_nondecisional(engine, device, now);
                self.clean_at.remove(device);
                self.observed_at.remove(device);
                self.admitted.remove(device);
                if let Some(slot) = self.timing_slot(device)
                    && let Some(epoch) = self.epochs.get(device)
                {
                    diag::timing::epoch(slot, *epoch, true);
                }
            }
            if let Some(request) = self.requests.get(device).copied() {
                let diagnostic_timed =
                    diag::enabled() && engine.next_hold_deadline(device).is_some();
                let diagnostic = Context {
                    epoch: Some(request.epoch),
                    frontier: self.applied.get(device).copied(),
                    ..Default::default()
                };
                if now >= request.expires_at || now < request.requested_at {
                    self.capture_miss(displays, device, request);
                    self.timing_outcome(
                        device,
                        request,
                        diag::timing::Outcome::Expired,
                        0,
                        now,
                        None,
                    );
                    self.cancel_nondecisional(engine, device, now);
                    self.admitted.remove(device);
                    self.requests.remove(device);
                    self.decision_tags.remove(device);
                    if diagnostic_timed {
                        diag::emit(Code::CaptureExpired, diagnostic, 0, request.id.sequence);
                    }
                } else if let Some(evidence) = displays.capture_evidence(device, request.id) {
                    let clean = evidence.request == request
                        && Some(request.epoch) == displays.transport_epoch(device)
                        && request.requested_at <= request.not_before
                        && request.not_before <= evidence.observed_at
                        && request.not_before <= evidence.started_at
                        && evidence.started_at <= evidence.observed_at
                        && evidence.observed_at <= evidence.completed_at
                        && evidence.completed_at <= now
                        && now < evidence.lease_until
                        && evidence.lease_until <= request.expires_at
                        && previous.is_none_or(|old| {
                            evidence.observed_at >= old
                                && evidence.observed_at.duration_since(old)
                                    <= Duration::from_millis(50)
                        })
                        && now.duration_since(evidence.observed_at) <= Duration::from_millis(10)
                        && evidence.raw_frames < 128
                        && !evidence.partial_frame
                        && !evidence.backlog
                        && evidence.continuity == InputContinuity::Continuous
                        && valid
                            .get(device)
                            .is_some_and(|frontier| *frontier >= evidence.event_frontier);
                    if clean {
                        if let CaptureClaim::Claimed(token) =
                            displays.try_claim_capture(device, evidence, clock())
                        {
                            if token.evidence == evidence {
                                claimed.push((device.clone(), token));
                            } else {
                                displays.release_capture(device, token);
                                self.cancel_nondecisional(engine, device, now);
                                self.admitted.remove(device);
                                self.timing_outcome(
                                    device,
                                    request,
                                    diag::timing::Outcome::Invalid,
                                    1,
                                    now,
                                    None,
                                );
                                if diagnostic_timed {
                                    diag::emit(
                                        Code::CaptureEvidenceInvalid,
                                        diagnostic,
                                        1,
                                        request.id.sequence,
                                    );
                                }
                            }
                        } else {
                            self.cancel_nondecisional(engine, device, now);
                            self.admitted.remove(device);
                            self.timing_outcome(
                                device,
                                request,
                                diag::timing::Outcome::ClaimRejected,
                                0,
                                now,
                                None,
                            );
                            if diagnostic_timed {
                                diag::emit(
                                    Code::CaptureClaimRejected,
                                    diagnostic,
                                    0,
                                    request.id.sequence,
                                );
                            }
                        }
                    } else {
                        self.cancel_nondecisional(engine, device, now);
                        self.admitted.remove(device);
                        self.timing_outcome(
                            device,
                            request,
                            diag::timing::Outcome::Invalid,
                            0,
                            now,
                            None,
                        );
                        if diagnostic_timed {
                            diag::emit(
                                Code::CaptureEvidenceInvalid,
                                diagnostic,
                                0,
                                request.id.sequence,
                            );
                        }
                    }
                } else {
                    self.timing_outcome(
                        device,
                        request,
                        diag::timing::Outcome::NoReady,
                        0,
                        now,
                        None,
                    );
                }
            }
        }
        let mut leases = CaptureLeases {
            displays,
            tokens: claimed,
        };
        let samples = leases
            .tokens
            .iter()
            .map(|(device, token)| (device.clone(), token.evidence.observed_at))
            .collect();
        let mut outcome = self.service_input(
            engine,
            batches,
            budget,
            clock(),
            navigation_active,
            ActorTurn {
                devices: &actors,
                prefixes: &valid,
                samples: &samples,
                live: &live_now,
            },
        );
        outcome.control_failures.append(&mut early);
        // AIDEV-NOTE: absolute TapHoldChords decision end D+10 (design §3.12). AFTER this turn's queued edges
        // (a fresh pre-D up still classifies as a tap) and BEFORE any consume/advance, so no later Ready/claim/
        // re-request can extend it. Fails closed with a typed TimingCancel, no output; the cue clears.
        for device in &actors {
            for control in engine.expire_tap_hold(device, Some(now)) {
                diag::emit(
                    Code::TimingCancel,
                    Context {
                        epoch: self.epochs.get(device).copied(),
                        control,
                        ..Default::default()
                    },
                    0,
                    0,
                );
            }
        }
        for (device, frontier) in &valid {
            self.applied.insert(device.clone(), *frontier);
        }
        // AIDEV-NOTE: recovery fence, AFTER expiry. Requires a coherent drain strictly
        // newer than the episode anchor, covering every soft boundary, with an unchanged
        // known hard generation, and main having APPLIED through that drain's frontier.
        // Ends the episode only; it grants no Continuous/capture/new-down authority.
        for device in &actors {
            self.expire_episode(engine, device, now);
            let Some(episode) = self.episodes.get(device) else {
                continue;
            };
            let recovered = !episode.tainted
                && self.drains.get(device).is_some_and(|drain| {
                    drain.at > episode.anchor
                        && drain.at <= now
                        && drain.frontier >= episode.boundary
                        && self
                            .processed
                            .get(device)
                            .is_some_and(|applied| *applied >= drain.frontier)
                })
                && self.hard_base.contains_key(device)
                && self.hard_base.get(device) == self.hard_seen.get(device);
            if recovered {
                self.episodes.remove(device);
            }
        }
        for (device, token) in leases.tokens.clone() {
            let now = clock();
            let frontier = self.applied.get(&device).copied().unwrap_or(0);
            let diagnostic_timed = diag::enabled() && engine.next_hold_deadline(&device).is_some();
            if !navigation_active
                && valid.contains_key(&device)
                && leases
                    .displays
                    .consume_capture(&device, token, frontier, now)
                    == CaptureConsume::Consumed
            {
                // No calls or other work between final admission and this advance.
                outcome.control_failures.extend(engine.advance_observed(
                    now,
                    &device,
                    token.evidence.observed_at,
                ));
                self.observed_at
                    .insert(device.clone(), token.evidence.observed_at);
                self.admitted.insert(device.clone());
                self.timing_outcome(
                    &device,
                    token.evidence.request,
                    diag::timing::Outcome::Consumed,
                    0,
                    now,
                    Some(token.evidence.observed_at),
                );
            } else {
                self.cancel_nondecisional(engine, &device, now);
                self.clean_at.remove(&device);
                self.admitted.remove(&device);
                self.timing_outcome(
                    &device,
                    token.evidence.request,
                    diag::timing::Outcome::ConsumeRejected,
                    u16::from(navigation_active) | (u16::from(valid.contains_key(&device)) << 1),
                    now,
                    None,
                );
                if diagnostic_timed {
                    diag::emit(
                        Code::CaptureNotAdvanced,
                        Context {
                            epoch: Some(token.evidence.request.epoch),
                            frontier: Some(frontier),
                            ..Default::default()
                        },
                        u16::from(navigation_active)
                            | (u16::from(valid.contains_key(&device)) << 1),
                        token.evidence.request.id.sequence,
                    );
                }
            }
            leases.displays.release_capture(&device, token);
            leases.tokens.retain(|(id, _)| id != &device);
            self.requests.remove(&device);
            self.decision_tags.remove(&device);
        }
        drop(leases);
        // AIDEV-NOTE: install the bounded lighting reservation [D-20, D+10) AFTER input/decision processing and
        // BEFORE the State publishes feedback, so the periodic refresh cannot invalidate the D proof. Lifted as
        // soon as no TapHoldChords gesture is pending (fired, released, cancelled).
        let reservation_devices: Vec<_> = self.epochs.keys().cloned().collect();
        for device in reservation_devices {
            let window = engine.tap_hold_deadline(&device).and_then(|d| {
                d.checked_sub(RESERVE_BEFORE)
                    .map(|start| (start, d + DECISION))
            });
            displays.reserve_lighting(&device, window);
        }
        outcome
    }

    /// Call AFTER feedback publication. Submitting a new desired frame may
    /// invalidate a Ready lease; never immediately invalidate our own request.
    pub fn request_captures<E: Emitter>(
        &mut self,
        engine: &mut Switches<E>,
        displays: &mut DisplaySet,
        now: Instant,
    ) {
        for device in self.epochs.keys() {
            if self.requests.contains_key(device) {
                continue;
            }
            let Some(epoch) = displays.transport_epoch(device) else {
                continue;
            };
            let Some(sequence) = self.capture_sequence.checked_add(1) else {
                engine.cancel_pending(device);
                self.admitted.remove(device);
                continue;
            };
            self.capture_sequence = sequence;
            // TapHoldChords decision proof: one request covering the absolute D (not_before = D, expiry D+10).
            let mut decision_d = None;
            let (not_before, expires_at) = match engine.tap_hold_deadline(device) {
                Some(d) if now >= d + DECISION => {
                    self.capture_sequence -= 1;
                    continue;
                }
                Some(d) if now + DECISION >= d => {
                    decision_d = Some(d);
                    (d.max(now), d + DECISION)
                }
                _ => {
                    let not_before = engine
                        .next_hold_deadline(device)
                        .filter(|at| *at >= now && *at <= now + Duration::from_millis(10))
                        .unwrap_or(now);
                    (not_before, not_before + Duration::from_millis(10))
                }
            };
            let request = CaptureRequest {
                id: CaptureId {
                    actor: epoch.actor,
                    sequence,
                },
                epoch,
                requested_at: now,
                not_before,
                expires_at,
            };
            if let Some(slot) = self.timing_slot(device) {
                diag::timing::request(slot, request);
            }
            if displays.request_capture(device, request) == CaptureRequestOutcome::Pending {
                self.requests.insert(device.clone(), request);
                // Only an ACCEPTED decision request is tagged; rejected/background requests never are.
                match decision_d {
                    Some(d) if diag::enabled() => {
                        self.decision_tags.insert(device.clone(), (request, d));
                    }
                    _ => {
                        self.decision_tags.remove(device);
                    }
                }
            } else {
                self.timing_outcome(
                    device,
                    request,
                    diag::timing::Outcome::RequestRejected,
                    0,
                    now,
                    None,
                );
            }
        }
    }

    fn service_input<E: Emitter>(
        &mut self,
        engine: &mut Switches<E>,
        batches: Vec<DeviceInputBatch>,
        budget: InputPollBudget,
        now: Instant,
        navigation_active: bool,
        actor_turn: ActorTurn<'_>,
    ) -> TurnOutcome {
        let actors = actor_turn.devices;
        let mut outcome = TurnOutcome {
            needs_service: batches.iter().any(|record| {
                record.batch.raw_frames >= budget.max_raw_frames
                    || record.batch.events.len() >= 128
                    || record.batch.partial_frame
            }),
            control_failures: engine.advance(now, &BTreeSet::new()),
            ..Default::default()
        };
        let mut trusted = BTreeSet::new();
        let mut seen = BTreeSet::new();
        for record in batches {
            if !self.devices.contains(&record.device) || !seen.insert(record.device.clone()) {
                continue;
            }
            let previous = self.clean_at.get(&record.device).copied();
            let actor = actors.contains(&record.device);
            let clean = (if actor {
                actor_turn.prefixes.contains_key(&record.device)
            } else {
                record.batch.is_trusted_drain(budget, now)
            }) && record.completed_at <= now
                && previous.is_none_or(|previous| record.completed_at >= previous);
            let continuous = previous.is_some_and(|previous| {
                now >= previous && now.duration_since(previous) <= Duration::from_millis(50)
            });
            let mut edges: BTreeMap<String, (bool, bool)> = BTreeMap::new();
            let mut threshold_release = false;
            for (index, event) in record.batch.events.iter().enumerate() {
                if let DeviceEvent::Key { address, pressed } = event {
                    if address.device != record.device {
                        continue;
                    }
                    if let Some(control) = self.controls.get(address)
                        && control.two_chord
                        && !engine.held_for(address)
                    {
                        let flags = edges.entry(control.id.clone()).or_default();
                        if *pressed {
                            flags.0 = true;
                        } else {
                            flags.1 = true;
                        }
                    }
                    // A known original up receipt classifies the release itself (tap only if < D; at/after D
                    // never a tap and never a retroactive hold), so it is not processing-time ambiguous.
                    let receipt_known = actor
                        && self.controls.get(address).is_some_and(|c| c.two_chord)
                        && record.batch.receipt(index).is_some();
                    if !pressed
                        && !receipt_known
                        && engine.pending_deadline(address).is_some_and(|deadline| {
                            now >= deadline && previous.is_none_or(|at| at < deadline)
                        })
                    {
                        threshold_release = true;
                    }
                }
            }
            // AIDEV-NOTE: ordinary actor trust = coherent current-epoch ordered
            // prefix + fresh owner liveness + COMPLETE, non-future, <=50ms original
            // receipt for every decoded down. No precision capture is required.
            let decoded_downs = record
                .batch
                .events
                .iter()
                .filter(|event| {
                    matches!(event, DeviceEvent::Key { address, pressed: true }
                        if address.device == record.device)
                })
                .count();
            let receipts = record.batch.downs;
            let downs_fresh = receipts.count == decoded_downs
                && (decoded_downs == 0
                    || receipts
                        .oldest
                        .zip(receipts.newest)
                        .is_some_and(|(oldest, newest)| {
                            oldest <= newest
                                && newest <= now
                                && now.duration_since(oldest) <= ORDINARY_AGE
                        }));
            let ordinary_trusted = actor
                && clean
                && actor_turn.live.contains(&record.device)
                && downs_fresh
                && !navigation_active
                && !self.episodes.contains_key(&record.device);
            let ambiguous = !clean
                || !continuous
                || (actors.contains(&record.device) && !self.admitted.contains(&record.device))
                || (actor && !actor_turn.samples.contains_key(&record.device) && record.batch.events.iter().any(|event|matches!(event,DeviceEvent::Key{address,pressed:false} if self.controls.get(address).is_some_and(|control|control.two_chord))))
                || navigation_active
                || threshold_release
                || edges.values().any(|(down, up)| *down && *up);
            // AIDEV-NOTE: TapHoldChords pending trust (enter-timing-forward design §1–2). On an Actor device a
            // timed gesture is accepted/classified from the ordinary-trusted ordered prefix + fresh liveness +
            // COMPLETE per-edge original receipts, independent of capture admission. Pending is not authority
            // to fire a hold (that still needs the decision capture). Real faults/boundaries still cancel.
            let timed_receipts_ok =
                record
                    .batch
                    .events
                    .iter()
                    .enumerate()
                    .all(|(i, event)| match event {
                        DeviceEvent::Key { address, .. }
                            if address.device == record.device
                                && self.controls.get(address).is_some_and(|c| c.two_chord) =>
                        {
                            record.batch.receipt(i).is_some_and(|at| {
                                at <= now && now.duration_since(at) <= ORDINARY_AGE
                            })
                        }
                        _ => true,
                    });
            let pending_trusted = actor
                && clean
                && actor_turn.live.contains(&record.device)
                && timed_receipts_ok
                && downs_fresh
                && !navigation_active
                && !threshold_release
                && !edges.values().any(|(down, up)| *down && *up)
                && !self.episodes.contains_key(&record.device);
            if ambiguous {
                if actor && pending_trusted {
                    // Capture-admission ambiguity alone is non-decisional for healthy TapHoldChords; idle
                    // ones are rearmed so a fresh later press works after a cancelled gesture.
                    engine.cancel_pending_capture_miss(&record.device, true);
                    engine.rearm_tap_hold(&record.device);
                } else {
                    engine.cancel_pending(&record.device);
                }
            } else {
                engine.rearm_device(&record.device);
                trusted.insert(record.device.clone());
            }
            let key_receipts = record.batch.key_receipts.clone();
            for (event_index, event) in record.batch.events.into_iter().enumerate() {
                let edge_receipt = key_receipts.get(event_index).copied().flatten();
                match event {
                    DeviceEvent::Reset { device } if device == record.device => {
                        if let Some(slot) = self.timing_slot(&device)
                            && let Some(epoch) = self.epochs.get(&device)
                        {
                            diag::timing::epoch(slot, *epoch, true);
                        }
                        // Hard/unknown boundary ends any soft episode: full cleanup.
                        self.episodes.remove(&device);
                        if let Err(error) = engine.reset_device(&device) {
                            outcome.control_failures.push(ControlFailure {
                                device: device.clone(),
                                control: String::new(),
                                code: output_diagnostic(&error),
                            });
                        }
                        engine.cancel_pending(&device);
                        trusted.remove(&device);
                    }
                    DeviceEvent::SoftReset { device, pre_gap } if device == record.device => {
                        if let Some(slot) = self.timing_slot(&device)
                            && let Some(epoch) = self.epochs.get(&device)
                        {
                            diag::timing::epoch(slot, *epoch, true);
                        }
                        // AIDEV-NOTE: a typed soft gap preserves ONLY opted-in owned Hold
                        // controls (anchored at the Actor's PRE-gap observation); every other
                        // control gets exactly today's Reset cleanup. Wrong epoch = hard.
                        let keep = match (actor, record.batch.event_frontier) {
                            (true, Some(frontier))
                                if self.epochs.get(&device).copied()
                                    == record.batch.transport_epoch =>
                            {
                                self.soft_episode(engine, &device, pre_gap, frontier, now)
                            }
                            _ => BTreeSet::new(),
                        };
                        if let Err(error) = engine.reset_device_except(&device, &keep) {
                            outcome.control_failures.push(ControlFailure {
                                device: device.clone(),
                                control: String::new(),
                                code: output_diagnostic(&error),
                            });
                        }
                        engine.cancel_pending(&device);
                        trusted.remove(&device);
                    }
                    DeviceEvent::Key { address, pressed } if address.device == record.device => {
                        let held = engine.held_for(&address);
                        let Some(control) = self.controls.get(&address) else {
                            diag::emit(
                                Code::ControllerUnknown,
                                Context {
                                    epoch: record.batch.transport_epoch,
                                    frontier: record.batch.event_frontier,
                                    ..Default::default()
                                },
                                0,
                                0,
                            );
                            continue;
                        };
                        let diagnostic = Context {
                            epoch: record.batch.transport_epoch,
                            frontier: record.batch.event_frontier,
                            control: control.diagnostic_ordinal,
                            slot: 0,
                        };
                        let ordinary = actor && control.ordinary;
                        let flags = u16::from(clean)
                            | (u16::from(continuous) << 1)
                            | (u16::from(self.admitted.contains(&record.device)) << 2)
                            | (u16::from(actor_turn.samples.contains_key(&record.device)) << 3)
                            | (u16::from(ambiguous) << 4)
                            | (u16::from(now >= budget.deadline) << 5)
                            | (u16::from(pressed) << 6)
                            | (u16::from(held) << 7)
                            | (u16::from(control.binding.is_some()) << 8)
                            | (u16::from(control.two_chord) << 9)
                            | (u16::from(navigation_active) << 10)
                            | (u16::from(record.batch.partial_frame) << 11)
                            | (u16::from(ordinary) << 12)
                            | (u16::from(ordinary_trusted) << 13);
                        let reasons = u64::from(record.failure.is_some())
                            | (u64::from(record.batch.drained) << 1)
                            | (u64::from(record.batch.continuity == InputContinuity::Continuous)
                                << 2)
                            | (u64::from(record.batch.raw_frames >= budget.max_raw_frames) << 3)
                            | (u64::from(threshold_release) << 4)
                            | (u64::from(edges.values().any(|(down, up)| *down && *up)) << 5)
                            | (u64::from(
                                self.epochs.get(&record.device).copied()
                                    == record.batch.transport_epoch,
                            ) << 6)
                            | (u64::from(
                                record
                                    .batch
                                    .event_frontier
                                    .zip(self.applied.get(&record.device).copied())
                                    .is_some_and(|(new, old)| new < old),
                            ) << 7);
                        let _diagnostic_scope = diag::scope(diagnostic);
                        // Releases of owned output always win, including lost timing.
                        // AIDEV-NOTE: actor ordinary downs (binding, Chord Hold/Toggle)
                        // use ordinary_trusted only; timed and legacy-TapHold downs keep
                        // the capture-derived ambiguity guard unchanged.
                        let down_trusted = if ordinary {
                            ordinary_trusted
                        } else if !actor && control.ordinary && control.binding.is_some() {
                            // AIDEV-NOTE: loss-free message transports (inputkit) deliver each edge
                            // exactly once in order. A same-batch press+release tap is a real user
                            // tap, not a replay: trust the down on any clean non-actor batch.
                            clean && !navigation_active
                        } else {
                            !ambiguous
                        };
                        if actor && control.two_chord && !pending_trusted && pressed && !held {
                            diag::current(Code::ControllerQuarantined, flags, reasons);
                            engine.quarantine_down(&address);
                            continue;
                        }
                        if pressed
                            && !held
                            && !control.two_chord
                            && (if ordinary {
                                !ordinary_trusted
                            } else {
                                !clean || (actor && ambiguous)
                            })
                        {
                            diag::current(Code::ControllerQuarantined, flags, reasons);
                            if actor && let Some(slot) = self.timing_slot(&record.device) {
                                diag::timing::failure(slot, diagnostic, now);
                            }
                            engine.quarantine_down(&address);
                            continue;
                        }
                        // Timed controls on an Actor device classify from the edge's ORIGINAL receipt; an
                        // untrusted prefix supplies no receipt (fail closed). Everything else is unchanged.
                        let receipt = if actor && control.two_chord {
                            edge_receipt.filter(|_| pending_trusted)
                        } else {
                            Some(now)
                        };
                        if let Err(error) = engine.event_at(&address, pressed, receipt, now) {
                            diag::current(Code::ControllerError, flags, reasons);
                            outcome.control_failures.push(ControlFailure {
                                device: record.device.clone(),
                                control: control.id.clone(),
                                code: output_diagnostic(&error),
                            });
                        } else {
                            diag::current(Code::ControllerAccepted, flags, reasons);
                            if pressed
                                && !held
                                && down_trusted
                                && let Some(binding) = &control.binding
                            {
                                // Bounded one-shot authority from ORIGINAL receipt.
                                let received = if ordinary {
                                    receipts.oldest.unwrap_or(now)
                                } else {
                                    now
                                };
                                outcome.activations.push(BindingActivation {
                                    address,
                                    binding: binding.clone(),
                                    accepted_at: received,
                                    expires_at: received + ORDINARY_AGE,
                                    epoch: record.batch.transport_epoch,
                                    diagnostic,
                                });
                            }
                        }
                    }
                    _ => {}
                }
            }
            // Ordered APPLICATION cursor (recovery evidence only; never capture admission).
            if actor
                && record.batch.transport_epoch.is_some()
                && self.epochs.get(&record.device).copied() == record.batch.transport_epoch
                && let Some(frontier) = record.batch.event_frontier
            {
                let processed = self.processed.entry(record.device.clone()).or_insert(0);
                *processed = (*processed).max(frontier);
            }
            if clean {
                if !actor {
                    self.clean_at.insert(record.device.clone(), now);
                } else if let Some(observed) = actor_turn.samples.get(&record.device) {
                    self.clean_at.insert(record.device.clone(), *observed);
                }
            } else {
                self.clean_at.remove(&record.device);
            }
            if let Some(failure) = record.failure {
                outcome.input_failures.push((record.device, failure));
            }
        }
        for device in self.devices.difference(&seen) {
            engine.cancel_pending(device);
            self.clean_at.remove(device);
        }
        outcome
            .control_failures
            .extend(engine.advance(now, &trusted.difference(actors).cloned().collect()));
        outcome
    }
}
