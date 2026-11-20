use super::*;
use crate::display::{CaptureId, InputContinuity};

fn original(at: Instant, actor: u64, sequence: u64) -> CaptureRequest {
    CaptureRequest {
        id: CaptureId { actor, sequence },
        epoch: TransportEpoch {
            actor,
            connection: 1,
            selector: 1,
        },
        requested_at: at,
        not_before: at,
        expires_at: at + Duration::from_millis(10),
    }
}
fn context(request: CaptureRequest) -> Context {
    Context {
        epoch: Some(request.epoch),
        frontier: Some(77),
        control: 1,
        ..Default::default()
    }
}
fn seed(index: usize, r: CaptureRequest) {
    turn_entry(r.requested_at);
    body_end(r.requested_at);
    request(index, r);
    turn_return(r.requested_at, r.requested_at + Duration::from_millis(5));
    turn_entry(r.requested_at + Duration::from_millis(20));
}
// Journal-only synthetic observation; it is never passed to control or an endpoint.
fn observation(r: CaptureRequest) -> CaptureEvidence {
    CaptureEvidence {
        request: r,
        command_revision: 1,
        ingress_frontier: 0,
        event_frontier: 0,
        started_at: r.requested_at,
        observed_at: r.requested_at + Duration::from_millis(1),
        completed_at: r.requested_at + Duration::from_millis(1),
        lease_until: r.expires_at,
        raw_frames: 0,
        partial_frame: false,
        backlog: false,
        continuity: InputContinuity::Continuous,
    }
}

#[test]
fn admission_timing_c2_contention_cannot_be_hidden_by_a_later_request() {
    let capture = Capture::start();
    let at = capture.sink.start;
    TEST_NOW.with(|t| t.set(Some(at)));
    let old = original(at, 1, 1);
    seed(0, old);
    outcome(0, old, Outcome::Consumed, 0, at, Some(at));
    capture.with_blocked_writer(|| turn_entry(at + Duration::from_millis(30)));
    let next = original(at + Duration::from_millis(31), 1, 2);
    request(0, next); // A missed entry must not attach old turn/consumed history.
    failure(0, context(next), at + Duration::from_millis(40));
    let records = capture.records();
    assert_eq!(records.len(), 1);
    assert_eq!(records[0].code, Code::TimingUnknown);
    assert_eq!(records[0].extra[..2], [None, None]);
    assert_eq!(capture.dropped(), 1);
    TEST_NOW.with(|t| t.set(Some(at + Duration::from_secs(1))));
    let recovered = original(at + Duration::from_millis(50), 1, 3);
    seed(0, recovered);
    failure(0, context(recovered), at + Duration::from_millis(70));
    let recovered = capture.records();
    assert_eq!(recovered.len(), 6);
    assert_eq!(
        recovered[1].extra, [None; 3],
        "recovery cannot resurrect old consumed or Ready times"
    );
    TEST_NOW.with(|t| t.set(None));
}

#[test]
fn admission_timing_c2_absent_ready_consumed_and_epoch_loss_are_not_fabricated() {
    let capture = Capture::start();
    let at = capture.sink.start;
    TEST_NOW.with(|t| t.set(Some(at)));
    let r = original(at, 1, 1);
    seed(0, r);
    outcome(0, r, Outcome::NoReady, 0, at, None);
    failure(0, context(r), at);
    let records = capture.records();
    assert_eq!(records.len(), 6);
    assert_eq!(records[1].code, Code::TimingReady);
    assert_eq!(records[1].value, 1);
    assert_eq!(records[1].extra, [None; 3]);
    ready(observation(r));
    outcome(
        0,
        r,
        Outcome::Consumed,
        0,
        at,
        Some(at + Duration::from_millis(1)),
    );
    let newer = original(at + Duration::from_millis(25), 1, 2);
    seed(0, newer);
    ready(observation(r)); // stale callback cannot become new-request Ready.
    TEST_NOW.with(|t| t.set(Some(at + Duration::from_secs(1))));
    failure(0, context(newer), at + Duration::from_secs(1));
    let records = capture.records();
    assert_eq!(records[0].value, 2);
    assert_eq!(records[1].extra, [None, None, Some(1_000)]);
    for (second, lost) in [(2, false), (3, true)] {
        let epoch = TransportEpoch {
            connection: second,
            ..r.epoch
        };
        epoch_change_for_test(0, epoch, lost);
        ready(observation(r));
        TEST_NOW.with(|t| t.set(Some(at + Duration::from_secs(second))));
        failure(
            0,
            Context {
                epoch: Some(epoch),
                ..context(r)
            },
            at,
        );
        let records = capture.records();
        assert_eq!(records.len(), 1);
        assert_eq!(records[0].code, Code::TimingUnknown);
        assert_eq!(records[0].extra[..2], [None, None]);
    }
    TEST_NOW.with(|t| t.set(None));
}

