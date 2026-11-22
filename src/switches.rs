//! Pure press/release state machine. It estimates toggle state from gestures;
//! it does not claim to observe the receiving application's state.
use crate::input_diagnostics::{self as diag, Code};
use crate::{
    chord::Chord,
    device::{Action, Address, DeviceConfig, Mode, Treatment},
};
use anyhow::Result;
use std::{
    collections::{BTreeMap, BTreeSet},
    time::{Duration, Instant},
};

pub trait Emitter {
    fn posting_observation(&self) -> crate::runtime::PostingObservation {
        Default::default()
    }
    fn emit(&mut self, chord: &Chord, down: bool) -> Result<()>;
    fn pulse_down(&mut self, chord: &Chord) -> Result<()> {
        self.emit(chord, true)
    }
}

pub trait KeyPoster {
    fn post(&mut self, chord: &Chord, down: bool) -> Result<()>;
}
#[derive(Default)]
pub struct SystemPoster;
impl KeyPoster for SystemPoster {
    fn post(&mut self, chord: &Chord, down: bool) -> Result<()> {
        chord.post(down)
    }
}

#[derive(Debug)]
pub struct OutputConflict;
impl std::fmt::Display for OutputConflict {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("another output owns this primary key; release it before retrying")
    }
}
impl std::error::Error for OutputConflict {}

fn proven_no_output(error: &anyhow::Error) -> bool {
    error.downcast_ref::<OutputConflict>().is_some()
        || error.downcast_ref::<crate::chord::PostingError>().is_some()
}

pub fn output_diagnostic(error: &anyhow::Error) -> crate::display::DiagnosticCode {
    use crate::{chord::PostingError, display::DiagnosticCode};
    match error.downcast_ref::<PostingError>() {
        Some(PostingError::PermissionDenied) => DiagnosticCode::PostingDenied,
        Some(PostingError::EventCreation) => DiagnosticCode::EventCreationFailed,
        None => DiagnosticCode::OutputFailed,
    }
}

#[derive(Default)]
pub struct SystemEmitter<P: KeyPoster = SystemPoster> {
    active: BTreeMap<Chord, usize>,
    poster: P,
    observation: crate::runtime::PostingObservation,
}
impl<P: KeyPoster> SystemEmitter<P> {
    pub fn with_poster(poster: P) -> Self {
        Self {
            active: BTreeMap::new(),
            poster,
            observation: Default::default(),
        }
    }
    fn post(&mut self, chord: &Chord, down: bool) -> Result<()> {
        use crate::{
            display::{Recovery, TypedFailure},
            runtime::PostingPermission,
        };
        diag::current(Code::PosterInvoked, u16::from(down), 0);
        let result = self.poster.post(chord, down);
        diag::current(
            match &result {
                Ok(()) => Code::PosterSuccess,
                Err(error) => match error.downcast_ref::<crate::chord::PostingError>() {
                    Some(crate::chord::PostingError::PermissionDenied) => Code::PosterDenied,
                    Some(crate::chord::PostingError::EventCreation) => Code::PosterCreationFailed,
                    None => Code::PosterUnknown,
                },
            },
            u16::from(down),
            0,
        );
        let at = Instant::now();
        match &result {
            Ok(()) => {
                self.observation.permission = PostingPermission::Allowed;
                self.observation.checked_at = Some(at);
                self.observation.last_success = Some(at);
                if let Some(failure) = &mut self.observation.last_failure {
                    failure.active = false;
                }
            }
            Err(error) => {
                let code = output_diagnostic(error);
                if error.downcast_ref::<crate::chord::PostingError>().is_some() {
                    self.observation.permission =
                        if code == crate::display::DiagnosticCode::PostingDenied {
                            PostingPermission::Denied
                        } else {
                            PostingPermission::Allowed
                        };
                    self.observation.checked_at = Some(at);
                }
                self.observation.last_failure = Some(TypedFailure {
                    code,
                    at,
                    active: true,
                    recovery: if code == crate::display::DiagnosticCode::PostingDenied {
                        Recovery::GrantPostingPermission
                    } else {
                        Recovery::RetryCleanup
                    },
                });
            }
        }
        result
    }
}
impl<P: KeyPoster> Emitter for SystemEmitter<P> {
    fn posting_observation(&self) -> crate::runtime::PostingObservation {
        self.observation.clone()
    }
    fn pulse_down(&mut self, chord: &Chord) -> Result<()> {
        if self
            .active
            .keys()
            .any(|active| active.shares_primary_key(chord))
        {
            return Err(OutputConflict.into());
        }
        self.emit(chord, true)
    }
    fn emit(&mut self, chord: &Chord, down: bool) -> Result<()> {
        let count = self.active.get(chord).copied().unwrap_or(0);
        if down {
            if self
                .active
                .keys()
                .any(|active| active != chord && active.shares_primary_key(chord))
            {
                return Err(OutputConflict.into());
            }
            if count == 0
                && let Err(error) = self.post(chord, true)
            {
                // AIDEV-NOTE: an unknown posting failure may have accepted down.
                // Keep a cleanup claim; a proven preflight/creation failure cannot.
                if !proven_no_output(&error) {
                    self.active.insert(chord.clone(), 1);
                }
                return Err(error);
            }
            self.active.insert(chord.clone(), count + 1);
        } else if count > 1 {
            self.active.insert(chord.clone(), count - 1);
        } else if count == 1 {
            self.post(chord, false)?;
            self.active.remove(chord);
        }
        Ok(())
    }
}

struct Control {
    device: String,
    name: String,
    diagnostic_ordinal: u16,
    members: Vec<Address>,
    chord: Option<Chord>,
    mode: Option<Mode>,
    tap: Option<Duration>,
    hold_chord: Option<Chord>,
    /// Opt-in Chord Hold grace (reviewed 51..=250 ms); None = existing cleanup.
    hold_grace: Option<Duration>,
    hold_fired: bool,
    quarantined: bool,
    pulse_cleanup: Option<Chord>,
    release_debt: bool,
    last_failure: Option<crate::display::TypedFailure>,
    error_until: Option<Instant>,
    effects: crate::device::Effects,
    held: BTreeSet<Address>,
    since: Option<Instant>,
    latched: bool,
    down: bool,
}

pub struct Switches<E: Emitter> {
    controls: Vec<Control>,
    emitter: E,
}

