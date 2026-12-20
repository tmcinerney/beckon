//! Bounded diagnostic-only phase journal. Never a source of capture authority.
use super::*;
use crate::display::{CaptureEvidence, CaptureRequest, TransportEpoch};

pub(crate) const SLOTS: usize = 8;
const EPISODES: u8 = 4;
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u8)]
pub(crate) enum Outcome {
    #[default]
    Unknown = 0,
    Pending = 1,
    Expired = 2,
    NoReady = 3,
    Invalid = 4,
    ClaimRejected = 5,
    Consumed = 6,
    ConsumeRejected = 7,
    InputLost = 8,
    RequestRejected = 9,
}
#[derive(Clone, Copy, Default)]
struct Turn {
    id: u64,
    entry: Option<Instant>,
    body: Option<Instant>,
    returned: Option<Instant>,
    wake: Option<Instant>,
}
#[derive(Clone, Copy)]
struct Request {
    original: CaptureRequest,
    issue: Turn,
    next_entry: Option<Instant>,
    ready: Option<(Instant, Instant)>,
}
#[derive(Clone, Copy, Default)]
struct Slot {
    epoch: Option<TransportEpoch>,
    request: Option<Request>,
    consumed: Option<Instant>,
    outcome: Outcome,
    reason: u16,
    outcome_at: Option<Instant>,
    generation: u64,
    episodes: u8,
    last_episode: Option<Instant>,
}
#[derive(Default)]
pub(super) struct Journal {
    slots: [Slot; SLOTS],
    current_id: u64,
    current_entry: Option<Instant>,
    current_body: Option<Instant>,
    completed: Option<Turn>,
    generation: u64,
}
fn edit(f: impl FnOnce(&Sink, &mut Buffer, Instant)) {
    with_sink(|sink, now| {
        let Ok(mut buffer) = sink.buffer.try_lock() else {
            sink.dropped.fetch_add(1, Ordering::Relaxed);
            sink.timing_lost.fetch_add(1, Ordering::Relaxed);
            return;
        };
        let generation = sink.timing_lost.load(Ordering::Relaxed);
        if buffer.timing.generation != generation {
            // AIDEV-NOTE: a later request must not conceal a missed entry/Ready/
            // consumed update. Invalidate every dependent tuple before recovery.
            let j = &mut buffer.timing;
            for slot in &mut j.slots {
                *slot = Slot {
                    epoch: slot.epoch,
                    episodes: slot.episodes,
                    last_episode: slot.last_episode,
                    ..Default::default()
                };
            }
            j.current_entry = None;
            j.current_body = None;
            j.completed = None;
            j.generation = generation;
        }
        f(sink, &mut buffer, now);
    });
}
pub fn turn_entry(at: Instant) {
    edit(|_, buffer, _| {
        let j = &mut buffer.timing;
        j.current_id = j.current_id.saturating_add(1);
        j.current_entry = Some(at);
        j.current_body = None;
        for slot in &mut j.slots {
            if let Some(req) = &mut slot.request
                && req.next_entry.is_none()
                && req.issue.returned.is_some_and(|old| at >= old)
                && req.issue.id < j.current_id
            {
                req.next_entry = Some(at);
            }
        }
    });
}
pub fn body_end(at: Instant) {
    edit(|_, b, _| b.timing.current_body = Some(at));
}
pub fn turn_return(at: Instant, wake: Instant) {
    edit(|_, b, _| {
        let j = &mut b.timing;
        let turn = Turn {
            id: j.current_id,
            entry: j.current_entry,
            body: j.current_body,
            returned: Some(at),
            wake: Some(wake),
        };
        j.completed = Some(turn);
        for slot in &mut j.slots {
            if let Some(req) = &mut slot.request
                && req.issue.id == turn.id
            {
                req.issue = turn;
            }
        }
    });
}
pub(crate) fn epoch(index: usize, epoch: TransportEpoch, lost: bool) {
    edit(|sink, b, _| {
        let Some(slot) = b.timing.slots.get_mut(index) else {
            sink.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        };
        *slot = Slot {
            epoch: Some(epoch),
            episodes: slot.episodes,
            last_episode: slot.last_episode,
            generation: sink.timing_lost.load(Ordering::Relaxed),
            outcome: if lost {
                Outcome::InputLost
            } else {
                Outcome::Unknown
            },
            ..Default::default()
        };
    });
}
/// Called BEFORE the existing endpoint request, establishing the observer tuple
/// before its owner can produce Ready. This does not grant/issue control authority.
pub(crate) fn request(index: usize, request: CaptureRequest) {
    edit(|sink, b, _| {
        let j = &mut b.timing;
        let issue = Turn {
            id: j.current_id,
            entry: j.current_entry,
            body: j.current_body,
            ..Default::default()
        };
        let Some(slot) = j.slots.get_mut(index) else {
            sink.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        };
        if slot.epoch != Some(request.epoch) {
            *slot = Slot {
                epoch: Some(request.epoch),
                episodes: slot.episodes,
                last_episode: slot.last_episode,
                ..Default::default()
            };
        }
        slot.request = Some(Request {
            original: request,
            issue,
            next_entry: None,
            ready: None,
        });
        slot.outcome = Outcome::Pending;
        slot.reason = 0;
        slot.outcome_at = Some(request.requested_at);
        slot.generation = sink.timing_lost.load(Ordering::Relaxed);
    });
}
/// Actual Ready creation only; retained even after endpoint expiry/clearing.
pub(crate) fn ready(evidence: CaptureEvidence) {
    edit(|_, b, _| {
        for slot in &mut b.timing.slots {
            if slot.epoch == Some(evidence.request.epoch)
                && let Some(req) = &mut slot.request
                && req.original == evidence.request
            {
                req.ready = Some((evidence.observed_at, evidence.lease_until));
                break;
            }
        }
    });
}
pub(crate) fn outcome(
    index: usize,
    request: CaptureRequest,
    result: Outcome,
    reason: u16,
    at: Instant,
    consumed: Option<Instant>,
) {
    edit(|_, b, _| {
        let Some(slot) = b.timing.slots.get_mut(index) else {
            return;
        };
        if slot.epoch == Some(request.epoch) && slot.request.is_some_and(|r| r.original == request)
        {
            slot.outcome = result;
            slot.reason = reason;
            slot.outcome_at = Some(at);
            if result == Outcome::Consumed {
                slot.consumed = consumed;
            }
        }
    });
}
/// Grace-expiry evidence, emitted ONLY when an expiry attempts to release a protected
/// Hold's owned output; carries the ownership-release outcome, not a posting claim. Three records, enqueued together or dropped together. Read-only: no value
/// here is consulted by any control decision.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Expiry {
    pub anchor: Instant,
    pub deadline: Instant,
    /// bits: 0 tainted, 1 no coherent drain, 2 drain not newer than anchor,
    /// 3 drain frontier below episode boundary, 4 main not applied through drain,
    /// 5 hard generation unknown/changed.
    pub blocked: u16,
    /// This control's ownership claim was released (output no longer down); false = the
    /// up attempt failed, cleanup debt pending. Not a posted-up claim (shared chords).
    pub ownership_released: bool,
    pub hard_generation: Option<u64>,
    pub drain: Option<(Instant, u64)>,
}
pub(crate) fn expiry(context: Context, e: Expiry) {
    // A missed entry/return already invalidated this history inside `edit`.
    edit(|sink, b, now| {
        let j = &b.timing;
        // Expiry runs inside the current turn, before its return, so `completed` is the
        // previous turn; it is accepted only if it returned at/before the current entry.
        let prev = match (j.completed, j.current_entry) {
            (Some(t), Some(entry))
                if t.id < j.current_id
                    && t.entry.is_some()
                    && t.returned.is_some_and(|r| r <= entry) =>
            {
                Some(t)
            }
            _ => None,
        };
        let rel = |at: Option<Instant>| us(sink.start, at);
        let make = |code, value, flags, extra| Record {
            code,
            context,
            flags,
            value,
            extra,
            elapsed_us: us(sink.start, Some(now)).unwrap_or(0),
        };
        // A turn id is known only with its coherent entry; otherwise it is an explicit
        // absence (flag bit clear, value 0 meaningless), never a numeric identity.
        let current_entry = j.current_entry;
        let current_id = current_entry.map(|_| j.current_id);
        let records = [
            make(
                Code::ExpiryTurn,
                current_id.unwrap_or(0),
                u16::from(current_id.is_some()) | (u16::from(e.ownership_released) << 1),
                [
                    rel(current_entry),
                    rel(prev.and_then(|t| t.entry)),
                    rel(prev.and_then(|t| t.body)),
                ],
            ),
            make(
                Code::ExpiryEpisode,
                prev.map_or(0, |t| t.id),
                e.blocked | (u16::from(prev.is_some()) << 15),
                [
                    rel(prev.and_then(|t| t.returned)),
                    rel(prev.and_then(|t| t.wake)),
                    e.hard_generation,
                ],
            ),
            make(
                Code::ExpiryOwner,
                e.drain.map_or(0, |d| d.1),
                u16::from(e.drain.is_some()),
                [
                    rel(Some(e.anchor)),
                    rel(Some(e.deadline)),
                    rel(e.drain.map(|d| d.0)),
                ],
            ),
        ];
        if now.saturating_duration_since(b.window) >= Duration::from_secs(1) {
            b.window = now;
            b.count = 0;
        }
        if b.count + 3 > RATE || b.records.len() + 3 > CAPACITY {
            sink.dropped.fetch_add(3, Ordering::Relaxed);
            return;
        }
        b.count += 3;
        b.records.extend(records);
    });
}
fn us(start: Instant, at: Option<Instant>) -> Option<u64> {
    at.filter(|at| *at >= start)
        .map(|at| at.duration_since(start).as_micros().min(u64::MAX as u128) as u64)
}
pub(crate) fn failure(index: usize, context: Context, admission: Instant) {
    edit(|sink, b, now| {
        let Some(slot) = b.timing.slots.get_mut(index) else {
            sink.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        };
        if slot.episodes >= EPISODES
            || slot
                .last_episode
                .is_some_and(|at| now.saturating_duration_since(at) < Duration::from_secs(1))
        {
            return;
        }
        slot.episodes += 1;
        slot.last_episode = Some(now);
        let slot = *slot;
        let make = |code, value, flags, extra| Record {
            code,
            context,
            flags,
            value,
            extra,
            elapsed_us: us(sink.start, Some(now)).unwrap_or(0),
        };
        let unknown = u16::from(slot.epoch != context.epoch)
            | (u16::from(slot.generation != sink.timing_lost.load(Ordering::Relaxed)) << 1)
            | (u16::from(slot.request.is_none()) << 2)
            | (u16::from(
                slot.request.is_some_and(|r| {
                    r.issue.entry.is_none() || r.issue.body.is_none() || r.issue.returned.is_none()
                }) || b.timing.current_entry.is_none()
                    || b.timing.completed.is_none(),
            ) << 3);
        let mut records = [make(Code::TimingUnknown, 0, 0, [None; 3]); 6];
        let count = if unknown != 0 {
            records[0] = make(
                Code::TimingUnknown,
                if slot.epoch == context.epoch {
                    slot.outcome as u64
                } else {
                    Outcome::Unknown as u64
                },
                unknown,
                [None, None, us(sink.start, Some(admission))],
            );
            1
        } else {
            let req = slot.request.unwrap();
            let relative = |at| us(sink.start, at);
            let completed = b.timing.completed.unwrap_or_default();
            records = [
                make(
                    Code::TimingRequest,
                    req.original.id.sequence,
                    0,
                    [
                        relative(Some(req.original.requested_at)),
                        relative(Some(req.original.not_before)),
                        relative(Some(req.original.expires_at)),
                    ],
                ),
                make(
                    Code::TimingReady,
                    if req.ready.is_some() { 2 } else { 1 },
                    0,
                    [
                        relative(req.ready.map(|r| r.0)),
                        relative(req.ready.map(|r| r.1)),
                        relative(slot.consumed),
                    ],
                ),
                make(
                    Code::TimingIssue,
                    req.issue.id,
                    0,
                    [
                        relative(req.issue.entry),
                        relative(req.issue.body),
                        relative(req.issue.returned),
                    ],
                ),
                make(
                    Code::TimingWake,
                    b.timing.current_id,
                    0,
                    [
                        relative(req.issue.wake),
                        relative(req.next_entry),
                        relative(b.timing.current_entry),
                    ],
                ),
                make(
                    Code::TimingAdmission,
                    slot.outcome as u64,
                    slot.reason,
                    [
                        relative(Some(admission)),
                        relative(completed.entry),
                        relative(completed.body),
                    ],
                ),
                make(
                    Code::TimingReturn,
                    completed.id,
                    0,
                    [
                        relative(completed.returned),
                        relative(completed.wake),
                        relative(slot.outcome_at),
                    ],
                ),
            ];
            6
        };
        if now.saturating_duration_since(b.window) >= Duration::from_secs(1) {
            b.window = now;
            b.count = 0;
        }
        if b.count + count > RATE || b.records.len() + count > CAPACITY {
            sink.dropped.fetch_add(count as u64, Ordering::Relaxed);
            return;
        }
        b.count += count;
        b.records.extend(records.into_iter().take(count));
    });
}

#[cfg(test)]
mod tests;