#[test]
fn admission_timing_c2_same_epoch_loss_and_other_actor_never_reuse_ready() {
    let capture = Capture::start();
    let at = capture.sink.start;
    TEST_NOW.with(|t| t.set(Some(at)));
    let a = original(at, 1, 1);
    let b = original(at, 2, 1);
    seed(0, a);
    seed(1, b);
    ready(observation(a));
    epoch(0, a.epoch, true); // actual lost input can keep the same transport epoch.
    ready(observation(a));
    failure(0, context(a), at);
    let records = capture.records();
    assert_eq!(records.len(), 1);
    assert_eq!(records[0].code, Code::TimingUnknown);
    assert_eq!(records[0].value, Outcome::InputLost as u64);
    failure(1, context(b), at);
    let records = capture.records();
    assert_eq!(records.len(), 6);
    assert_eq!(records[0].value, 1);
    assert_eq!(records[1].extra, [None; 3]);
    assert_eq!(
        records[1].value, 1,
        "other Actor's Ready is not this Actor's Ready"
    );
    TEST_NOW.with(|t| t.set(None));
}
fn epoch_change_for_test(index: usize, value: TransportEpoch, lost: bool) {
    epoch(index, value, lost);
}

#[test]
fn admission_timing_c2_outcomes_are_typed_and_epoch_mismatch_does_not_attribute_them() {
    for result in [
        Outcome::Unknown,
        Outcome::Pending,
        Outcome::Expired,
        Outcome::NoReady,
        Outcome::Invalid,
        Outcome::ClaimRejected,
        Outcome::Consumed,
        Outcome::ConsumeRejected,
        Outcome::InputLost,
        Outcome::RequestRejected,
    ] {
        let capture = Capture::start();
        let at = capture.sink.start;
        TEST_NOW.with(|t| t.set(Some(at)));
        let r = original(at, 1, 1);
        seed(0, r);
        outcome(0, r, result, 3, at, Some(at));
        failure(0, context(r), at);
        let records = capture.records();
        assert_eq!(records[4].value, result as u64);
        assert_eq!(records[4].flags, 3);
        TEST_NOW.with(|t| t.set(Some(at + Duration::from_secs(1))));
        failure(0, context(original(at, 2, 1)), at);
        let records = capture.records();
        assert_eq!(records.len(), 1);
        assert_eq!(records[0].code, Code::TimingUnknown);
        assert_eq!(records[0].value, 0);
        assert_ne!(records[0].flags & 1, 0);
        assert_eq!(records[0].extra[..2], [None, None]);
        TEST_NOW.with(|t| t.set(None));
    }
}

