use super::*;
use crate::{
    creator_micro::test_support::{FakeContext, creator, device_config},
    input_diagnostics::{Capture, Code},
    switches::{KeyPoster, SystemEmitter},
};
use std::{cell::RefCell, rc::Rc};

#[test]
fn diagnostics_real_timed_capture_expiry_is_reported_without_fabricated_evidence_or_output() {
    struct Never;
    impl Emitter for Never {
        fn emit(&mut self, _: &crate::chord::Chord, _: bool) -> anyhow::Result<()> {
            panic!("expired timed capture cannot post")
        }
    }
    let capture = Capture::start();
    let mut config = device_config();
    config.definition.keys.get_mut("key11").unwrap().members =
        vec!["creator-micro:rex/16".to_string().try_into().unwrap()];
    config.definition.actions.insert(
        "dictate".into(),
        Action::TapHoldChords {
            tap_keys: vec!["enter".into()],
            hold_keys: vec!["shift".into(), "enter".into()],
            hold_ms: 300,
        },
    );
    let start = Instant::now();
    let (display, mut owner) = creator(config.clone(), start, FakeContext::new()).unwrap();
    let clock = owner.clock();
    let mut displays = DisplaySet::new(vec![Box::new(display)]);
    displays.start_transports();
    let mut turns = TurnController::new(std::slice::from_ref(&config));
    let mut engine = Switches::new(&[config], Never).unwrap();
    let mut main = |at| {
        turns.service_transports(
            &mut engine,
            &mut displays,
            vec![],
            InputPollBudget {
                deadline: at + Duration::from_millis(5),
                max_raw_frames: 128,
            },
            || at,
            false,
        );
        turns.request_captures(&mut engine, &mut displays, at);
    };
    for tick in 0..10 {
        let at = start + Duration::from_millis(tick);
        clock.set(at);
        owner.step();
        main(at);
    }
    owner.push_key(16, true);
    clock.set(start + Duration::from_millis(10));
    owner.step();
    main(clock.now());
    capture.records();
    // Deliberately do not run the real owner again; its outstanding real request expires.
    clock.set(start + Duration::from_millis(22));
    main(clock.now());
    assert!(
        capture
            .records()
            .iter()
            .any(|r| r.code == Code::CaptureExpired)
    );
    assert!(!engine.output_down());
}

#[test]
fn diagnostics_actor_frontend_controller_poster_and_saturation_preserve_real_edges() {
    struct Poster(Rc<RefCell<Vec<bool>>>);
    impl KeyPoster for Poster {
        fn post(&mut self, _: &crate::chord::Chord, down: bool) -> anyhow::Result<()> {
            self.0.borrow_mut().push(down);
            Ok(())
        }
    }
    let capture = Capture::start();
    let config = device_config();
    let start = Instant::now();
    let (display, mut owner) = creator(config.clone(), start, FakeContext::new()).unwrap();
    let clock = owner.clock();
    let mut displays = DisplaySet::new(vec![Box::new(display)]);
    let mut turns = TurnController::new(std::slice::from_ref(&config));
    let calls = Rc::new(RefCell::new(vec![]));
    let mut engine =
        Switches::new(&[config], SystemEmitter::with_poster(Poster(calls.clone()))).unwrap();
    displays.start_transports();
    let mut cycle = |owner: &mut crate::creator_micro::test_support::CreatorDriver, at: Instant| {
        clock.set(at);
        owner.step();
        let result = turns.service_transports(
            &mut engine,
            &mut displays,
            vec![],
            InputPollBudget {
                deadline: at + Duration::from_millis(5),
                max_raw_frames: 128,
            },
            || at,
            false,
        );
        turns.request_captures(&mut engine, &mut displays, at);
        result
    };
    for tick in 0..10 {
        cycle(&mut owner, start + Duration::from_millis(tick));
    }
    capture.records();
    owner.push_key(16, true);
    cycle(&mut owner, start + Duration::from_millis(10));
    owner.push_key(16, false);
    cycle(&mut owner, start + Duration::from_millis(11));
    let records = capture.records();
    for code in [
        Code::ActorKey,
        Code::ActorEnqueued,
        Code::Decoded,
        Code::ControllerAccepted,
        Code::PosterInvoked,
        Code::PosterSuccess,
    ] {
        assert!(
            records.iter().any(|r| r.code == code),
            "missing {code:?}: {records:?}"
        );
    }
    assert_eq!(*calls.borrow(), [true, false]);
    let decoded = records.iter().find(|r| r.code == Code::Decoded).unwrap();
    let accepted = records
        .iter()
        .find(|r| r.code == Code::ControllerAccepted)
        .unwrap();
    let posted = records
        .iter()
        .find(|r| r.code == Code::PosterInvoked)
        .unwrap();
    assert_eq!(decoded.context.epoch, accepted.context.epoch);
    assert_eq!(accepted.context, posted.context);
    capture.with_blocked_writer(|| {
        owner.push_key(16, true);
        cycle(&mut owner, start + Duration::from_millis(12));
        owner.push_key(16, false);
        cycle(&mut owner, start + Duration::from_millis(13));
    });
    assert_eq!(*calls.borrow(), [true, false, true, false]);
    assert!(capture.dropped() > 0);
    assert!(!engine.output_down());
}

#[test]
fn diagnostics_actual_controller_quarantine_explains_unclean_down_without_posting() {
    let capture = Capture::start();
    let config = device_config();
    struct Never;
    impl Emitter for Never {
        fn emit(&mut self, _: &crate::chord::Chord, _: bool) -> anyhow::Result<()> {
            panic!("quarantined edge cannot post")
        }
    }
    let mut turns = TurnController::new(std::slice::from_ref(&config));
    let mut engine = Switches::new(&[config], Never).unwrap();
    let now = Instant::now();
    let outcome = turns.service(
        &mut engine,
        vec![DeviceInputBatch {
            device: "creator-micro".into(),
            completed_at: now,
            failure: None,
            batch: InputBatch {
                events: vec![DeviceEvent::Key {
                    address: "creator-micro:rex/16".to_string().try_into().unwrap(),
                    pressed: true,
                }],
                ..Default::default()
            },
        }],
        InputPollBudget {
            deadline: now + Duration::from_millis(5),
            max_raw_frames: 128,
        },
        now,
        false,
    );
    assert!(outcome.activations.is_empty());
    let records = capture.records();
    let rejection = records
        .iter()
        .find(|r| r.code == Code::ControllerQuarantined)
        .unwrap();
    assert_eq!(rejection.flags & 1, 0);
    assert_ne!(rejection.flags & (1 << 4), 0);
}