pub type TrustedDevices = BTreeSet<String>;
/// TapHoldChords decision window: a hold may fire only from a proof observed in [D, D + this).
pub const TAP_HOLD_DECISION: Duration = Duration::from_millis(10);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ControlFailure {
    pub device: String,
    pub control: String,
    pub code: crate::display::DiagnosticCode,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ControlPhase {
    Idle,
    Held,
    Latched,
    Pending,
    HoldFired,
    Error,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ControlSnapshot {
    pub device: String,
    pub id: String,
    pub phase: ControlPhase,
    pub pressed: bool,
    pub cleanup_pending: bool,
}

impl<E: Emitter> Switches<E> {
    pub fn control_observations(&self) -> Vec<(String, String, crate::display::TypedFailure)> {
        self.controls
            .iter()
            .filter_map(|control| {
                control
                    .last_failure
                    .clone()
                    .map(|failure| (control.device.clone(), control.name.clone(), failure))
            })
            .collect()
    }
    pub fn posting_observation(&self) -> crate::runtime::PostingObservation {
        let mut result = self.emitter.posting_observation();
        result.cleanup_pending = self
            .controls
            .iter()
            .any(|control| control.release_debt || control.pulse_cleanup.is_some());
        result
    }
    pub fn slow_work_blocked(&self) -> bool {
        self.output_down()
            || self
                .controls
                .iter()
                .any(|control| control.hold_chord.is_none() && !control.held.is_empty())
    }
    /// Only a current, accepted physical binding trigger may use this predicate.
    /// Other held members/controls and every output/cleanup obligation still block.
    pub fn slow_work_blocked_except_binding(&self, trigger: &Address) -> bool {
        if self.output_down() {
            return true;
        }
        let mut found = false;
        for control in &self.controls {
            if control.release_debt || control.pulse_cleanup.is_some() {
                return true;
            }
            if control.members.contains(trigger) {
                found = true;
                if control.chord.is_some()
                    || control.hold_chord.is_some()
                    || control.quarantined
                    || control.held.len() != 1
                    || !control.held.contains(trigger)
                {
                    return true;
                }
            } else if control.hold_chord.is_none() && !control.held.is_empty() {
                return true;
            }
        }
        !found
    }
    pub fn pending_deadline(&self, address: &Address) -> Option<Instant> {
        self.controls
            .iter()
            .find(|control| control.members.contains(address))
            .filter(|control| control.hold_chord.is_some() && !control.quarantined)
            .and_then(|control| control.since.zip(control.tap))
            .and_then(|(since, threshold)| since.checked_add(threshold))
    }

    pub fn input_active(&self) -> bool {
        self.controls.iter().any(|control| !control.held.is_empty()) || self.output_down()
    }
    pub fn snapshot(&self, now: Instant) -> Vec<ControlSnapshot> {
        self.controls
            .iter()
            .map(|control| {
                let pressed = !control.held.is_empty();
                let phase = if control.error_until.is_some_and(|until| now < until) {
                    ControlPhase::Error
                } else if control.quarantined {
                    ControlPhase::Idle
                } else if control.hold_chord.is_some() && pressed {
                    if control.hold_fired {
                        ControlPhase::HoldFired
                    } else {
                        ControlPhase::Pending
                    }
                } else if pressed {
                    ControlPhase::Held
                } else if control.latched {
                    ControlPhase::Latched
                } else {
                    ControlPhase::Idle
                };
                ControlSnapshot {
                    device: control.device.clone(),
                    id: control.name.clone(),
                    phase,
                    pressed,
                    cleanup_pending: control.pulse_cleanup.is_some() || control.release_debt,
                }
            })
            .collect()
    }
    /// Ambiguity suppresses new two-chord output, never a legacy mic key-up.
    pub fn quarantine_down(&mut self, address: &Address) {
        for control in &mut self.controls {
            if control.members.contains(address) {
                control.held.insert(address.clone());
                control.quarantined = true;
                control.since = None;
            }
        }
    }

    /// Ambiguity suppresses new two-chord output, never a legacy mic key-up.
    pub fn cancel_pending(&mut self, device: &str) {
        for control in &mut self.controls {
            if control.device == device && control.hold_chord.is_some() {
                control.quarantined = true;
                control.since = None;
                control.hold_fired = false;
            }
        }
    }

    /// TapHoldChords gesture pending: held, not quarantined, not fired, original start known.
    pub fn tap_hold_pending(&self, device: &str) -> bool {
        self.controls.iter().any(|c| {
            c.device == device
                && Self::tap_hold(c)
                && !c.quarantined
                && !c.hold_fired
                && c.since.is_some()
                && !c.held.is_empty()
        })
    }
    /// Final decision failure: quarantine pending TapHoldChords on this device (no output; release clears).
    pub fn cancel_tap_hold(&mut self, device: &str) -> bool {
        !self.expire_tap_hold(device, None).is_empty()
    }
    /// AIDEV-NOTE: per-control decision timeout. Quarantines ONLY pending TapHoldChords whose OWN original
    /// D + TAP_HOLD_DECISION has elapsed at `now` (all of them when `now` is None); other controls keep their start,
    /// membership and cue. Returns the expired controls' diagnostic ordinals for attribution.
    pub fn expire_tap_hold(&mut self, device: &str, now: Option<Instant>) -> Vec<u16> {
        let mut expired = Vec::new();
        for control in &mut self.controls {
            if control.device != device || !Self::tap_hold(control) || control.hold_fired {
                continue;
            }
            let Some(since) = control.since else {
                continue;
            };
            let due = now.is_none_or(|now| {
                control
                    .tap
                    .and_then(|t| since.checked_add(t + TAP_HOLD_DECISION))
                    .is_some_and(|end| now >= end)
            });
            if due {
                control.quarantined = true;
                control.since = None;
                expired.push(control.diagnostic_ordinal);
            }
        }
        expired
    }
    /// AIDEV-NOTE: hard-fault invalidation (review fix 1). Every HELD TapHoldChords on the device (pending or
    /// already fired) is quarantined until its physical release: no tap, no hold, no replay from a later
    /// completion/duplicate down. Pulse-up debt is untouched (advance keeps retrying it). Returns ordinals.
    pub fn invalidate_tap_hold(&mut self, device: &str) -> Vec<u16> {
        let mut hit = Vec::new();
        for control in &mut self.controls {
            if control.device == device && Self::tap_hold(control) && !control.held.is_empty() {
                control.quarantined = true;
                control.since = None;
                hit.push(control.diagnostic_ordinal);
            }
        }
        hit
    }
    /// Rearm ONLY idle TapHoldChords controls (legacy timed/ordinary quarantine semantics unchanged).
    pub fn rearm_tap_hold(&mut self, device: &str) {
        for control in &mut self.controls {
            if control.device == device
                && Self::tap_hold(control)
                && control.held.is_empty()
                && control.pulse_cleanup.is_none()
                && !control.release_debt
            {
                control.quarantined = false;
            }
        }
    }
    /// AIDEV-NOTE (review fix 3): capture-only history loss. Spares every FIRED, still-held TapHoldChords (its
    /// one-shot latch, held membership and blue cue survive until physical release or a genuine reset/hard fault)
    /// and, when `spare_pending` (caller verified fresh liveness), healthy PENDING ones. Every other timed control,
    /// including legacy Chord TapHold, keeps exact `reset_timed` semantics (pulse-up debt cleanup included).
    ///
    /// AIDEV-NOTE (final review): a CANCELLED still-held TapHoldChords (hard-fault invalidated or decision timed out:
    /// quarantined, held) is likewise never reset here: capture-only loss must not turn "held but cancelled" into
    /// "idle and rearmable" (a duplicate held down would replay). Its quarantine ends only at the last physical up.
    /// Genuine Reset/epoch cleanup (`reset_device`) keeps full-clear semantics; pulse-up debt keeps retrying in advance.
    pub fn reset_timed_capture_loss(&mut self, device: &str, spare_pending: bool) -> Result<()> {
        self.reset_controls(device, |c| {
            Self::timed(c) && !Self::capture_loss_spares(c, spare_pending)
        })
    }
    /// `cancel_pending` for a non-decisional capture miss: never touches a fired, still-held TapHoldChords; spares
    /// pending ones too when `spare_pending`. Legacy timed controls are cancelled exactly as before.
    pub fn cancel_pending_capture_miss(&mut self, device: &str, spare_pending: bool) {
        for control in &mut self.controls {
            if control.device == device
                && control.hold_chord.is_some()
                && !Self::fired_tap_hold(control)
                && !(spare_pending && Self::tap_hold(control))
            {
                control.quarantined = true;
                control.since = None;
                control.hold_fired = false;
            }
        }
    }
    fn fired_tap_hold(c: &Control) -> bool {
        Self::tap_hold(c) && c.hold_fired && !c.held.is_empty()
    }
    fn cancelled_held_tap_hold(c: &Control) -> bool {
        Self::tap_hold(c) && c.quarantined && !c.held.is_empty()
    }
    /// Held TapHoldChords whose gesture state capture-only loss must not reset: fired, cancelled (quarantined) or,
    /// with verified fresh liveness, healthy pending.
    fn capture_loss_spares(c: &Control, spare_pending: bool) -> bool {
        Self::fired_tap_hold(c)
            || Self::cancelled_held_tap_hold(c)
            || (spare_pending && Self::pending_tap_hold(c))
    }
    fn pending_tap_hold(c: &Control) -> bool {
        Self::tap_hold(c)
            && !c.quarantined
            && !c.hold_fired
            && c.since.is_some()
            && !c.held.is_empty()
    }
    /// Earliest original-start + threshold among pending TapHoldChords (the absolute decision time D).
    pub fn tap_hold_deadline(&self, device: &str) -> Option<Instant> {
        self.controls
            .iter()
            .filter(|c| {
                c.device == device
                    && Self::tap_hold(c)
                    && !c.quarantined
                    && !c.hold_fired
                    && !c.held.is_empty()
            })
            .filter_map(|c| {
                c.since
                    .zip(c.tap)
                    .and_then(|(since, t)| since.checked_add(t))
            })
            .min()
    }
    fn tap_hold(control: &Control) -> bool {
        control.hold_chord.is_some() && control.chord.is_some() && control.mode.is_none()
    }

    /// The turn controller calls this only after an exhausted clean fence.
    pub fn rearm_device(&mut self, device: &str) {
        for control in &mut self.controls {
            if control.device == device
                && control.held.is_empty()
                && control.pulse_cleanup.is_none()
                && !control.release_debt
            {
                control.quarantined = false;
            }
        }
    }
    /// Only the turn controller's clean/exhausted devices can authorize a hold.
    /// Cleanup and visual expiry are independent of gesture trust.
    pub fn advance(
        &mut self,
        now: Instant,
        trusted_devices: &TrustedDevices,
    ) -> Vec<ControlFailure> {
        self.advance_with(now, |device| {
            trusted_devices.contains(device).then_some(now)
        })
    }

    /// An actor's consumed lease authorizes only deadlines covered by its
    /// ORIGINAL empty-read observation, never a later main-thread receipt.
    pub fn advance_observed(
        &mut self,
        now: Instant,
        device: &str,
        observed_at: Instant,
    ) -> Vec<ControlFailure> {
        self.advance_with(now, |candidate| {
            (candidate == device && observed_at <= now).then_some(observed_at)
        })
    }

    pub fn next_hold_deadline(&self, device: &str) -> Option<Instant> {
        self.controls
            .iter()
            .filter(|control| {
                control.device == device
                    && control.hold_chord.is_some()
                    && !control.quarantined
                    && !control.hold_fired
                    && !control.held.is_empty()
            })
            .filter_map(|control| {
                control
                    .since
                    .zip(control.tap)
                    .and_then(|(since, threshold)| since.checked_add(threshold))
            })
            .min()
    }

    fn advance_with(
        &mut self,
        now: Instant,
        observed: impl Fn(&str) -> Option<Instant>,
    ) -> Vec<ControlFailure> {
        let mut failures = Vec::new();
        for control in &mut self.controls {
            let _diagnostic_scope = diag::scope(diag::Context {
                control: control.diagnostic_ordinal,
                ..Default::default()
            });
            if control.hold_chord.is_some() && control.since.is_some_and(|since| now < since) {
                control.quarantined = true;
                control.since = None;
            }
            if control.error_until.is_some_and(|until| now >= until) {
                control.error_until = None;
            }
            if control.release_debt {
                match Self::release_legacy(control, &mut self.emitter) {
                    Ok(()) => {
                        if control.held.is_empty() {
                            control.quarantined = false;
                        }
                    }
                    Err(_) => failures.push(ControlFailure {
                        device: control.device.clone(),
                        control: control.name.clone(),
                        code: crate::display::DiagnosticCode::CleanupPending,
                    }),
                }
                continue;
            }
            if let Some(chord) = control.pulse_cleanup.as_ref() {
                if self.emitter.emit(chord, false).is_ok() {
                    diag::current(Code::CleanupSuccess, 0, 0);
                    control.pulse_cleanup = None;
                    Self::recovered(control);
                } else {
                    diag::current(Code::CleanupPending, 0, 0);
                    failures.push(ControlFailure {
                        device: control.device.clone(),
                        control: control.name.clone(),
                        code: crate::display::DiagnosticCode::CleanupPending,
                    });
                }
                continue;
            }
            if control.hold_chord.is_none()
                || control.quarantined
                || control.hold_fired
                || control.held.is_empty()
                || observed(&control.device).is_none()
            {
                continue;
            }
            let tap_hold = Self::tap_hold(control);
            if control
                .since
                .zip(control.tap)
                .is_some_and(|(since, threshold)| {
                    observed(&control.device).is_some_and(|at| {
                        at >= since
                            && at.duration_since(since) >= threshold
                            // A late proof beyond the bounded decision window never authorizes.
                            && (!tap_hold || at.duration_since(since) < threshold + TAP_HOLD_DECISION)
                    })
                })
            {
                control.since = None;
                control.hold_fired = true;
                let chord = control.hold_chord.clone().expect("validated hold chord");
                if let Err(error) = Self::pulse(control, &mut self.emitter, &chord, now) {
                    failures.push(ControlFailure {
                        device: control.device.clone(),
                        control: control.name.clone(),
                        code: output_diagnostic(&error),
                    });
                }
            }
        }
        failures
    }

    pub fn next_deadline(&self) -> Option<Instant> {
        self.controls
            .iter()
            .flat_map(|control| {
                let hold = if control.hold_chord.is_some()
                    && !control.quarantined
                    && !control.held.is_empty()
                {
                    control
                        .since
                        .zip(control.tap)
                        .and_then(|(since, threshold)| since.checked_add(threshold))
                } else {
                    None
                };
                [hold, control.error_until].into_iter().flatten()
            })
            .min()
    }
    pub fn refresh_presentation(&mut self, devices: &[DeviceConfig]) {
        for control in &mut self.controls {
            if let Some(device) = devices.iter().find(|device| device.id == control.device)
                && let Some(key) = device.definition.keys.get(&control.name)
            {
                control.effects = key
                    .effects
                    .as_ref()
                    .and_then(|name| device.definition.effects.get(name))
                    .cloned()
                    .unwrap_or_default();
            }
        }
    }
    pub fn new(devices: &[DeviceConfig], emitter: E) -> Result<Self> {
        let mut controls = Vec::new();
        for device in devices {
            for (ordinal, (name, key)) in device.definition.keys.iter().enumerate() {
                let action = key
                    .action
                    .as_ref()
                    .map(|name| &device.definition.actions[name]);
                let hold_grace = match action {
                    Some(Action::Chord {
                        mode: Mode::Hold,
                        hold_grace_ms: Some(ms),
                        ..
                    }) => Some(Duration::from_millis(*ms)),
                    _ => None,
                };
                let (chord, mode, tap, hold_chord) = match action {
                    Some(Action::Chord {
                        keys, mode, tap_ms, ..
                    }) => (
                        Some(Chord::parse(keys)?),
                        Some(*mode),
                        tap_ms.map(Duration::from_millis),
                        None,
                    ),
                    Some(Action::TapHoldChords {
                        tap_keys,
                        hold_keys,
                        hold_ms,
                    }) => (
                        Some(Chord::parse(tap_keys)?),
                        None,
                        Some(Duration::from_millis(*hold_ms)),
                        Some(Chord::parse(hold_keys)?),
                    ),
                    None => (None, None, None, None),
                };
                controls.push(Control {
                    device: device.id.clone(),
                    name: name.clone(),
                    diagnostic_ordinal: u16::try_from(ordinal + 1).unwrap_or(0),
                    members: key.members.clone(),
                    chord,
                    mode,
                    tap,
                    hold_chord,
                    hold_grace,
                    hold_fired: false,
                    quarantined: false,
                    pulse_cleanup: None,
                    release_debt: false,
                    last_failure: None,
                    error_until: None,
                    effects: key
                        .effects
                        .as_ref()
                        .map(|name| device.definition.effects[name].clone())
                        .unwrap_or_default(),
                    held: BTreeSet::new(),
                    since: None,
                    latched: false,
                    down: false,
                });
            }
        }
        Ok(Self { controls, emitter })
    }

    /// Duplicate press/release reports and overlapping members are idempotent.
    pub fn event(&mut self, address: &Address, pressed: bool, now: Instant) -> Result<()> {
        self.event_at(address, pressed, Some(now), now)
    }
    /// AIDEV-NOTE: `receipt` is the edge's ORIGINAL host receipt (gesture clock); `now` is the decision/
    /// posting clock. TapHoldChords start at the first member's original down and classify the last member's
    /// release from its original up. A missing/future receipt for a timed edge fails closed (quarantine).
    pub fn event_at(
        &mut self,
        address: &Address,
        pressed: bool,
        receipt: Option<Instant>,
        now: Instant,
    ) -> Result<()> {
        let result = self.event_inner(address, pressed, receipt, now);
        if let Err(error) = &result {
            for control in &mut self.controls {
                if control.members.contains(address) {
                    Self::failed(control, error, now);
                }
            }
        }
        result
    }
    fn event_inner(
        &mut self,
        address: &Address,
        pressed: bool,
        receipt: Option<Instant>,
        now: Instant,
    ) -> Result<()> {
        for control in &mut self.controls {
            if !control.members.contains(address) {
                continue;
            }
            let was_held = !control.held.is_empty();
            if pressed {
                control.held.insert(address.clone());
            } else {
                control.held.remove(address);
            }
            let held = !control.held.is_empty();
            if was_held == held {
                return Ok(());
            }
            if control.hold_chord.is_some() {
                // Gesture clock: original receipt; unknown/future provenance never classifies.
                let at = receipt.filter(|at| *at <= now);
                if held {
                    if !control.quarantined && control.pulse_cleanup.is_none() {
                        match at {
                            Some(at) => {
                                control.since = Some(at);
                                control.hold_fired = false;
                            }
                            None => {
                                control.quarantined = true;
                                control.since = None;
                            }
                        }
                    }
                } else {
                    let since = control.since.take();
                    let short = !control.quarantined
                        && !control.hold_fired
                        && since.zip(at).is_some_and(|(since, at)| {
                            at >= since
                                && at.duration_since(since) < control.tap.expect("validated timing")
                        });
                    if since.is_some() && !short && !control.hold_fired {
                        // AIDEV-NOTE: processing time cannot classify a queued
                        // threshold-crossing release. Require a fresh clean fence.
                        control.quarantined = true;
                    }
                    control.hold_fired = false;
                    if short {
                        let chord = control.chord.clone().expect("validated tap chord");
                        return Self::pulse(control, &mut self.emitter, &chord, now);
                    }
                }
                return Ok(());
            }
            let Some(chord) = control.chord.clone() else {
                // AIDEV-NOTE: a chordless (binding-only) control owns no output; its
                // quarantine clears on the LAST member's physical release only.
                if !held && !control.release_debt && control.pulse_cleanup.is_none() {
                    control.quarantined = false;
                }
                return Ok(());
            };
            if control.quarantined {
                if !held {
                    control.since = None;
                    control.latched = false;
                    if control.release_debt {
                        Self::release_legacy(control, &mut self.emitter)?;
                    }
                    control.quarantined = false;
                }
                return Ok(());
            }
            if held {
                control.since = Some(now);
                if control.down {
                    Self::release_legacy(control, &mut self.emitter)?;
                }
                if let Err(error) = self.emitter.emit(&chord, true) {
                    // AIDEV-NOTE: failed activation consumes the physical gesture.
                    // Membership outlives cleanup, including proven no-output denial.
                    control.since = None;
                    control.down = !proven_no_output(&error);
                    control.release_debt = control.down;
                    control.quarantined = true;
                    control.latched = false;
                    return Err(error);
                }
                control.down = true;
                Self::recovered(control);
                if control.mode == Some(Mode::Toggle) {
                    Self::release_legacy(control, &mut self.emitter)?;
                    control.latched = !control.latched;
                }
            } else {
                if control.down {
                    Self::release_legacy(control, &mut self.emitter)?;
                }
                match control.mode {
                    Some(Mode::TapHold) => {
                        let short = control.since.take().is_some_and(|since| {
                            now.saturating_duration_since(since)
                                < control.tap.expect("validated threshold")
                        });
                        control.latched = short && !control.latched;
                    }
                    Some(Mode::Hold) => control.latched = false,
                    _ => {}
                }
            }
            return Ok(());
        }
        Ok(())
    }

    pub fn treatments(&self) -> BTreeMap<Address, Treatment> {
        let mut result = BTreeMap::new();
        for control in &self.controls {
            let treatment = if control.error_until.is_some() {
                control.effects.error.map(|effect| effect.treatment)
            } else if control.hold_chord.is_some()
                && !control.held.is_empty()
                && !control.quarantined
            {
                if control.hold_fired {
                    control.effects.hold_fired
                } else {
                    control.effects.pending
                }
            } else {
                control.effects.for_press(
                    !control.held.is_empty() && !control.quarantined,
                    control.latched,
                )
            };
            if let Some(treatment) = treatment {
                for member in &control.members {
                    result.insert(member.clone(), treatment);
                }
            }
        }
        result
    }

    pub fn held_for(&self, address: &Address) -> bool {
        self.controls
            .iter()
            .find(|control| control.members.contains(address))
            .is_some_and(|control| !control.held.is_empty())
    }

    pub fn output_down(&self) -> bool {
        self.controls
            .iter()
            .any(|control| control.down || control.pulse_cleanup.is_some())
    }

    fn release_legacy(control: &mut Control, emitter: &mut E) -> Result<()> {
        control.release_debt = true;
        let chord = control.chord.as_ref().expect("owned legacy chord");
        match emitter.emit(chord, false) {
            Ok(()) => {
                diag::current(Code::CleanupSuccess, 0, 0);
                control.down = false;
                control.release_debt = false;
                Self::recovered(control);
                Ok(())
            }
            Err(error) => {
                diag::current(Code::CleanupPending, 0, 0);
                control.quarantined = true;
                control.since = None;
                Err(error)
            }
        }
    }

    fn pulse(control: &mut Control, emitter: &mut E, chord: &Chord, now: Instant) -> Result<()> {
        control.pulse_cleanup = Some(chord.clone());
        let result = match emitter.pulse_down(chord) {
            Ok(()) => emitter.emit(chord, false),
            Err(error) => {
                if proven_no_output(&error) {
                    control.pulse_cleanup = None;
                }
                Err(error)
            }
        };
        match result {
            Ok(()) => {
                control.pulse_cleanup = None;
                Self::recovered(control);
                Ok(())
            }
            Err(error) => {
                Self::failed(control, &error, now);
                control.quarantined = true;
                control.since = None;
                control.error_until = control
                    .effects
                    .error
                    .and_then(|effect| now.checked_add(Duration::from_millis(effect.duration_ms)));
                Err(error)
            }
        }
    }

    fn failed(control: &mut Control, error: &anyhow::Error, at: Instant) {
        let code = output_diagnostic(error);
        control.last_failure = Some(crate::display::TypedFailure {
            code,
            at,
            active: true,
            recovery: if code == crate::display::DiagnosticCode::PostingDenied {
                crate::display::Recovery::GrantPostingPermission
            } else {
                crate::display::Recovery::RetryCleanup
            },
        });
    }
    fn recovered(control: &mut Control) {
        if let Some(failure) = &mut control.last_failure {
            failure.active = false;
        }
    }

    /// Layer changes, disconnects and orderly shutdown all release held output.
    /// Failed releases remain marked down so the next reset/drop can retry.
    pub fn reset_device(&mut self, device: &str) -> Result<()> {
        self.reset_controls(device, |_| true)
    }
    /// AIDEV-NOTE: soft-gap preservation scope. A control is protectable only while it
    /// is an opted-in Chord Hold that currently OWNS output (down), has held members, no
    /// quarantine, no release/pulse debt and no ACTIVE failure. Returns each such control's
    /// grace so the controller can keep a per-control deadline (never per device).
    pub fn protectable_holds(&self, device: &str) -> Vec<(String, Duration)> {
        self.controls
            .iter()
            .filter(|c| {
                c.device == device
                    && c.mode == Some(Mode::Hold)
                    && c.down
                    && !c.held.is_empty()
                    && !c.quarantined
                    && !c.release_debt
                    && c.pulse_cleanup.is_none()
                    && !c.last_failure.as_ref().is_some_and(|f| f.active)
            })
            .filter_map(|c| c.hold_grace.map(|g| (c.name.clone(), g)))
            .collect()
    }
    /// Diagnostic only: whether the named control currently owns posted output.
    pub fn output_down_for(&self, device: &str, name: &str) -> bool {
        self.controls
            .iter()
            .any(|c| c.device == device && c.name == name && c.down)
    }
    /// Diagnostic only: the configured opt-in grace of the named control.
    pub fn hold_grace(&self, device: &str, name: &str) -> Option<Duration> {
        self.controls
            .iter()
            .find(|c| c.device == device && c.name == name)
            .and_then(|c| c.hold_grace)
    }
    /// Whether the named control is still protectable (live membership, owned output).
    pub fn hold_protectable(&self, device: &str, name: &str) -> bool {
        self.protectable_holds(device)
            .iter()
            .any(|(n, _)| n == name)
    }
    /// Uncertainty cleanup for everything EXCEPT the named protected controls, with the
    /// exact `release_ownership` semantics (output release + debt retry, held members kept
    /// quarantined until physical release). Protected controls keep membership/red.
    pub fn release_ownership_except(
        &mut self,
        device: &str,
        keep: &BTreeSet<String>,
    ) -> Result<()> {
        self.release_matching(device, |c| !keep.contains(&c.name))
    }
    /// Soft-boundary cleanup for everything EXCEPT the named protected controls, with
    /// exactly today's `reset_device` (Reset) semantics for those controls.
    pub fn reset_device_except(&mut self, device: &str, keep: &BTreeSet<String>) -> Result<()> {
        self.reset_controls(device, |c| !keep.contains(&c.name))
    }
    /// Expiry/hard cleanup of exactly one protected control (`release_ownership` semantics).
    pub fn release_ownership_of(&mut self, device: &str, name: &str) -> Result<()> {
        self.release_matching(device, |c| c.name == name)
    }
    fn release_matching(&mut self, device: &str, scope: impl Fn(&Control) -> bool) -> Result<()> {
        let held: Vec<(usize, BTreeSet<Address>)> = self
            .controls
            .iter()
            .enumerate()
            .filter(|(_, c)| c.device == device && scope(c) && !c.held.is_empty())
            .map(|(i, c)| (i, c.held.clone()))
            .collect();
        let result = self.reset_controls(device, scope);
        for (i, members) in held {
            let c = &mut self.controls[i];
            c.held = members;
            c.quarantined = true;
        }
        result
    }
    /// Controller-only ownership-watchdog cleanup: identical owned-output release
    /// and debt semantics as `reset_device`, but members still known physically
    /// held stay held+quarantined, so a duplicate down cannot reassert or navigate
    /// before the last member's physical release.
    pub fn release_ownership(&mut self, device: &str) -> Result<()> {
        self.release_matching(device, |_| true)
    }
    /// Capture-starvation cleanup: identical per-control reset semantics, but only
    /// for controls whose decisions depend on precision timing (TapHoldChords and
    /// legacy Chord TapHold). Ordinary Hold/Toggle/binding state is untouched.
    pub fn reset_timed(&mut self, device: &str) -> Result<()> {
        self.reset_controls(device, Self::timed)
    }
    fn timed(control: &Control) -> bool {
        control.hold_chord.is_some() || control.mode == Some(Mode::TapHold)
    }
    fn reset_controls(&mut self, device: &str, scope: impl Fn(&Control) -> bool) -> Result<()> {
        let mut failure = None;
        for control in &mut self.controls {
            if control.device != device || !scope(control) {
                continue;
            }
            // Reset cleanup has a known control, never a current physical edge.
            let _diagnostic_scope = diag::scope(diag::Context {
                control: control.diagnostic_ordinal,
                ..Default::default()
            });
            if let Some(chord) = control.pulse_cleanup.as_ref() {
                match self.emitter.emit(chord, false) {
                    Ok(()) => {
                        diag::current(Code::CleanupSuccess, 0, 0);
                        control.pulse_cleanup = None;
                        Self::recovered(control);
                    }
                    Err(error) => {
                        diag::current(Code::CleanupPending, 0, 0);
                        failure = Some(error);
                    }
                }
            }
            if control.down
                && let Some(chord) = &control.chord
            {
                match self.emitter.emit(chord, false) {
                    Ok(()) => {
                        diag::current(Code::CleanupSuccess, 0, 0);
                        control.down = false;
                        control.release_debt = false;
                        Self::recovered(control);
                    }
                    Err(error) => {
                        diag::current(Code::CleanupPending, 0, 0);
                        control.release_debt = true;
                        Self::failed(control, &error, Instant::now());
                        failure = Some(
                            error.context(format!("release {}.{}", control.device, control.name)),
                        );
                    }
                }
            }
            control.held.clear();
            control.since = None;
            control.latched = false;
            control.hold_fired = false;
            control.quarantined = control.release_debt || control.pulse_cleanup.is_some();
            control.error_until = None;
        }
        match failure {
            Some(error) => Err(error),
            None => Ok(()),
        }
    }
}

impl<E: Emitter> Drop for Switches<E> {
    fn drop(&mut self) {
        let devices: BTreeSet<_> = self.controls.iter().map(|c| c.device.clone()).collect();
        for device in devices {
            let _ = self.reset_device(&device);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{cell::RefCell, rc::Rc};
    #[test]
    fn diagnostics_d2_reset_held_output_has_fresh_control_scope_and_exact_cleanup_outcomes() {
        reset_diagnostic_outcomes(false);
    }
    #[test]
    fn diagnostics_d2_reset_pending_pulse_has_fresh_control_scope_and_exact_cleanup_outcomes() {
        reset_diagnostic_outcomes(true);
    }
    fn reset_diagnostic_outcomes(pulse: bool) {
        use crate::input_diagnostics::{Capture, Code, Context};
        use std::cell::Cell;
        struct Poster {
            fail_up: Rc<Cell<bool>>,
            calls: Rc<RefCell<Vec<bool>>>,
        }
        impl KeyPoster for Poster {
            fn post(&mut self, _: &Chord, down: bool) -> Result<()> {
                self.calls.borrow_mut().push(down);
                if !down && self.fail_up.get() {
                    anyhow::bail!("isolated reset failure");
                }
                Ok(())
            }
        }
        for nested in [false, true] {
            let capture = Capture::start();
            let action = if pulse {
                "kind='tap-hold-chords'\ntap_keys=['ctrl','opt','d']\nhold_keys=['shift','enter']\nhold_ms=300"
            } else {
                "kind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'"
            };
            let config = DeviceConfig { id:"pad".into(), path:"unused-reset-fixture.toml".into(), definition:toml::from_str(&format!(
                "adapter='test'\n[keys.a-binding]\nmembers=['pad:15']\nbinding='key1'\n[keys.mic]\nmembers=['pad:16']\naction='mic'\n[actions.mic]\n{action}"
            )).unwrap() };
            config.validate(&["key1".into()]).unwrap();
            let fail_up = Rc::new(Cell::new(false));
            let calls = Rc::new(RefCell::new(vec![]));
            let mut engine = Switches::new(
                &[config],
                SystemEmitter::with_poster(Poster {
                    fail_up: fail_up.clone(),
                    calls: calls.clone(),
                }),
            )
            .unwrap();
            let now = Instant::now();
            engine.event(&address(16), true, now).unwrap();
            fail_up.set(true);
            if pulse {
                assert!(
                    engine
                        .event(&address(16), false, now + Duration::from_millis(1))
                        .is_err()
                );
            }
            let initial_attempts = if pulse { vec![true, false] } else { vec![true] };
            assert_eq!(*calls.borrow(), initial_attempts);
            assert!(engine.output_down());
            capture.records();
            let unrelated = Context {
                epoch: Some(crate::display::TransportEpoch {
                    actor: 91,
                    connection: 92,
                    selector: 93,
                }),
                frontier: Some(777),
                control: 99,
                slot: 18,
            };
            let _outer = nested.then(|| diag::scope(unrelated));
            assert!(engine.reset_device("pad").is_err());
            assert_eq!(
                calls.borrow().len(),
                initial_attempts.len() + 1,
                "reset makes exactly one existing release attempt"
            );
            assert!(engine.output_down());
            assert!(engine.posting_observation().cleanup_pending);
            assert!(
                !engine.held_for(&address(16)),
                "reset still clears physical membership after failed cleanup"
            );
            let failed = capture.records();
            fail_up.set(false);
            engine.reset_device("pad").unwrap();
            assert_eq!(
                calls.borrow().len(),
                initial_attempts.len() + 2,
                "recovery makes exactly one existing release retry"
            );
            assert!(!engine.output_down());
            assert!(!engine.posting_observation().cleanup_pending);
            let recovered = capture.records();
            let expected = Context {
                control: 2,
                ..Default::default()
            };
            for (records, outcome, result) in [
                (&failed, Code::CleanupPending, Code::PosterUnknown),
                (&recovered, Code::CleanupSuccess, Code::PosterSuccess),
            ] {
                assert_eq!(
                    records
                        .iter()
                        .filter(|r| r.code == Code::PosterInvoked)
                        .count(),
                    1
                );
                assert!(records.iter().any(|r| r.code == result));
                assert!(
                    records.iter().all(|r| r.context == expected),
                    "reset cannot inherit outer/physical origin: {records:?}"
                );
                assert_eq!(
                    records.iter().filter(|r| r.code == outcome).count(),
                    1,
                    "actual reset outcome must be tagged: {records:?}"
                );
            }
            engine.reset_device("pad").unwrap();
            assert_eq!(
                calls.borrow().len(),
                initial_attempts.len() + 2,
                "clean reset cannot add a release/replay"
            );
            let mut expected_attempts = initial_attempts.clone();
            expected_attempts.extend([false, false]);
            assert_eq!(
                *calls.borrow(),
                expected_attempts,
                "reset/recovery preserve the exact release sequence"
            );
            assert!(capture.records().is_empty());
            diag::current(Code::ActorKey, 0, 0);
            assert_eq!(
                capture.records()[0].context,
                if nested {
                    unrelated
                } else {
                    Context::default()
                },
                "reset restores the caller scope"
            );
        }
    }
    #[test]
    fn diagnostics_actual_poster_and_blocked_writer_do_not_change_output() {
        use crate::input_diagnostics::{Capture, Code};
        struct Poster(Rc<RefCell<Vec<bool>>>);
        impl KeyPoster for Poster {
            fn post(&mut self, _: &Chord, down: bool) -> Result<()> {
                self.0.borrow_mut().push(down);
                Ok(())
            }
        }
        let capture = Capture::start();
        let calls = Rc::new(RefCell::new(vec![]));
        let mut emitter = SystemEmitter::with_poster(Poster(calls.clone()));
        let chord = Chord::parse(&["ctrl".into(), "opt".into(), "d".into()]).unwrap();
        emitter.emit(&chord, true).unwrap();
        emitter.emit(&chord, false).unwrap();
        let records = capture.records();
        assert_eq!(
            records
                .iter()
                .filter(|r| r.code == Code::PosterInvoked)
                .count(),
            2
        );
        assert_eq!(
            records
                .iter()
                .filter(|r| r.code == Code::PosterSuccess)
                .count(),
            2
        );
        capture.with_blocked_writer(|| {
            emitter.emit(&chord, true).unwrap();
            emitter.emit(&chord, false).unwrap();
        });
        assert_eq!(*calls.borrow(), [true, false, true, false]);
        assert_eq!(capture.dropped(), 4);
    }
    #[test]
    fn diagnostics_actual_poster_failure_tags_do_not_copy_error_or_chord_text() {
        use crate::input_diagnostics::{Capture, Code};
        struct Poster(Code);
        impl KeyPoster for Poster {
            fn post(&mut self, _: &Chord, _: bool) -> Result<()> {
                Err(match self.0 {
                    Code::PosterDenied => crate::chord::PostingError::PermissionDenied.into(),
                    Code::PosterCreationFailed => crate::chord::PostingError::EventCreation.into(),
                    _ => anyhow::anyhow!("private-posting-error"),
                })
            }
        }
        for code in [
            Code::PosterDenied,
            Code::PosterCreationFailed,
            Code::PosterUnknown,
        ] {
            let capture = Capture::start();
            let mut emitter = SystemEmitter::with_poster(Poster(code));
            assert!(
                emitter
                    .emit(&Chord::parse(&["enter".into()]).unwrap(), true)
                    .is_err()
            );
            let records = capture.records();
            assert!(records.iter().any(|r| r.code == code));
            assert!(!format!("{records:?}").contains("private-posting-error"));
        }
    }
    struct Fake(Rc<RefCell<Vec<bool>>>);
    impl Emitter for Fake {
        fn emit(&mut self, _: &Chord, down: bool) -> Result<()> {
            self.0.borrow_mut().push(down);
            Ok(())
        }
    }
    fn address(id: u8) -> Address {
        format!("pad:{id}").try_into().unwrap()
    }
    fn tap_hold_setup() -> (Switches<Fake>, Rc<RefCell<Vec<bool>>>) {
        let definition = toml::from_str("adapter='test'\n[keys.send]\nmembers=['pad:18']\naction='send'\n[actions.send]\nkind='tap-hold-chords'\ntap_keys=['enter']\nhold_keys=['cmd','enter']\nhold_ms=300").unwrap();
        let device = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition,
        };
        let calls = Rc::new(RefCell::new(Vec::new()));
        (
            Switches::new(&[device], Fake(calls.clone())).unwrap(),
            calls,
        )
    }
    // enter-timing-forward: the gesture clock is the ORIGINAL receipt; the decision clock is `now`.
    #[test]
    fn tap_hold_original_receipts_classify_and_fail_closed() {
        let ms = Duration::from_millis;
        let t0 = Instant::now();
        // Fresh pre-D up processed after D: tap from original receipts.
        let (mut sw, calls) = tap_hold_setup();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        sw.event_at(&address(18), false, Some(t0 + ms(299)), t0 + ms(320))
            .unwrap();
        assert_eq!(
            *calls.borrow(),
            [true, false],
            "299ms original gesture is a tap even processed at 320"
        );
        // Up exactly at D: never a tap, never a retroactive hold.
        let (mut sw, calls) = tap_hold_setup();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        sw.event_at(&address(18), false, Some(t0 + ms(300)), t0 + ms(301))
            .unwrap();
        assert!(calls.borrow().is_empty());
        // Backward up receipt (before the original down): fail closed, never a tap.
        let (mut sw, calls) = tap_hold_setup();
        sw.event_at(&address(18), true, Some(t0 + ms(10)), t0 + ms(10))
            .unwrap();
        sw.event_at(&address(18), false, Some(t0 + ms(5)), t0 + ms(20))
            .unwrap();
        assert!(calls.borrow().is_empty(), "backward up never classifies");
        // Missing up receipt: fail closed.
        let (mut sw, calls) = tap_hold_setup();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        sw.event_at(&address(18), false, None, t0 + ms(100))
            .unwrap();
        assert!(calls.borrow().is_empty());
        // Future up receipt: fail closed.
        let (mut sw, calls) = tap_hold_setup();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        sw.event_at(&address(18), false, Some(t0 + ms(150)), t0 + ms(100))
            .unwrap();
        assert!(calls.borrow().is_empty());
        // Missing or future down receipt: quarantined, no pending deadline, release posts nothing, then rearm.
        for down in [None, Some(t0 + ms(5))] {
            let (mut sw, calls) = tap_hold_setup();
            sw.event_at(&address(18), true, down, t0).unwrap();
            assert!(sw.tap_hold_deadline("pad").is_none() && !sw.tap_hold_pending("pad"));
            sw.event_at(&address(18), false, Some(t0 + ms(50)), t0 + ms(50))
                .unwrap();
            assert!(calls.borrow().is_empty());
            sw.rearm_tap_hold("pad");
            sw.event_at(&address(18), true, Some(t0 + ms(60)), t0 + ms(60))
                .unwrap();
            sw.event_at(&address(18), false, Some(t0 + ms(90)), t0 + ms(90))
                .unwrap();
            assert_eq!(*calls.borrow(), [true, false]);
        }
    }
    #[test]
    fn tap_hold_proof_window_is_bounded_and_one_shot() {
        let ms = Duration::from_millis;
        let t0 = Instant::now();
        let (mut sw, calls) = tap_hold_setup();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        assert_eq!(sw.tap_hold_deadline("pad"), Some(t0 + ms(300)));
        // Proof before D never fires.
        sw.advance_observed(t0 + ms(300), "pad", t0 + ms(299));
        assert!(calls.borrow().is_empty());
        // Late proof at/after D+10 never authorizes.
        sw.advance_observed(t0 + ms(311), "pad", t0 + ms(310));
        assert!(calls.borrow().is_empty());
        // Proof inside [D, D+10) fires once; a repeated proof and the release add nothing.
        sw.advance_observed(t0 + ms(306), "pad", t0 + ms(305));
        sw.advance_observed(t0 + ms(307), "pad", t0 + ms(306));
        sw.event_at(&address(18), false, Some(t0 + ms(900)), t0 + ms(900))
            .unwrap();
        assert_eq!(*calls.borrow(), [true, false]);
        // cancel_tap_hold: no output, idle afterwards.
        let (mut sw, calls) = tap_hold_setup();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        assert!(sw.cancel_tap_hold("pad"));
        sw.advance_observed(t0 + ms(305), "pad", t0 + ms(304));
        sw.event_at(&address(18), false, Some(t0 + ms(400)), t0 + ms(400))
            .unwrap();
        assert!(calls.borrow().is_empty());
        assert!(sw.treatments().is_empty());
    }
    // Review fix 3, unit level: a capture miss (non-decisional cancel) and capture-history reset after the hold
    // fired keep its one-shot latch, held membership and blue cue; a duplicate held down posts nothing; release
    // posts nothing; the next fresh press works. Legacy Chord TapHold is still cancelled/reset as before.
    #[test]
    fn tap_hold_fired_one_shot_survives_capture_miss_and_history_reset() {
        let ms = Duration::from_millis;
        for (path, spare) in [
            ("miss", false),
            ("miss", true),
            ("reset", false),
            ("reset", true),
        ] {
            let (mut sw, calls) = tap_hold_setup();
            let t0 = Instant::now();
            sw.event_at(&address(18), true, Some(t0), t0).unwrap();
            sw.advance_observed(t0 + ms(301), "pad", t0 + ms(300));
            assert_eq!(*calls.borrow(), [true, false], "{path}/{spare}: fired once");
            if path == "miss" {
                sw.cancel_pending_capture_miss("pad", spare);
            } else {
                sw.reset_timed_capture_loss("pad", spare).unwrap();
            }
            assert!(sw.held_for(&address(18)), "{path}/{spare}: membership kept");
            assert!(
                sw.snapshot(t0 + ms(360))
                    .iter()
                    .any(|c| c.phase == ControlPhase::HoldFired),
                "{path}/{spare}: blue kept"
            );
            sw.event_at(&address(18), true, Some(t0 + ms(370)), t0 + ms(370))
                .unwrap();
            sw.advance_observed(t0 + ms(700), "pad", t0 + ms(699));
            sw.event_at(&address(18), false, Some(t0 + ms(800)), t0 + ms(800))
                .unwrap();
            assert_eq!(
                calls.borrow().len(),
                2,
                "{path}/{spare}: one pulse, no release tap: {:?}",
                calls.borrow()
            );
            sw.event_at(&address(18), true, Some(t0 + ms(900)), t0 + ms(900))
                .unwrap();
            sw.event_at(&address(18), false, Some(t0 + ms(950)), t0 + ms(950))
                .unwrap();
            assert_eq!(calls.borrow().len(), 4, "{path}/{spare}: fresh press taps");
        }
        // Contrast: a genuine hard fault (invalidate_tap_hold) DOES clear a fired, held control's cue and keeps it
        // quarantined until physical release; still exactly one pulse.
        let (mut sw, calls) = tap_hold_setup();
        let t0 = Instant::now();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        sw.advance_observed(t0 + ms(301), "pad", t0 + ms(300));
        assert_eq!(sw.invalidate_tap_hold("pad").len(), 1);
        assert!(
            sw.snapshot(t0 + ms(310))
                .iter()
                .all(|c| c.phase == ControlPhase::Idle),
            "hard fault clears blue"
        );
        sw.event_at(&address(18), false, Some(t0 + ms(400)), t0 + ms(400))
            .unwrap();
        assert_eq!(calls.borrow().len(), 2);
        // Legacy Chord TapHold keeps exact capture-loss cleanup.
        let (mut legacy, _) = setup("tap-hold");
        let t0 = Instant::now();
        legacy.event(&address(16), true, t0).unwrap();
        legacy.reset_timed_capture_loss("pad", true).unwrap();
        assert!(
            !legacy.held_for(&address(16)),
            "legacy timed reset unchanged"
        );
    }
    // Final-review blocker: capture-only history loss must not turn a held-but-CANCELLED TapHoldChords (hard-fault
    // invalidated, decision-timed-out, or fired then invalidated) into idle/rearmable. Membership and quarantine
    // survive until the LAST physical release; a duplicate held down, a late proof and the up emit nothing; the
    // next genuine press works. Genuine shared reset (`reset_device`) keeps its distinct full-clear semantics.
    #[test]
    fn tap_hold_cancelled_held_survives_capture_history_reset_until_physical_release() {
        let ms = Duration::from_millis;
        let pressed_idle = |sw: &Switches<Fake>, at| {
            sw.snapshot(at)
                .iter()
                .any(|c| c.pressed && c.phase == ControlPhase::Idle)
        };
        for (cause, spare) in [
            ("hard-pending", false),
            ("hard-pending", true),
            ("timeout", false),
            ("timeout", true),
            ("fired-then-hard", false),
            ("fired-then-hard", true),
        ] {
            let label = format!("{cause}/{spare}");
            let (mut sw, calls) = tap_hold_setup();
            let t0 = Instant::now();
            sw.event_at(&address(18), true, Some(t0), t0).unwrap();
            match cause {
                "hard-pending" => assert_eq!(sw.invalidate_tap_hold("pad").len(), 1),
                "timeout" => assert_eq!(sw.expire_tap_hold("pad", Some(t0 + ms(310))).len(), 1),
                _ => {
                    sw.advance_observed(t0 + ms(301), "pad", t0 + ms(300));
                    assert_eq!(sw.invalidate_tap_hold("pad").len(), 1);
                }
            }
            let fired = calls.borrow().len();
            sw.reset_timed_capture_loss("pad", spare).unwrap();
            sw.cancel_pending_capture_miss("pad", spare);
            assert!(
                sw.held_for(&address(18)),
                "{label}: physical membership kept"
            );
            assert!(
                pressed_idle(&sw, t0 + ms(320)),
                "{label}: still held + quarantined (no white/blue)"
            );
            sw.rearm_tap_hold("pad");
            assert!(
                pressed_idle(&sw, t0 + ms(320)),
                "{label}: idle-only rearm cannot revive it"
            );
            // Duplicate held down, a short window, a late "covering" proof: nothing.
            sw.event_at(&address(18), true, Some(t0 + ms(330)), t0 + ms(330))
                .unwrap();
            sw.advance_observed(t0 + ms(640), "pad", t0 + ms(635));
            sw.event_at(&address(18), true, Some(t0 + ms(650)), t0 + ms(650))
                .unwrap();
            assert_eq!(
                calls.borrow().len(),
                fired,
                "{label}: no replay while held: {:?}",
                calls.borrow()
            );
            sw.event_at(&address(18), false, Some(t0 + ms(660)), t0 + ms(660))
                .unwrap();
            assert_eq!(
                calls.borrow().len(),
                fired,
                "{label}: physical up emits nothing"
            );
            assert!(
                !sw.held_for(&address(18)),
                "{label}: physical release clears membership"
            );
            // Not permanently quarantined: the controller's idle rearm frees it, and a fresh tap/hold works.
            sw.rearm_tap_hold("pad");
            sw.event_at(&address(18), true, Some(t0 + ms(700)), t0 + ms(700))
                .unwrap();
            sw.event_at(&address(18), false, Some(t0 + ms(750)), t0 + ms(750))
                .unwrap();
            assert_eq!(calls.borrow().len(), fired + 2, "{label}: fresh tap");
            sw.event_at(&address(18), true, Some(t0 + ms(800)), t0 + ms(800))
                .unwrap();
            sw.advance_observed(t0 + ms(1101), "pad", t0 + ms(1100));
            sw.event_at(&address(18), false, Some(t0 + ms(1200)), t0 + ms(1200))
                .unwrap();
            assert_eq!(calls.borrow().len(), fired + 4, "{label}: fresh hold");
        }
        // Partial member release: a two-member TapHoldChords keeps the cancelled gesture until the LAST up.
        let definition = toml::from_str("adapter='test'\n[keys.send]\nmembers=['pad:16','pad:17']\naction='send'\n[actions.send]\nkind='tap-hold-chords'\ntap_keys=['enter']\nhold_keys=['cmd','enter']\nhold_ms=300").unwrap();
        let device = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition,
        };
        let calls = Rc::new(RefCell::new(Vec::new()));
        let mut sw = Switches::new(&[device], Fake(calls.clone())).unwrap();
        let t0 = Instant::now();
        sw.event_at(&address(16), true, Some(t0), t0).unwrap();
        sw.event_at(&address(17), true, Some(t0 + ms(5)), t0 + ms(5))
            .unwrap();
        sw.invalidate_tap_hold("pad");
        sw.event_at(&address(16), false, Some(t0 + ms(20)), t0 + ms(20))
            .unwrap();
        sw.reset_timed_capture_loss("pad", true).unwrap();
        sw.cancel_pending_capture_miss("pad", true);
        assert!(sw.held_for(&address(17)), "remaining member still held");
        sw.event_at(&address(16), true, Some(t0 + ms(40)), t0 + ms(40))
            .unwrap();
        sw.event_at(&address(16), false, Some(t0 + ms(60)), t0 + ms(60))
            .unwrap();
        sw.event_at(&address(17), false, Some(t0 + ms(80)), t0 + ms(80))
            .unwrap();
        assert!(
            calls.borrow().is_empty(),
            "no output until and at the last physical up"
        );
        sw.rearm_tap_hold("pad");
        sw.event_at(&address(16), true, Some(t0 + ms(100)), t0 + ms(100))
            .unwrap();
        sw.event_at(&address(16), false, Some(t0 + ms(150)), t0 + ms(150))
            .unwrap();
        assert_eq!(calls.borrow().len(), 2, "fresh gesture works");
        // Pulse-up debt on a fired-then-hard-cancelled HELD control: capture-loss reset spares the gesture state but
        // must not weaken debt retry; advance keeps retrying the up (no new pulse) until it succeeds, and the control
        // rearms only after the debt clears AND the physical release.
        {
            struct FlakyUp(Rc<RefCell<Vec<bool>>>, Rc<std::cell::Cell<bool>>);
            impl Emitter for FlakyUp {
                fn emit(&mut self, _: &Chord, down: bool) -> Result<()> {
                    self.0.borrow_mut().push(down);
                    if !down && self.1.get() {
                        anyhow::bail!("unknown up failure");
                    }
                    Ok(())
                }
            }
            let definition = toml::from_str("adapter='test'\n[keys.send]\nmembers=['pad:18']\naction='send'\n[actions.send]\nkind='tap-hold-chords'\ntap_keys=['enter']\nhold_keys=['cmd','enter']\nhold_ms=300").unwrap();
            let device = DeviceConfig {
                id: "pad".into(),
                path: "pad.toml".into(),
                definition,
            };
            let calls = Rc::new(RefCell::new(Vec::new()));
            let fail = Rc::new(std::cell::Cell::new(true));
            let mut sw = Switches::new(&[device], FlakyUp(calls.clone(), fail.clone())).unwrap();
            let t0 = Instant::now();
            sw.event_at(&address(18), true, Some(t0), t0).unwrap();
            sw.advance_observed(t0 + ms(301), "pad", t0 + ms(300));
            assert_eq!(*calls.borrow(), [true, false], "pulse down, failed up");
            sw.invalidate_tap_hold("pad");
            sw.reset_timed_capture_loss("pad", false).unwrap();
            sw.cancel_pending_capture_miss("pad", false);
            assert!(
                sw.posting_observation().cleanup_pending
                    || sw.snapshot(t0).iter().any(|c| c.cleanup_pending)
            );
            sw.advance(t0 + ms(320), &BTreeSet::new());
            sw.advance(t0 + ms(330), &BTreeSet::new());
            assert_eq!(
                *calls.borrow(),
                [true, false, false, false],
                "advance retries the up, never a new down"
            );
            fail.set(false);
            sw.advance(t0 + ms(340), &BTreeSet::new());
            assert!(
                sw.snapshot(t0 + ms(340)).iter().all(|c| !c.cleanup_pending),
                "debt cleared"
            );
            assert_eq!(
                calls.borrow().iter().filter(|d| **d).count(),
                1,
                "one pulse total"
            );
            sw.event_at(&address(18), true, Some(t0 + ms(350)), t0 + ms(350))
                .unwrap();
            assert_eq!(
                calls.borrow().iter().filter(|d| **d).count(),
                1,
                "duplicate held down: no pulse"
            );
            sw.event_at(&address(18), false, Some(t0 + ms(400)), t0 + ms(400))
                .unwrap();
            sw.rearm_tap_hold("pad");
            sw.event_at(&address(18), true, Some(t0 + ms(500)), t0 + ms(500))
                .unwrap();
            sw.event_at(&address(18), false, Some(t0 + ms(550)), t0 + ms(550))
                .unwrap();
            assert_eq!(
                calls.borrow().iter().filter(|d| **d).count(),
                2,
                "fresh tap after debt + release"
            );
        }
        // Contrast: a genuine shared reset keeps its full-clear semantics (membership dropped; ordered Actor
        // quarantine, not this engine, owns still-held keys after a real Reset).
        let (mut sw, _) = tap_hold_setup();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        sw.invalidate_tap_hold("pad");
        sw.reset_device("pad").unwrap();
        assert!(
            !sw.held_for(&address(18)),
            "reset_device still clears membership"
        );
    }
    #[test]
    fn tap_hold_expiry_is_per_control_with_staggered_deadlines() {
        let ms = Duration::from_millis;
        let definition = toml::from_str("adapter='test'\n[keys.a]\nmembers=['pad:18']\naction='a'\n[keys.b]\nmembers=['pad:12']\naction='b'\n[actions.a]\nkind='tap-hold-chords'\ntap_keys=['enter']\nhold_keys=['cmd','enter']\nhold_ms=300\n[actions.b]\nkind='tap-hold-chords'\ntap_keys=['tab']\nhold_keys=['cmd','tab']\nhold_ms=300").unwrap();
        let device = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition,
        };
        let calls = Rc::new(RefCell::new(Vec::new()));
        let mut sw = Switches::new(&[device], Fake(calls.clone())).unwrap();
        let t0 = Instant::now();
        sw.event_at(&address(18), true, Some(t0), t0).unwrap();
        sw.event_at(&address(12), true, Some(t0 + ms(200)), t0 + ms(200))
            .unwrap();
        assert!(
            sw.expire_tap_hold("pad", Some(t0 + ms(309))).is_empty(),
            "A not yet due"
        );
        assert_eq!(
            sw.expire_tap_hold("pad", Some(t0 + ms(310))).len(),
            1,
            "only A expires at its own D+10"
        );
        assert_eq!(
            sw.tap_hold_deadline("pad"),
            Some(t0 + ms(500)),
            "B's deadline survives"
        );
        sw.event_at(&address(12), false, Some(t0 + ms(327)), t0 + ms(327))
            .unwrap();
        assert_eq!(*calls.borrow(), [true, false], "B still taps");
        sw.event_at(&address(18), false, Some(t0 + ms(400)), t0 + ms(400))
            .unwrap();
        assert_eq!(calls.borrow().len(), 2, "A expired: no output on release");
    }
    fn setup(mode: &str) -> (Switches<Fake>, Rc<RefCell<Vec<bool>>>) {
        let timing = if mode == "tap-hold" { "tap_ms=300" } else { "" };
        let definition = toml::from_str(&format!("adapter='test'\n[keys.key11]\nmembers=['pad:16','pad:17']\naction='dictate'\neffects='record'\n[actions.dictate]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='{mode}'\n{timing}\n[effects.record]\nheld={{color='#FF0000',brightness=1.0,motion='steady'}}\nlatched={{color='#FF0000',brightness=1.0,motion='breathe'}}")).unwrap();
        let device = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition,
        };
        let calls = Rc::new(RefCell::new(Vec::new()));
        (
            Switches::new(&[device], Fake(calls.clone())).unwrap(),
            calls,
        )
    }
    #[test]
    fn quick_taps_latch_both_keys_then_clear() {
        let (mut switches, calls) = setup("tap-hold");
        let now = Instant::now();
        for expected in [2, 0] {
            switches.event(&address(16), true, now).unwrap();
            switches
                .event(&address(16), false, now + Duration::from_millis(100))
                .unwrap();
            assert_eq!(switches.treatments().len(), expected);
            assert!(
                switches
                    .treatments()
                    .values()
                    .all(|t| t.motion == crate::render::Motion::Breathe)
            );
        }
        assert_eq!(*calls.borrow(), [true, false, true, false]);
    }
    #[test]
    fn hold_roll_and_duplicate_reports_emit_only_one_pair() {
        let (mut switches, calls) = setup("tap-hold");
        let now = Instant::now();
        for (id, pressed) in [(16, true), (16, true), (17, true), (16, false), (16, false)] {
            switches.event(&address(id), pressed, now).unwrap();
        }
        assert_eq!(*calls.borrow(), [true]);
        assert_eq!(switches.treatments().len(), 2);
        switches
            .event(&address(17), false, now + Duration::from_millis(300))
            .unwrap();
        assert_eq!(*calls.borrow(), [true, false]);
        assert!(switches.treatments().is_empty());
    }
    #[test]
    fn hold_and_toggle_are_distinct() {
        for mode in ["hold", "toggle"] {
            let (mut switches, calls) = setup(mode);
            let now = Instant::now();
            switches.event(&address(16), true, now).unwrap();
            assert_eq!(calls.borrow().len(), if mode == "hold" { 1 } else { 2 });
            switches.event(&address(16), false, now).unwrap();
            assert_eq!(switches.treatments().is_empty(), mode == "hold");
        }
    }
    #[test]
    fn disconnect_or_layer_change_releases_a_held_chord() {
        let (mut switches, calls) = setup("hold");
        switches.event(&address(16), true, Instant::now()).unwrap();
        switches.reset_device("pad").unwrap();
        assert_eq!(*calls.borrow(), [true, false]);
        assert!(switches.treatments().is_empty());
    }

    #[test]
    fn long_hold_clears_a_previous_latch_and_drop_releases_output() {
        let (mut switches, calls) = setup("tap-hold");
        let now = Instant::now();
        switches.event(&address(16), true, now).unwrap();
        switches
            .event(&address(16), false, now + Duration::from_millis(50))
            .unwrap();
        switches
            .event(&address(17), true, now + Duration::from_secs(1))
            .unwrap();
        switches
            .event(&address(17), false, now + Duration::from_secs(2))
            .unwrap();
        assert!(switches.treatments().is_empty());
        switches
            .event(&address(16), true, now + Duration::from_secs(3))
            .unwrap();
        drop(switches);
        assert_eq!(*calls.borrow(), [true, false, true, false, true, false]);
    }

    #[test]
    fn denied_key_down_does_not_leave_a_held_or_latched_light() {
        struct Denied;
        impl Emitter for Denied {
            fn emit(&mut self, _: &Chord, _: bool) -> Result<()> {
                anyhow::bail!("denied")
            }
        }
        let (template, _) = setup("tap-hold");
        let mut switches = Switches {
            controls: Vec::new(),
            emitter: Denied,
        };
        // Move the fixture control without cloning active runtime state.
        let mut template = template;
        switches.controls.append(&mut template.controls);
        assert!(switches.event(&address(16), true, Instant::now()).is_err());
        assert!(switches.treatments().is_empty());
    }

    #[test]
    fn a_failed_key_up_remains_retryable() {
        struct Flaky {
            fail: bool,
            calls: Rc<RefCell<Vec<bool>>>,
        }
        impl Emitter for Flaky {
            fn emit(&mut self, _: &Chord, down: bool) -> Result<()> {
                self.calls.borrow_mut().push(down);
                if !down && self.fail {
                    self.fail = false;
                    anyhow::bail!("temporary release failure");
                }
                Ok(())
            }
        }
        let (mut template, _) = setup("hold");
        let calls = Rc::new(RefCell::new(Vec::new()));
        let mut switches = Switches {
            controls: std::mem::take(&mut template.controls),
            emitter: Flaky {
                fail: true,
                calls: calls.clone(),
            },
        };
        let now = Instant::now();
        switches.event(&address(16), true, now).unwrap();
        assert!(switches.event(&address(16), false, now).is_err());
        assert!(switches.output_down());
        switches.reset_device("pad").unwrap();
        assert!(!switches.output_down());
        assert_eq!(*calls.borrow(), [true, false, false]);
    }

    #[test]
    fn editing_feedback_preserves_the_held_chord_and_group_state() {
        let (mut switches, calls) = setup("tap-hold");
        let now = Instant::now();
        switches.event(&address(16), true, now).unwrap();
        let treatment = Treatment {
            color: "#123456".parse().unwrap(),
            brightness: 0.5,
            motion: crate::render::Motion::Steady,
        };
        let key = crate::device::Key {
            members: switches.controls[0].members.clone(),
            binding: None,
            action: None,
            effects: Some("record".into()),
        };
        let device = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition: crate::device::DeviceFile {
                adapter: "test".into(),
                options: Default::default(),
                keys: BTreeMap::from([("key11".into(), key)]),
                actions: Default::default(),
                effects: BTreeMap::from([(
                    "record".into(),
                    crate::device::Effects {
                        held: Some(treatment),
                        ..Default::default()
                    },
                )]),
            },
        };
        switches.refresh_presentation(&[device]);
        assert!(switches.output_down() && switches.held_for(&address(16)));
        assert_eq!(switches.treatments()[&address(17)], treatment);
        assert_eq!(*calls.borrow(), [true]);
        switches
            .event(&address(16), false, now + Duration::from_secs(1))
            .unwrap();
        assert_eq!(*calls.borrow(), [true, false]);
    }

    // AIDEV-NOTE: intentional RED (ordinary-input forward plan, review correction 4).
    // A chordless binding quarantine must clear on its LAST member's physical release,
    // independent of controller capture rearm; a partial release must not clear it.
    #[test]
    fn ordinary_input_red_chordless_binding_quarantine_clears_only_on_last_member_release() {
        let definition =
            toml::from_str("adapter='test'\n[keys.nav]\nmembers=['pad:6','pad:7']\nbinding='key1'")
                .unwrap();
        let device = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition,
        };
        device.validate(&["key1".into()]).unwrap();
        let calls = Rc::new(RefCell::new(Vec::new()));
        let mut switches = Switches::new(&[device], Fake(calls.clone())).unwrap();
        let now = Instant::now();
        switches.quarantine_down(&address(6));
        switches.event(&address(7), true, now).unwrap();
        switches.event(&address(6), false, now).unwrap();
        let partial_release_still_blocked = switches.slow_work_blocked_except_binding(&address(7));
        switches.event(&address(7), false, now).unwrap();
        switches.event(&address(6), true, now).unwrap();
        let fresh_gesture_blocked = switches.slow_work_blocked_except_binding(&address(6));
        assert!(
            calls.borrow().is_empty(),
            "binding-only control never posts"
        );
        assert_eq!(
            (partial_release_still_blocked, fresh_gesture_blocked),
            (true, false),
            "quarantine survives partial release, clears on last-member release, fresh down is usable"
        );
    }
}