#[test]
fn admission_timing_c2_fixed_slots_episodes_and_group_rate_capacity_are_bounded() {
    assert!(std::mem::size_of::<Journal>() <= 4096);
    assert!(std::mem::size_of::<Record>() <= 128);
    println!(
        "C2 fixed journal bytes={} record bytes={} slots={} episodes_per_slot={} snapshot_records=6",
        std::mem::size_of::<Journal>(),
        std::mem::size_of::<Record>(),
        SLOTS,
        EPISODES
    );
    for full_queue in [false, true] {
        let capture = Capture::start();
        let at = capture.sink.start;
        TEST_NOW.with(|t| t.set(Some(at)));
        let r = original(at, 1, 1);
        seed(0, r);
        {
            let mut b = capture.sink.buffer.lock().unwrap();
            if full_queue {
                let record = Record {
                    code: Code::ActorKey,
                    context: Context::default(),
                    flags: 0,
                    value: 0,
                    elapsed_us: 0,
                    extra: [None; 3],
                };
                b.records.extend(std::iter::repeat_n(record, CAPACITY - 5));
            } else {
                b.count = RATE - 5;
            }
        }
        let before = capture.sink.buffer.lock().unwrap().records.len();
        failure(0, context(r), at);
        assert_eq!(
            capture.sink.buffer.lock().unwrap().records.len(),
            before,
            "six-record snapshot must be all-or-drop"
        );
        assert_eq!(capture.dropped(), 6);
        assert_eq!(
            capture.sink.buffer.lock().unwrap().records.capacity(),
            CAPACITY
        );
        TEST_NOW.with(|t| t.set(None));
    }
    let capture = Capture::start();
    let at = capture.sink.start;
    TEST_NOW.with(|t| t.set(Some(at)));
    for index in 0..SLOTS {
        seed(index, original(at, index as u64 + 1, 1));
    }
    for second in 0..10 {
        TEST_NOW.with(|t| t.set(Some(at + Duration::from_secs(second))));
        for index in 0..SLOTS {
            let r = original(at, index as u64 + 1, 1);
            for _ in 0..20 {
                failure(index, context(r), at);
            }
            epoch(index, r.epoch, true); // resets must not replenish the episode cap.
        }
    }
    let records = capture.records();
    assert_eq!(records.len(), SLOTS * (6 + 3)); // first full group, then3 unknowns/slot.
    assert_eq!(capture.dropped(), 0);
    seed(SLOTS, original(at, 99, 1));
    assert_eq!(capture.dropped(), 1);
    TEST_NOW.with(|t| t.set(None));
}

#[test]
fn admission_timing_c2_all_hooks_off_or_expired_do_not_clock_lock_or_allocate() {
    let at = Instant::now();
    let r = original(at, 1, 1);
    let hooks = || {
        turn_entry(at);
        body_end(at);
        turn_return(at, at);
        epoch(0, r.epoch, false);
        request(0, r);
        ready(observation(r));
        outcome(0, r, Outcome::Expired, 0, at, None);
        failure(0, context(r), at);
    };
    let reads = TEST_CLOCK_READS.with(Cell::get);
    hooks();
    assert_eq!(TEST_CLOCK_READS.with(Cell::get), reads);
    assert!(SINK.get().is_none());
    let capture = Capture::start();
    TEST_NOW.with(|t| t.set(Some(capture.sink.start + LIFETIME)));
    capture.with_blocked_writer(hooks); // independent expiry precedes queue contention.
    let reads = TEST_CLOCK_READS.with(Cell::get);
    capture.with_blocked_writer(hooks);
    assert_eq!(TEST_CLOCK_READS.with(Cell::get), reads);
    assert_eq!(capture.dropped(), 0);
    assert_eq!(capture.sink.timing_lost.load(Ordering::Relaxed), 0);
    assert!(capture.records().is_empty());
    TEST_NOW.with(|t| t.set(None));
}

fn expiry_at(at: Instant) -> Expiry {
    Expiry {
        anchor: at + Duration::from_millis(1),
        deadline: at + Duration::from_millis(251),
        blocked: 0b10010,
        ownership_released: true,
        hard_generation: Some(2),
        drain: None,
    }
}

