//! Temporary opt-in input-path evidence, not a runtime DTO or general logger.
//! Fixed typed payloads only. Producers never wait for diagnostic ownership/I/O.
//!120s bounds capture production, not a blocked writer's thread/FD lifetime.
use crate::display::TransportEpoch;
use std::{
    cell::Cell,
    collections::VecDeque,
    io::Write,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

const CAPACITY: usize = 256;
const RATE: usize = 128;
const LIFETIME: Duration = Duration::from_secs(120);
#[doc(hidden)]
pub mod timing;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Code {
    ListenGranted,
    ListenDenied,
    ListenUnknown,
    Unsupported,
    PostAllowed,
    PostDenied,
    CounterExhausted,
    EventOverflow,
    StatusTimeout,
    BadStatusReply,
    ReadError,
    InvalidReadLength,
    AccumulatorBound,
    ParserError,
    BackwardsGap,
    EmptyReadGap,
    OutputFault,
    OpenFailed,
    OpenAbsent,
    Connected,
    ActorKey,
    ActorQuarantined,
    ActorEnqueued,
    Decoded,
    DecodeInvalid,
    DecodeLayer,
    DecodeMember,
    DecodeSource,
    DecodeOverflow,
    ControllerAccepted,
    ControllerQuarantined,
    ControllerError,
    ControllerUnknown,
    CaptureExpired,
    CaptureEvidenceInvalid,
    CaptureClaimRejected,
    CaptureNotAdvanced,
    StateValidate,
    StatePrepare,
    StateLedger,
    StateTarget,
    StateSubmit,
    StateRejected,
    JobSubmitted,
    JobSuccess,
    JobFailed,
    JobTimedOut,
    JobStopped,
    ActivationInvalid,
    WorkerBusy,
    InputBusy,
    SourceUnconfigured,
    TargetMissing,
    LayerMismatch,
    PosterInvoked,
    PosterSuccess,
    PosterDenied,
    PosterCreationFailed,
    PosterUnknown,
    CleanupSuccess,
    CleanupPending,
    TimingRequest,
    TimingReady,
    TimingIssue,
    TimingWake,
    TimingAdmission,
    TimingReturn,
    TimingUnknown,
    ExpiryTurn,
    ExpiryEpisode,
    ExpiryOwner,
    /// TapHoldChords decision window ended without a valid covering proof: gesture cancelled, no output.
    TimingCancel,
    /// One terminal aggregate per Creator command write (see docs: command WRITE span, not device completion).
    ActorWrite,
    /// A TapHoldChords DECISION capture request expired unclaimed; time-labelled Actor readiness snapshot.
    CaptureMiss,
    /// The device replied with an error to a Beckon command; redacted numeric metadata only.
    DeviceReplyError,
}

/// `frontier` is a batch frontier except at Actor/frontend original-record sites.
/// Control is one-based BTreeMap ordinal within the configured device, not text.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Context {
    pub epoch: Option<TransportEpoch>,
    pub frontier: Option<u64>,
    pub control: u16,
    pub slot: u8,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Record {
    pub code: Code,
    pub context: Context,
    pub flags: u16,
    pub value: u64,
    pub elapsed_us: u64,
    pub extra: [Option<u64>; 3],
}
struct Buffer {
    records: VecDeque<Record>,
    window: Instant,
    count: usize,
    timing: timing::Journal,
}
struct Sink {
    buffer: Mutex<Buffer>,
    start: Instant,
    dropped: AtomicU64,
    reports: AtomicU64,
    empty_reads: AtomicU64,
    active: AtomicBool,
    timing_lost: AtomicU64,
}
struct WriterStop(Arc<Sink>);
impl Drop for WriterStop {
    fn drop(&mut self) {
        self.0.active.store(false, Ordering::Relaxed);
    }
}
impl Sink {
    fn new(now: Instant) -> Self {
        Self {
            buffer: Mutex::new(Buffer {
                records: VecDeque::with_capacity(CAPACITY),
                window: now,
                count: 0,
                timing: Default::default(),
            }),
            start: now,
            dropped: AtomicU64::new(0),
            reports: AtomicU64::new(0),
            empty_reads: AtomicU64::new(0),
            active: AtomicBool::new(true),
            timing_lost: AtomicU64::new(0),
        }
    }
    fn accepting(&self, clock: impl FnOnce() -> Instant) -> Option<Instant> {
        if !self.active.load(Ordering::Relaxed) {
            return None;
        }
        let now = clock();
        if now.saturating_duration_since(self.start) >= LIFETIME {
            self.active.store(false, Ordering::Relaxed);
            return None;
        }
        Some(now)
    }
    fn push(&self, code: Code, context: Context, flags: u16, value: u64, now: Instant) {
        // Expiry precedes even the contended/full queue paths and their counters.
        if self.accepting(|| now).is_none() {
            return;
        }
        let Ok(mut b) = self.buffer.try_lock() else {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        };
        if now.saturating_duration_since(b.window) >= Duration::from_secs(1) {
            b.window = now;
            b.count = 0;
        }
        if b.count >= RATE || b.records.len() == CAPACITY {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        }
        b.count += 1;
        b.records.push_back(Record {
            code,
            context,
            flags,
            value,
            elapsed_us: now
                .saturating_duration_since(self.start)
                .as_micros()
                .min(u64::MAX as u128) as u64,
            extra: [None; 3],
        });
    }
    /// Single typed record with explicit extras (same expiry/try-lock/rate/queue checks as `push`).
    fn push_extra(
        &self,
        code: Code,
        context: Context,
        flags: u16,
        value: u64,
        extra: [Option<u64>; 3],
        now: Instant,
    ) {
        if self.accepting(|| now).is_none() {
            return;
        }
        let Ok(mut b) = self.buffer.try_lock() else {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        };
        if now.saturating_duration_since(b.window) >= Duration::from_secs(1) {
            b.window = now;
            b.count = 0;
        }
        if b.count >= RATE || b.records.len() == CAPACITY {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        }
        b.count += 1;
        b.records.push_back(Record {
            code,
            context,
            flags,
            value,
            elapsed_us: now
                .saturating_duration_since(self.start)
                .as_micros()
                .min(u64::MAX as u128) as u64,
            extra,
        });
    }
    fn drain(&self) -> Vec<Record> {
        // Writer/test only: bounded allocation, never on an input owner path.
        self.buffer.lock().unwrap().records.drain(..).collect()
    }
}
static SINK: OnceLock<Arc<Sink>> = OnceLock::new();
/// Only the installation winner may query startup permissions/spawn a writer.
/// The slot is never cleared, including after expiry, error or a blocked OS write.
fn install(slot: &OnceLock<Arc<Sink>>) -> Option<Arc<Sink>> {
    let mut installed = false;
    let sink = slot.get_or_init(|| {
        installed = true;
        Arc::new(Sink::new(Instant::now()))
    });
    installed.then(|| sink.clone())
}
thread_local! {
    static CONTEXT: Cell<Context> = Cell::new(Context::default());
}
thread_local! {
    static LOCAL_CAPTURE: std::cell::RefCell<Option<Arc<Sink>>> = const { std::cell::RefCell::new(None) };
}
#[cfg(test)]
thread_local! {
    static TEST_NOW: Cell<Option<Instant>> = const { Cell::new(None) };
    static TEST_CLOCK_READS: Cell<usize> = const { Cell::new(0) };
}
fn diagnostic_now() -> Instant {
    #[cfg(test)]
    if let Some(now) = TEST_NOW.with(Cell::get) {
        TEST_CLOCK_READS.with(|reads| reads.set(reads.get() + 1));
        return now;
    }
    Instant::now()
}

fn with_sink(f: impl FnOnce(&Sink, Instant)) {
    {
        let local = LOCAL_CAPTURE.with(|s| s.borrow().clone());
        if let Some(s) = local {
            if let Some(now) = s.accepting(diagnostic_now) {
                f(&s, now);
            }
            return;
        }
    }
    if let Some(s) = SINK.get()
        && let Some(now) = s.accepting(diagnostic_now)
    {
        f(s, now);
    }
}
pub fn enabled() -> bool {
    let mut enabled = false;
    with_sink(|_, _| enabled = true);
    enabled
}
pub fn emit(code: Code, context: Context, flags: u16, value: u64) {
    with_sink(|s, now| s.push(code, context, flags, value, now));
}
/// CaptureMiss flag bits (documented in docs/input-diagnostics.md). Snapshot facts are labelled by sample time;
/// 13/14/15 mean the readiness bits are NOT known (never read as "clear").
pub mod miss {
    pub const REVISION_PENDING: u16 = 1 << 0;
    pub const OUTPUT_INFLIGHT: u16 = 1 << 1;
    pub const JOB_INFLIGHT: u16 = 1 << 2;
    pub const REQUIRED_WAITING: u16 = 1 << 3;
    pub const STATUS_SENDING: u16 = 1 << 4;
    pub const CLEARS_PENDING: u16 = 1 << 5;
    pub const QUARANTINED: u16 = 1 << 6;
    pub const OVERFLOW: u16 = 1 << 7;
    pub const PARTIAL: u16 = 1 << 8;
    pub const NOT_CONTINUOUS: u16 = 1 << 9;
    pub const OPTIONAL_REPLY_OUTSTANDING: u16 = 1 << 10;
    pub const NO_EXHAUSTED_READ_IN_WINDOW: u16 = 1 << 11;
    pub const EPOCH_MISMATCH: u16 = 1 << 12;
    pub const UNKNOWN: u16 = 1 << 13;
    pub const LOCK_BUSY: u16 = 1 << 14;
    pub const SAMPLE_IDENTITY_MISMATCH: u16 = 1 << 15;
}
/// AIDEV-NOTE: native-I/O diagnostics (enter-native-io-diagnostics). One record, explicit extras; never
/// mutates an already-emitted record. Read-only: nothing here feeds control decisions.
pub fn emit_extra(code: Code, context: Context, flags: u16, value: u64, extra: [Option<u64>; 3]) {
    with_sink(|s, now| s.push_extra(code, context, flags, value, extra, now));
}
/// Microseconds of `at` since the active sink's origin; None when disabled/expired, unknown, or pre-origin
/// (never saturated to 0).
pub fn origin_us(at: Option<Instant>) -> Option<u64> {
    let mut out = None;
    with_sink(|s, _| {
        out = at
            .filter(|at| *at >= s.start)
            .map(|at| at.duration_since(s.start).as_micros().min(u64::MAX as u128) as u64);
    });
    out
}
/// Duration in µs, None if unknown or backward.
pub fn span_us(from: Option<Instant>, to: Option<Instant>) -> Option<u64> {
    match (from, to) {
        (Some(a), Some(b)) if b >= a => {
            Some(b.duration_since(a).as_micros().min(u64::MAX as u128) as u64)
        }
        _ => None,
    }
}
/// Reversible signed encoding for a device error code: zig-zag (0->0, -1->1, 1->2, -2->3 ...).
pub fn zigzag(code: i64) -> u64 {
    ((code << 1) ^ (code >> 63)) as u64
}
pub fn unzigzag(v: u64) -> i64 {
    ((v >> 1) as i64) ^ -((v & 1) as i64)
}
pub fn current(code: Code, flags: u16, value: u64) {
    if enabled() {
        CONTEXT.with(|c| emit(code, c.get(), flags, value));
    }
}
pub(crate) fn lost() {
    with_sink(|s, _| {
        s.dropped.fetch_add(1, Ordering::Relaxed);
    });
}
/// Counts native read progress, explicitly NOT proof of a physical edge.
pub(crate) fn read_progress(empty: bool) {
    with_sink(|s, _| {
        if empty { &s.empty_reads } else { &s.reports }.fetch_add(1, Ordering::Relaxed);
    });
}
pub struct Scope(Option<Context>);
impl Drop for Scope {
    fn drop(&mut self) {
        if let Some(old) = self.0 {
            CONTEXT.with(|c| c.set(old));
        }
    }
}
pub fn scope(context: Context) -> Scope {
    Scope(enabled().then(|| CONTEXT.with(|c| c.replace(context))))
}

/// A typed phase receipt. Error propagation keeps its original error and behavior.
pub struct Attempt {
    context: Context,
    phase: Code,
    complete: bool,
}
impl Attempt {
    pub fn new(context: Context) -> Self {
        let mut attempt = Self {
            context,
            phase: Code::StateValidate,
            complete: false,
        };
        attempt.phase(Code::StateValidate);
        attempt
    }
    pub fn phase(&mut self, phase: Code) {
        self.phase = phase;
        emit(phase, self.context, 0, 0);
    }
    pub fn finish(&mut self) {
        self.complete = true;
    }
}
impl Drop for Attempt {
    fn drop(&mut self) {
        if !self.complete {
            emit(Code::StateRejected, self.context, self.phase as u16, 0);
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Access {
    Granted,
    Denied,
    Unknown,
    Unsupported,
}
trait Permissions {
    fn listen(&self) -> Access;
    fn post(&self) -> Access;
}
fn listen_access(raw: Option<std::ffi::c_int>) -> Access {
    match raw {
        Some(0) => Access::Granted,
        Some(1) => Access::Denied,
        Some(_) => Access::Unknown,
        None => Access::Unsupported,
    }
}
#[cfg(not(test))]
struct Native;
#[cfg(not(test))]
impl Permissions for Native {
    fn listen(&self) -> Access {
        #[cfg(target_os = "macos")]
        {
            #[link(name = "IOKit", kind = "framework")]
            unsafe extern "C" {
                fn IOHIDCheckAccess(request: std::ffi::c_int) -> std::ffi::c_int;
            }
            // SDK IOHIDLib.h: ListenEvent=1, Granted=0, Denied=1, Unknown=2.
            // Check only, in this process. Never request access or open a handle.
            listen_access(Some(unsafe { IOHIDCheckAccess(1) }))
        }
        #[cfg(not(target_os = "macos"))]
        {
            listen_access(None)
        }
    }
    fn post(&self) -> Access {
        #[cfg(target_os = "macos")]
        {
            #[link(name = "CoreGraphics", kind = "framework")]
            unsafe extern "C" {
                fn CGPreflightPostEventAccess() -> bool;
            }
            if unsafe { CGPreflightPostEventAccess() } {
                Access::Granted
            } else {
                Access::Denied
            }
        }
        #[cfg(not(target_os = "macos"))]
        {
            Access::Unsupported
        }
    }
}
fn preflight(enabled: bool, permissions: &impl Permissions) {
    if !enabled {
        return;
    }
    let listen = match permissions.listen() {
        Access::Granted => Code::ListenGranted,
        Access::Denied => Code::ListenDenied,
        Access::Unknown => Code::ListenUnknown,
        Access::Unsupported => Code::Unsupported,
    };
    emit(listen, Context::default(), 1, 0);
    let post = match permissions.post() {
        Access::Granted => Code::PostAllowed,
        Access::Denied => Code::PostDenied,
        Access::Unknown | Access::Unsupported => Code::Unsupported,
    };
    emit(post, Context::default(), 2, 0);
}

/// Call only at daemon startup, before constructing any input/display/native owner.
/// Diagnostic failure must never turn into a new startup/admission gate.
pub fn startup() {
    if std::env::var_os("BECKON_INPUT_DIAGNOSTICS").as_deref() != Some(std::ffi::OsStr::new("1")) {
        return;
    }
    let Some(sink) = install(&SINK) else {
        return;
    };
    // Keep native queries unreachable from the offline test runner even if its
    // environment accidentally includes the opt-in variable.
    #[cfg(not(test))]
    preflight(true, &Native);
    let writer = std::thread::Builder::new()
        .name("input-diagnostic-writer".into())
        .spawn(move || {
            let _stop = WriterStop(sink.clone());
            use std::os::fd::AsFd;
            // AIDEV-NOTE:120s bounds capture production, not OS write lifetime.
            // At most this one writer/duplicated FD may remain stranded until
            // process exit. No producer waits/joins or retries this installation.
            // The shared output destination can also stall ordinary error writes;
            // duplicating the FD avoids only Rust's process-global stderr lock.
            let Ok(fd) = std::io::stderr().as_fd().try_clone_to_owned() else {
                sink.active.store(false, Ordering::Relaxed);
                return;
            };
            let mut stderr = std::fs::File::from(fd);
            if writeln!(
                stderr,
                "beckon-input-v1 start pid={} version={} duration_s=120 capacity=256 rate=128",
                std::process::id(),
                env!("CARGO_PKG_VERSION")
            )
            .is_err()
            {
                return;
            }
            loop {
                std::thread::sleep(Duration::from_secs(1));
                // No diagnostic mutex is held during potentially blocked stderr I/O.
                if drain_to(&sink, &mut stderr).is_err() {
                    return;
                }
                if writeln!(
                    stderr,
                    "beckon-input-v1 counts dropped={} reports={} empty_reads={} end={}",
                    sink.dropped.load(Ordering::Relaxed),
                    sink.reports.load(Ordering::Relaxed),
                    sink.empty_reads.load(Ordering::Relaxed),
                    sink.start.elapsed() >= LIFETIME
                )
                .is_err()
                {
                    return;
                }
                if sink.start.elapsed() >= LIFETIME {
                    sink.active.store(false, Ordering::Relaxed);
                    return;
                }
            }
        });
    if writer.is_err()
        && let Some(sink) = SINK.get()
    {
        sink.active.store(false, Ordering::Relaxed);
    }
}
fn write_record(w: &mut impl Write, r: Record) -> std::io::Result<()> {
    let line = format!(
        "beckon-input-v1 us={} code={:?} epoch={:?} frontier={:?} control={} slot={} flags={} value={} extra={:?}\n",
        r.elapsed_us,
        r.code,
        r.context.epoch,
        r.context.frontier,
        r.context.control,
        r.context.slot,
        r.flags,
        r.value,
        r.extra
    );
    w.write_all(line.as_bytes())
}
/// Test/decoder access to the exact production line format.
#[doc(hidden)]
pub fn write_record_for_tests(w: &mut impl Write, r: Record) -> std::io::Result<()> {
    write_record(w, r)
}
fn drain_to(sink: &Sink, w: &mut impl Write) -> std::io::Result<()> {
    for record in sink.drain() {
        write_record(w, record)?;
    }
    Ok(())
}

/// Explicit Rust-only, thread-local collector of the same bounded typed observations.
/// Available in every profile so binary/integration callers observe the linked
/// library's actual hooks. Never installs/restarts the process writer, queries
/// Native, changes env or mutates input/control state. No raw/text payload channel.
/// The collector shadows process observations on this thread until dropped and
/// is thread-affine so its Drop cannot detach a different thread's collector.
pub struct Capture {
    sink: Arc<Sink>,
    owner: std::marker::PhantomData<std::rc::Rc<()>>,
}
impl Capture {
    pub fn start() -> Self {
        let sink = Arc::new(Sink::new(Instant::now()));
        LOCAL_CAPTURE.with(|s| assert!(s.replace(Some(sink.clone())).is_none()));
        Self {
            sink,
            owner: std::marker::PhantomData,
        }
    }
    pub fn records(&self) -> Vec<Record> {
        self.sink.drain()
    }
    pub fn dropped(&self) -> u64 {
        self.sink.dropped.load(Ordering::Relaxed)
    }
    /// The monotonic origin of every `us`/timestamp in this capture.
    pub fn origin(&self) -> Instant {
        self.sink.start
    }
    pub fn with_blocked_writer<T>(&self, f: impl FnOnce() -> T) -> T {
        // Queue-lock contention only; this does not model a stalled OS write.
        let _lock = self.sink.buffer.lock().unwrap();
        f()
    }
}
impl Drop for Capture {
    fn drop(&mut self) {
        LOCAL_CAPTURE.with(|s| {
            s.replace(None);
        });
    }
}

/// Decoded grace-expiry group (see docs/input-diagnostics.md). Timestamps share the
/// capture origin, in microseconds; `None` is unknown, never zero. `complete` is false
/// for any partial/misordered group, which is then inconclusive.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ExpiryTiming {
    pub complete: bool,
    pub control: u16,
    /// Known only with a coherent current entry; `None` is unknown, never a number.
    pub current_turn: Option<u64>,
    /// Known only for a coherent completed turn that returned before the current entry.
    pub previous_turn: Option<u64>,
    /// Outcome of releasing THIS CONTROL'S ownership claim at expiry: `Some(true)` the
    /// claim was released (its output is no longer down), `Some(false)` the up attempt
    /// failed and cleanup debt is pending. NOT proof of a posted OS key-up: a chord shared
    /// with another owner is only reference-decremented. Only typed `PosterSuccess` (flags
    /// 0) proves a successful poster up call, and nothing here proves OS/app receipt.
    pub ownership_released: Option<bool>,
    pub cleanup_pending: bool,
    pub current_entry: Option<u64>,
    pub previous_entry: Option<u64>,
    pub previous_body_end: Option<u64>,
    pub previous_wake: Option<u64>,
    pub previous_return: Option<u64>,
    pub anchor: Option<u64>,
    pub deadline: Option<u64>,
    pub recovery_blocked: u16,
    pub hard_generation: Option<u64>,
    pub drain_at: Option<u64>,
    pub drain_frontier: Option<u64>,
}
/// Groups `ExpiryTurn`, `ExpiryEpisode`, `ExpiryOwner` records sharing one emission.
pub fn decode_expiry(records: &[Record]) -> Vec<ExpiryTiming> {
    let mut out = vec![];
    let mut i = 0;
    while i < records.len() {
        let r = records[i];
        if !matches!(
            r.code,
            Code::ExpiryTurn | Code::ExpiryEpisode | Code::ExpiryOwner
        ) {
            i += 1;
            continue;
        }
        let group = records.get(i..i + 3);
        let same = |x: &Record| x.elapsed_us == r.elapsed_us && x.context == r.context;
        match group {
            Some([t, e, o])
                if t.code == Code::ExpiryTurn
                    && e.code == Code::ExpiryEpisode
                    && o.code == Code::ExpiryOwner
                    && same(e)
                    && same(o) =>
            {
                out.push(ExpiryTiming {
                    complete: true,
                    control: t.context.control,
                    current_turn: (t.flags & 1 == 1).then_some(t.value),
                    previous_turn: (e.flags & 0x8000 != 0).then_some(e.value),
                    ownership_released: Some(t.flags & 2 != 0),
                    cleanup_pending: t.flags & 2 == 0,
                    current_entry: t.extra[0],
                    previous_entry: t.extra[1],
                    previous_body_end: t.extra[2],
                    previous_return: e.extra[0],
                    previous_wake: e.extra[1],
                    anchor: o.extra[0],
                    deadline: o.extra[1],
                    recovery_blocked: e.flags & 0x7fff,
                    hard_generation: e.extra[2],
                    drain_at: o.extra[2],
                    drain_frontier: (o.flags & 1 == 1).then_some(o.value),
                });
                i += 3;
            }
            _ => {
                out.push(ExpiryTiming {
                    complete: false,
                    control: r.context.control,
                    ..Default::default()
                });
                i += 1;
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn diagnostics_d1_one_shot_installation_cannot_replace_an_expired_or_stranded_writer_sink() {
        let slot = Arc::new(OnceLock::new());
        let winners: Vec<_> = (0..8)
            .map(|_| {
                let slot = slot.clone();
                std::thread::spawn(move || install(&slot))
            })
            .collect();
        let installed: Vec<_> = winners
            .into_iter()
            .filter_map(|w| w.join().unwrap())
            .collect();
        assert_eq!(
            installed.len(),
            1,
            "only one caller can reach permission queries/writer spawn"
        );
        let sink = slot.get().unwrap();
        assert!(Arc::ptr_eq(sink, &installed[0]));
        let original_start = sink.start;
        assert!(
            sink.accepting(|| original_start + Duration::from_secs(121))
                .is_none()
        );
        for _ in 0..8 {
            assert!(install(&slot).is_none());
        }
        assert!(Arc::ptr_eq(slot.get().unwrap(), sink));
        assert_eq!(slot.get().unwrap().start, original_start);
        assert!(
            sink.accepting(|| panic!("inactive sink cannot read a clock"))
                .is_none()
        );
    }
    #[test]
    fn diagnostics_d1_expiry_precedes_queue_contention_and_context_restores_without_new_capture() {
        let capture = Capture::start();
        let start = capture.sink.start;
        TEST_NOW.with(|now| now.set(Some(start)));
        let outer = scope(Context {
            control: 3,
            ..Default::default()
        });
        TEST_NOW.with(|now| now.set(Some(start + Duration::from_secs(121))));
        {
            let _writer_queue = capture.sink.buffer.lock().unwrap();
            emit(Code::ActorKey, Context::default(), 0, 0);
            read_progress(true);
            read_progress(false);
            lost();
        }
        assert_eq!(capture.dropped(), 0);
        assert_eq!(capture.sink.empty_reads.load(Ordering::Relaxed), 0);
        assert_eq!(capture.sink.reports.load(Ordering::Relaxed), 0);
        let reads = TEST_CLOCK_READS.with(Cell::get);
        {
            let _ignored = scope(Context {
                control: 9,
                ..Default::default()
            });
        }
        CONTEXT.with(|context| assert_eq!(context.get().control, 3));
        drop(outer); // Scope unwind restores old TLS only; it accepts no new capture work.
        CONTEXT.with(|context| assert_eq!(context.get(), Context::default()));
        assert_eq!(TEST_CLOCK_READS.with(Cell::get), reads);
        TEST_NOW.with(|now| now.set(None));
    }
    #[test]
    fn diagnostics_d1_all_producers_expire_at121s_while_writer_is_stalled() {
        use std::sync::mpsc;
        struct Stalled {
            entered: Option<mpsc::Sender<()>>,
            release: mpsc::Receiver<()>,
        }
        impl Write for Stalled {
            fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
                if let Some(entered) = self.entered.take() {
                    entered.send(()).unwrap();
                    // The actual drain/write path cannot perform its post-write
                    // expiry check until the test producer explicitly releases it.
                    let _ = self.release.recv();
                }
                Ok(bytes.len())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                panic!("no producer flush")
            }
        }
        for first_path in 0..9 {
            let capture = Capture::start();
            let start = capture.sink.start;
            TEST_NOW.with(|now| now.set(Some(start)));
            emit(Code::ActorKey, Context::default(), 0, 0);
            let (entered, waiting) = mpsc::channel();
            let (release, gate) = mpsc::channel();
            let sink = capture.sink.clone();
            let writer = std::thread::spawn(move || {
                drain_to(
                    &sink,
                    &mut Stalled {
                        entered: Some(entered),
                        release: gate,
                    },
                )
            });
            waiting.recv_timeout(Duration::from_secs(2)).unwrap();
            TEST_NOW.with(|now| now.set(Some(start + Duration::from_secs(121))));
            let counts = || {
                (
                    capture.sink.empty_reads.load(Ordering::Relaxed),
                    capture.sink.reports.load(Ordering::Relaxed),
                    capture.dropped(),
                )
            };
            let before = counts();
            let invoke = |path| match path {
                0 => read_progress(true),
                1 => read_progress(false),
                2 => lost(),
                3 => emit(Code::ActorKey, Context::default(), 0, 0),
                4 => current(Code::PosterInvoked, 0, 0),
                5 => {
                    let _scope = scope(Context {
                        control: 7,
                        ..Default::default()
                    });
                    CONTEXT.with(|c| assert_eq!(c.get(), Context::default()));
                }
                6 => {
                    assert!(!enabled());
                }
                7 => {
                    let mut attempt = Attempt::new(Context::default());
                    attempt.phase(Code::StatePrepare);
                }
                _ => timing::turn_entry(start),
            };
            invoke(first_path);
            assert_eq!(
                counts(),
                before,
                "path {first_path}: no counter/drop work after the original120s capture lifetime"
            );
            assert!(
                !enabled(),
                "path {first_path}: expiry cannot depend on writer/event progress"
            );
            assert!(!capture.sink.active.load(Ordering::Relaxed));
            let reads = TEST_CLOCK_READS.with(Cell::get);
            for path in 0..9 {
                invoke(path);
            }
            assert_eq!(
                TEST_CLOCK_READS.with(Cell::get),
                reads,
                "inactive paths must not read a clock"
            );
            assert_eq!(counts(), before);
            assert!(capture.records().is_empty());
            release.send(()).unwrap();
            writer.join().unwrap().unwrap();
            TEST_NOW.with(|now| now.set(None));
        }
    }
    #[test]
    fn diagnostics_disabled_does_not_create_a_sink_or_context() {
        assert!(!enabled());
        emit(Code::ActorKey, Context::default(), 0, 0);
        let _scope = scope(Context {
            control: 9,
            ..Default::default()
        });
        current(Code::PosterInvoked, 0, 0);
        assert!(SINK.get().is_none());
        CONTEXT.with(|c| assert_eq!(c.get(), Context::default()));
    }
    #[test]
    fn diagnostics_writer_releases_queue_before_fallible_io() {
        struct Broken<'a>(&'a Sink);
        impl Write for Broken<'_> {
            fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
                assert!(self.0.buffer.try_lock().is_ok());
                self.0
                    .push(Code::ActorKey, Context::default(), 0, 0, Instant::now());
                Err(std::io::ErrorKind::BrokenPipe.into())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                panic!("no control-path flush")
            }
        }
        let sink = Sink::new(Instant::now());
        sink.push(Code::ReadError, Context::default(), 0, 0, Instant::now());
        assert!(drain_to(&sink, &mut Broken(&sink)).is_err());
        assert_eq!(sink.drain().len(), 1);
    }
    #[test]
    fn diagnostics_queue_contention_capacity_rate_and_expiry_are_bounded() {
        let at = Instant::now();
        let s = Sink::new(at);
        let lock = s.buffer.lock().unwrap();
        s.push(Code::ReadError, Context::default(), 0, 0, at);
        drop(lock);
        assert_eq!(s.dropped.load(Ordering::Relaxed), 1);
        for second in 0..3 {
            for _ in 0..200 {
                s.push(
                    Code::ActorKey,
                    Context::default(),
                    0,
                    0,
                    at + Duration::from_secs(second),
                );
            }
        }
        assert_eq!(s.buffer.lock().unwrap().records.len(), CAPACITY);
        assert_eq!(s.dropped.load(Ordering::Relaxed), 601 - CAPACITY as u64);
        s.drain();
        s.push(Code::ActorKey, Context::default(), 0, 0, at + LIFETIME);
        assert!(s.drain().is_empty());
    }
    #[test]
    fn diagnostics_preflight_is_observation_only_fake_order_and_no_query_when_off() {
        assert_eq!(listen_access(Some(0)), Access::Granted);
        assert_eq!(listen_access(Some(1)), Access::Denied);
        assert_eq!(listen_access(Some(2)), Access::Unknown);
        assert_eq!(listen_access(Some(99)), Access::Unknown);
        assert_eq!(listen_access(None), Access::Unsupported);
        struct Fake(std::cell::RefCell<Vec<u8>>, Access);
        impl Permissions for Fake {
            fn listen(&self) -> Access {
                self.0.borrow_mut().push(1);
                self.1
            }
            fn post(&self) -> Access {
                self.0.borrow_mut().push(2);
                self.1
            }
        }
        for (access, listen, post) in [
            (Access::Granted, Code::ListenGranted, Code::PostAllowed),
            (Access::Denied, Code::ListenDenied, Code::PostDenied),
            (Access::Unknown, Code::ListenUnknown, Code::Unsupported),
            (Access::Unsupported, Code::Unsupported, Code::Unsupported),
        ] {
            let capture = Capture::start();
            let fake = Fake(Default::default(), access);
            preflight(false, &fake);
            assert!(fake.0.borrow().is_empty());
            assert!(capture.records().is_empty());
            preflight(true, &fake);
            assert_eq!(*fake.0.borrow(), [1, 2]);
            assert_eq!(
                capture.records().iter().map(|r| r.code).collect::<Vec<_>>(),
                [listen, post]
            );
        }
    }
    #[test]
    fn native_io_decoder_fixture_records() {
        let context = Context {
            epoch: Some(TransportEpoch {
                actor: 12,
                connection: 3,
                selector: 4,
            }),
            frontier: Some(7),
            control: 8,
            slot: 0,
        };
        let cases = [
            (
                Code::ActorWrite,
                (10 << 6) | (1 << 5),
                [Some(330_000), Some(30_000), Some(7)],
            ),
            (
                Code::ActorWrite,
                (2 << 6) | (1 << 5) | (1 << 3) | 1,
                [Some(60_000), Some(30_000), Some(7)],
            ),
            (
                Code::CaptureMiss,
                1 | 2 | 4 | (1 << 11),
                [Some(1_300_000), Some(1_299_000), Some(7)],
            ),
            (
                Code::CaptureMiss,
                (1 << 13) | (1 << 14),
                [Some(1_300_000), None, None],
            ),
            (
                Code::DeviceReplyError,
                1 | (1 << 4),
                [Some(1_000), Some(0), Some(7)],
            ),
            (
                Code::DeviceReplyError,
                2 | (1 << 3) | (1 << 4),
                [Some(2_000), Some(zigzag(-42)), Some(7)],
            ),
            (Code::DeviceReplyError, 1, [None, None, Some(7)]),
        ];
        let mut bytes = Vec::new();
        for (code, flags, extra) in cases {
            write_record(
                &mut bytes,
                Record {
                    code,
                    context,
                    flags,
                    value: 19,
                    elapsed_us: 42,
                    extra,
                },
            )
            .unwrap();
        }
        let text = String::from_utf8(bytes).unwrap();
        assert_eq!(text.lines().count(), 7);
        assert!(text.contains("Some(0)"));
        assert!(text.contains("None"));
        print!("{text}");
    }
    #[test]
    fn diagnostics_payload_has_no_text_channel_and_writer_runs_after_enqueue() {
        let capture = Capture::start();
        let context = Context {
            control: 1,
            slot: 16,
            frontier: Some(7),
            epoch: None,
        };
        {
            let _scope = scope(context);
            current(Code::PosterInvoked, 1, 0);
        }
        let records = capture.records();
        assert_eq!(records[0].context, context);
        let mut bytes = Vec::new();
        write_record(&mut bytes, records[0]).unwrap();
        assert!(std::mem::size_of::<Record>() <= 128);
        let text = String::from_utf8(bytes).unwrap();
        assert!(text.contains("PosterInvoked"));
        for secret in [
            "AG16", "ctrl", "pane_id", "session", "argv", "password", "/Users/",
        ] {
            assert!(!text.contains(secret));
        }
    }
}