#[test]
fn expiry_timing_group_is_atomic_bounded_and_unknown_is_none_not_zero() {
    for full_queue in [false, true] {
        let capture = Capture::start();
        let at = capture.sink.start;
        TEST_NOW.with(|t| t.set(Some(at)));
        {
            let mut b = capture.sink.buffer.lock().unwrap();
            if full_queue {
                let r = Record {
                    code: Code::ActorKey,
                    context: Context::default(),
                    flags: 0,
                    value: 0,
                    elapsed_us: 0,
                    extra: [None; 3],
                };
                b.records.extend(std::iter::repeat_n(r, CAPACITY - 2));
            } else {
                b.count = RATE - 2;
            }
        }
        let before = capture.sink.buffer.lock().unwrap().records.len();
        expiry(Context::default(), expiry_at(at));
        assert_eq!(
            capture.sink.buffer.lock().unwrap().records.len(),
            before,
            "all-or-drop"
        );
        assert_eq!(capture.dropped(), 3);
        TEST_NOW.with(|t| t.set(None));
    }
    // No completed turn yet: previous-turn fields are explicit None, never zero.
    let capture = Capture::start();
    let at = capture.sink.start;
    TEST_NOW.with(|t| t.set(Some(at)));
    turn_entry(at + Duration::from_millis(3));
    expiry(Context::default(), expiry_at(at));
    let g = crate::input_diagnostics::decode_expiry(&capture.records());
    assert_eq!(g.len(), 1);
    assert!(g[0].complete);
    assert_eq!(g[0].current_entry, Some(3000));
    assert_eq!(
        (
            g[0].previous_entry,
            g[0].previous_body_end,
            g[0].previous_wake
        ),
        (None, None, None)
    );
    assert_eq!((g[0].anchor, g[0].deadline), (Some(1000), Some(251_000)));
    assert_eq!(g[0].drain_frontier, None);
    // Contention: a missed entry invalidates turn history; expiry cannot attribute it.
    turn_return(at + Duration::from_millis(4), at + Duration::from_millis(9));
    capture.with_blocked_writer(|| turn_entry(at + Duration::from_millis(20)));
    expiry(Context::default(), expiry_at(at));
    let g = crate::input_diagnostics::decode_expiry(&capture.records());
    assert_eq!(g.len(), 1);
    assert_eq!(
        (g[0].current_entry, g[0].previous_entry, g[0].previous_wake),
        (None, None, None)
    );
    assert_eq!(capture.dropped(), 1);
    TEST_NOW.with(|t| t.set(None));
}

#[test]
fn expiry_timing_previous_turn_is_coherent_across_the_current_entry() {
    let capture = Capture::start();
    let at = capture.sink.start;
    let ms = Duration::from_millis;
    TEST_NOW.with(|t| t.set(Some(at)));
    turn_entry(at + ms(10));
    body_end(at + ms(11));
    turn_return(at + ms(12), at + ms(15));
    turn_entry(at + ms(300)); // late entry: current turn has not returned yet
    expiry(Context::default(), expiry_at(at));
    let g = crate::input_diagnostics::decode_expiry(&capture.records())[0];
    assert_eq!(g.previous_turn.map(|p| p + 1), g.current_turn);
    assert!(g.current_turn.is_some());
    assert_eq!(
        (
            g.previous_entry,
            g.previous_body_end,
            g.previous_return,
            g.previous_wake,
            g.current_entry
        ),
        (
            Some(10_000),
            Some(11_000),
            Some(12_000),
            Some(15_000),
            Some(300_000)
        )
    );
    TEST_NOW.with(|t| t.set(None));
}

#[test]
fn expiry_timing_written_lines_decode_and_partial_groups_are_inconclusive() {
    let capture = Capture::start();
    let at = capture.sink.start;
    TEST_NOW.with(|t| t.set(Some(at)));
    turn_entry(at + Duration::from_millis(2));
    expiry(
        Context {
            control: 3,
            ..Default::default()
        },
        expiry_at(at),
    );
    let records = capture.records();
    let mut out = Vec::new();
    for r in &records {
        crate::input_diagnostics::write_record_for_tests(&mut out, *r).unwrap();
    }
    let text = String::from_utf8(out).unwrap();
    let lines: Vec<_> = text.lines().collect();
    assert_eq!(lines.len(), 3);
    assert!(lines[0].starts_with("beckon-input-v1 us=") && lines[0].contains(" code=ExpiryTurn "));
    assert!(lines[1].contains(" code=ExpiryEpisode ") && lines[1].contains(" flags=18 "));
    assert!(
        lines[2].contains(" code=ExpiryOwner ")
            && lines[2].ends_with("extra=[Some(1000), Some(251000), None]")
    );
    let partial = crate::input_diagnostics::decode_expiry(&records[..2]);
    assert!(partial.iter().all(|g| !g.complete) && !partial.is_empty());
    TEST_NOW.with(|t| t.set(None));
}

#[test]
fn expiry_timing_off_or_expired_does_not_clock_lock_or_emit() {
    let at = Instant::now();
    let reads = TEST_CLOCK_READS.with(Cell::get);
    expiry(Context::default(), expiry_at(at));
    assert_eq!(TEST_CLOCK_READS.with(Cell::get), reads);
    let capture = Capture::start();
    TEST_NOW.with(|t| t.set(Some(capture.sink.start + LIFETIME)));
    capture.with_blocked_writer(|| expiry(Context::default(), expiry_at(at)));
    assert_eq!(capture.dropped(), 0);
    assert!(capture.records().is_empty());
    TEST_NOW.with(|t| t.set(None));
}

// Review fix 2: unknown turn identities are None on the wire and in the decoder; only known
// coherent ids may be adjacent.
fn one(capture: &Capture) -> crate::input_diagnostics::ExpiryTiming {
    let g = crate::input_diagnostics::decode_expiry(&capture.records());
    assert_eq!(g.len(), 1, "{g:?}");
    assert!(g[0].complete);
    g[0]
}

#[test]
fn expiry_review_unknown_turn_identities_are_none_not_numbers() {
    let ms = Duration::from_millis;
    // (a) no previous turn: current known, previous None.
    let capture = Capture::start();
    let at = capture.sink.start;
    TEST_NOW.with(|t| t.set(Some(at)));
    turn_entry(at + ms(1));
    expiry(Context::default(), expiry_at(at));
    let g = one(&capture);
    assert!(g.current_turn.is_some());
    assert_eq!(g.previous_turn, None);
    // (b) missed entry immediately before expiry: neither id nor chronology is known.
    turn_return(at + ms(2), at + ms(5));
    capture.with_blocked_writer(|| turn_entry(at + ms(10)));
    expiry(Context::default(), expiry_at(at));
    let g = one(&capture);
    assert_eq!(
        (g.current_turn, g.previous_turn, g.current_entry),
        (None, None, None)
    );
    // (c) missed entry, then body_end/turn_return of that entry-less turn, then a fresh entry:
    // the reconstructed entry-less turn must not become a known previous turn.
    body_end(at + ms(11));
    turn_return(at + ms(12), at + ms(15));
    turn_entry(at + ms(20));
    expiry(Context::default(), expiry_at(at));
    let g = one(&capture);
    assert!(g.current_turn.is_some());
    assert_eq!(g.previous_turn, None, "{g:?}");
    assert_eq!((g.previous_entry, g.previous_wake), (None, None));
    // (d) missed return edit: next entry has no coherent previous turn.
    turn_return(at + ms(21), at + ms(25)); // completes the fresh turn normally
    turn_entry(at + ms(30));
    capture.with_blocked_writer(|| turn_return(at + ms(31), at + ms(35)));
    turn_entry(at + ms(40));
    expiry(Context::default(), expiry_at(at));
    let g = one(&capture);
    assert!(g.current_turn.is_some());
    assert_eq!(g.previous_turn, None, "{g:?}");
    // Known coherent control: adjacent ids.
    turn_return(at + ms(41), at + ms(45));
    turn_entry(at + ms(50));
    expiry(Context::default(), expiry_at(at));
    let g = one(&capture);
    assert_eq!(g.previous_turn.map(|p| p + 1), g.current_turn);
    assert_eq!(
        (g.previous_entry, g.current_entry),
        (Some(40_000), Some(50_000))
    );
    TEST_NOW.with(|t| t.set(None));
}
