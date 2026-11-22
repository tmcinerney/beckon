# Opt-in input-path capture

`BECKON_INPUT_DIAGNOSTICS=1` on the **daemon's own environment** enables one
120-second **capture-production** window at startup. It is off otherwise. This is an observation aid,
not a permission doctor, a control fix, or a reason to launch a second daemon.
No request/prompt API is added. Startup queries listening/posting access in that
same process before constructing any display/input owner; results do not gate
actions. Normal device opening still follows the existing daemon behavior.
Startup permission records carry flags1 (listen) or2 (post); posting-time preflight
observations carry flags0 and do not perform an additional query.

The `beckon-input-v1` stderr lines go to the service's existing error destination.
Start includes PID and compiled package version; retain the exact binary SHA/CDHash
and source patch externally. A new instrumentation image has a new identity:
its permissions say nothing retrospectively about an older failed image.

Records are fixed typed codes/numbers: original Actor epoch/frontier, frontend
record sequence (also named `frontier`), controller/State **batch frontier**, and
one-based device-local configured control ordinal (BTreeMap key ordering). The
frontend `Decoded` value is that ordinal; Actor slot is restricted to AG6–18 or
zero/unknown. Join by epoch, frontier range and ordinal, not by text/owner. Legacy
non-Actor devices have no epoch; their ordinals alone do not identify a device.
No event DTO, protocol or capability is changed. Poster records inside synchronous
controller dispatch inherit its context; deferred cleanup has only control ordinal,
not a fabricated physical sequence. Reset-driven held-output and pending-pulse
cleanup each use a fresh known-control scope, with epoch/frontier/slot unset even
under another edge's outer scope, and tag actual CleanupPending/CleanupSuccess.
Navigation completion joins by numeric job ID.

`ControllerAccepted` means handed successfully to the existing Switches state
machine, not proof of output or navigation. Flags (bit0 first): clean, continuous,
admitted, capture sample present, ambiguous, original deadline expired, pressed,
already held, binding, timed gesture, navigation active, partial frame. `value`
bits: recorded input failure, drained, continuous batch, raw budget exhausted,
threshold release, opposing timed edges, epoch matches, backwards frontier.
`StateRejected.flags` is the internal Code ordinal of the last entered phase;
the preceding State phase and more specific reason records explain the rejection.
Poster success proves the API returned, not receiving-app acknowledgement.
Capture failure records are restricted to an existing pending timed gesture, not
idle capture polling. They identify expiry, invalid evidence, claim rejection or
the actual not-advanced branch. `CaptureNotAdvanced` flags show navigation active
(bit0) and valid prefix (bit1); the value is the original request sequence. With
flags2, consume did not succeed, but its detailed internal rejection is not claimed.

`counts` reports cumulative **diagnostic** drops, nonempty Actor-loop native reports
and empty Actor-loop native reads once/s (not discovery/probe traffic). Neither raw
I/O counter is proof of a keypress. ActorKey is
a recognized HID-notification receipt, not admission. All payloads exclude raw
reports/JSON, ordinary key/chord contents, arbitrary error strings, titles,
owners, paths and argv. Existing ordinary error logs are separate and unchanged;
do not share their unfiltered contents as if covered by this payload policy.

Producers never format/write/wait: preallocated256-record queue, try-lock/drop,
128 records per one-second window. Every event/counter/read-progress/drop/context
entry checks the original120s lifetime independently of writer progress, before
accepting diagnostic work. Expiry latches inactive; later calls read no clock.
Unwinding an older scope only restores prior local context; it accepts no new work.

At most one sink and one writer/duplicated stderr descriptor are installed per
daemon process. Expiry, writer errors or repeated startup calls never restart or
renew them. The writer drains at most256 records off the control threads, holding
neither the queue nor Rust's global stderr lock during I/O. Queue plus drain memory
is bounded; diagnostic producers never wait for the writer.

**120s does not guarantee writer/thread/FD retirement.** Parent explicitly accepts
that one OS-blocked stderr writer and its duplicated descriptor may remain until
daemon exit. Already accepted records may be written after the production window.
Normal completed output can exit; a stalled output destination cannot be safely
cancelled here. The shared destination may also stall ordinary error writes;
duplicating a descriptor avoids only Rust's global stderr lock, not OS backpressure.
There is no unsafe cancellation, shared-FD flag change, producer join/flush, retry,
extra logger process or diagnostic IPC. Missing start/end or nonzero diagnostic
drops make the capture **incomplete/inconclusive**, not proof that an input stage
was never reached. This is a bounded resource policy, not a fixed blocking writer.

## Rust-only local collection across build profiles

The doc-hidden Rust module also exposes an explicit scoped `Capture` collector in
all build profiles. This lets binary/integration tests observe the **same linked
library hooks** in release as in debug, with plain `cargo test --release --all-targets`:
no feature, profile override, duplicate module/sink, or skipped diagnostic test.

Only trusted in-process Rust code can call it; this is not CLI/IPC/config or control
authority. Its private bounded typed sink observes the calling thread only. Starting
it never queries Native, starts/restarts the process writer, changes env, injects
input or mutates control/ledger/posting decisions. Draining reads its own records;
the queue-contention helper holds only that local diagnostic queue, not a device or
control lock. Fake-clock support remains unit-test-only. No local capture is started
by the daemon: the empty TLS check adds no capture, allocation, diagnostic clock,
output or permission query on its default-off path. The bounded TLS/CPU check is not
a zero-overhead or native timing guarantee. Process capture opt-in/lifetime and the
accepted single stranded-writer/FD limitation above are unchanged.
The collector is thread-affine (not Send/Sync) and must be dropped on its originating
thread. While explicitly held, it diverts that thread's diagnostic observations into
its local queue rather than the process writer; after Drop the original process sink
is selected again, without resetting its deadline. Nested local collectors are not
supported. None of these Rust-only opt-ins are invoked by normal daemon startup.

## C2: bounded admission timing snapshots

This extends only the private typed diagnostic stream, not a runtime DTO, wire
protocol or capture capability. It does not change the5ms requested wake,10ms lease,
50ms watchdog, request placement, original observation authority or admission rules.
No journal value is read by the control path.

The fixed journal covers the **first eight sorted configured device IDs**; only
Actor-backed devices populate their slots. Non-Actor IDs still count toward that
limit. Unsupported slots increment diagnostic drops when an enabled hook tries to
use them; they do not silently claim coverage. Each slot overwrites one last request
tuple, with its issuing turn, first subsequent main entry, actual last Ready for
that request, last consumed original observation and typed outcome. There is one
last-completed State-turn tuple plus current phase scalars. No per-request history,
unbounded device map or additional writer is created.

Only an ordinary newly-pressed quarantined Actor control requests a snapshot. There
are **at most four attempted episodes per slot per capture**, at least1s apart,
including dropped attempts. Epoch/loss resets do not replenish these caps. There
is no output for every5ms request. A known snapshot is six adjacent records with
the same context and emission `us`, enqueued atomically or dropped together under
the existing128/s and256-queue limits. Maximum timing output is192 records across
eight slots over the whole120s capture, not192/s. An unknown snapshot uses one
record under the same caps. Unrelated event records still share the original rate.

Each record has `extra=[Option<u64>;3]`. All timestamp numbers use the **same Sink
startup monotonic origin** as `us`, in microseconds; `None` is absent/unknown, not
timestamp zero. `us` is emission time, not request or input observation time.

| Code | `value` | Three `extra` fields, in order |
| --- | --- | --- |
| `TimingRequest` | original request sequence | requested_at, not_before, expires_at |
| `TimingReady` |1 no Ready retained;2 actual Ready retained | observed_at, lease_until, last consumed original observed_at |
| `TimingIssue` | issuing main-turn sequence | entry, body-end before request hook, return-boundary timestamp |
| `TimingWake` | current main-turn sequence | issuing turn's requested wake, first actual subsequent entry, current entry |
| `TimingAdmission` | last outcome ordinal | this admission decision time, last completed turn's entry, its body-end |
| `TimingReturn` | last completed main-turn sequence | its return-boundary timestamp, its requested wake, last outcome time |

Outcome ordinals:0 unknown,1 pending,2 expired,3 no Ready observed by controller,
4 invalid,5 claim rejected,6 consumed,7 consume rejected,8 input lost,9 request
rejected. `TimingAdmission.flags` is1 for claimed evidence invalidated after claim;
for consume rejection its bits are navigation-active and valid-prefix, respectively.
These record the branch actually taken, not a conjectured endpoint reason. The
snapshot precedes any successful consume later in that same turn; pending therefore
does not prove that the later consume failed. Last consumed time is diagnostic only.

`Context.epoch` carries the original Actor/connection/selector identity. Request
sequence, State-turn sequence and physical batch `Context.frontier` are distinct
identifiers even when their numeric values happen to coincide. All six records
inherit the failed control's ordinal and physical frontier; no synthetic input
frontier is assigned to a request. The return marker is the existing final clock
sample immediately before wake calculation/return, not an OS callback-exit trace.
First-next-entry and current-entry differ when a request survives multiple turns.

`TimingUnknown` replaces the group if request/epoch/phase history is incomplete.
Its `extra` is `[None,None,admission_time]`; `value` is the retained typed outcome
(possibly unknown). Flags bits: epoch mismatch, journal generation lost, no request,
incomplete turn phases. Missed journal updates increment drops and a loss generation;
the next successful edit invalidates dependent request/Ready/consumed/turn history
before recovery. A later request cannot conceal a missed entry. Epoch changes and
input resets clear prior request/Ready/consumed history; stale Ready callbacks
cannot attach to a different request or Actor.

Ready is copied **where the actual Actor creates Ready**, before endpoint expiry or
output can clear it. A diagnostic copy cannot claim, renew, consume or revalidate
capture evidence. Value1 means no Ready creation was retained as of the snapshot,
not proof that hardware never became Ready; concurrent missing hooks or nonzero
drops make absence inconclusive. Native scheduling and instrumentation overhead
are not eliminated. Tests distinguish own-turn expiry, late callback and never-Ready
with fake clocks; those experiments are not live timing measurements.

All journal edits share the existing queue mutex through try-lock only. The journal
is fixed-size; groups are built on the stack and extend only preallocated capacity.
Off/inactive hooks do not read a diagnostic clock, lock or allocate; enabled expiry
is checked before any lock, independently of a stalled writer. Existing queue/drain,
single potentially stranded writer/FD, privacy and no-control-authority contracts
remain unchanged. Read this with cumulative drops and the complete start/end window,
not as a standalone proof from an isolated timing line.

## Hold-grace expiry timing (diagnostic only)

Emitted **only** when an opted-in `hold_grace_ms` episode expires while that Hold
control still owns posted output, i.e. the expiry actually ATTEMPTS the up
(`expire_episode`). The outcome is read back after the attempt: `ExpiryTurn.flags`
bit1 set = THIS control's ownership claim was released (its output is no longer
down); clear = the up attempt was denied/failed and cleanup debt is pending. Bit1 is
NOT a posted OS key-up: the system emitter reference-counts a chord shared by several
owners, so releasing one claim posts nothing while another owner still holds it. Only
an adjacent typed `PosterSuccess` with flags 0 proves a successful poster up call, and
no record proves OS or application receipt (the existing `CleanupPending` record and debt retry apply;
a later successful retry is not an expiry release and emits no group). Recovered
episodes, physical releases, already-released controls, hard cleanup and default-off
controls emit nothing.
Three adjacent records share one emission `us` and context (epoch, one-based control
ordinal); they are enqueued together or all dropped under the existing128/s and
256-queue limits. A missing or reordered member makes the group inconclusive.
Times use the Sink origin in microseconds; `None` is unknown, never zero.

| Code | `value` | `flags` | Three `extra` fields, in order |
| --- | --- | --- | --- |
| `ExpiryTurn` | current State-turn id if bit0 | bit0 id known, bit1 ownership released | current entry, previous turn entry, previous turn body-end |
| `ExpiryEpisode` | previous State-turn id if bit15 | bits0-5 blocked gates, bit15 previous known | previous return, previous requested wake, latest hard generation |
| `ExpiryOwner` | latest drain frontier (if flag1) | 1 drain present | ORIGINAL episode anchor, its deadline, latest drain time |

Blocked bits: 0 tainted, 1 no coherent drain, 2 drain not newer than anchor (or in
the future), 3 drain frontier below the episode boundary, 4 main not applied through
the drain frontier, 5 hard generation unknown/changed. They are a read-only
snapshot at expiry time, not the reason recovery failed on any earlier turn.

Turn ids are identities only when known: the current id requires a coherent current
entry, the previous id requires a completed turn WITH its own entry that returned at
or before the current entry. Otherwise the presence bit is clear, the `value` is not
an id, and decoders yield `None`; adjacency may be inferred only from two known ids.
`complete` means all three records are present, not that turn chronology is known.
Expiry runs inside the current turn before its return; a missed journal edit clears
the previous turn and its timestamps to `None`. `current entry - previous wake` large
means the turn entered late relative to its requested wake (OS wake, other run-loop
work or anything outside `State::step`); `previous body-end - previous entry` large
means that turn's own body ran long. Neither identifies the cause inside that span.
Turn ids, request sequences and physical frontiers are distinct identifiers.

## Enter decision and native I/O records (diagnostic only)

These four codes extend the same opt-in 120 s stream. They are appended after `ExpiryOwner` in this order, so every
earlier code keeps its ordinal: `TimingCancel`, `ActorWrite`, `CaptureMiss`, `DeviceReplyError`. All share the
existing 128 records/s and 256-record queue with every other record, use try-lock only, and are dropped (counted)
rather than waited for. None of them is read by any control, capture, watchdog or cleanup path. Times in `extra` are
microseconds from the capture origin (`us` origin) unless stated; `None` is unknown and is never written as `0`.
A timestamp before the origin, or a backward interval, is `None`.

### `TimingCancel`

A TapHoldChords gesture was cancelled with no output. `control` = one-based control ordinal. `flags` = 0: the
decision window D+10 ms elapsed without a covering capture proof; 1: a hard input fault (changed hard generation)
invalidated the held gesture, `value` = that generation. Any other `flags` value is undefined (report as unknown).

### `ActorWrite`

One terminal record per Creator command write: the lighting `v.oai.rgbcfg`/`v.oai.thstatus` commands, the
`device.status` request and the shutdown clear. It is never emitted per 64-byte report.

- `value` = the command's RPC id. Context = the command's ORIGINAL epoch and the owner's current frontier.
- `extra` = [command write span µs, maximum single write-call µs, ORIGINAL revision].
  - *Write span* = first attempted report's call start to last returned call end. It includes reads, scheduling and
    preemption between reports, and excludes waiting for any reply.
  - *Call time* = one `actor_write` entry to return. On macOS this is hidapi `IOHIDDeviceSetReport`, which Apple
    documents as synchronous until the report is issued. It can still include preemption, driver or mutex time; it
    is not wire or device time, and span minus max does not isolate scheduling.
- `flags`:
  - bits 0–2 method: 0 `v.oai.rgbcfg`, 1 `v.oai.thstatus`, 2 `device.status`, 7 other
  - bits 3–4 outcome: 0 complete (every report call returned the full size), 1 failed (a write returned an error or
    short length; the existing `OutputFault` follows), 2 aborted (the command was discarded by an input fault, epoch
    change or shutdown before completing)
  - bit 5 count valid; bits 6–15 the number of report calls that RETURNED (0–1023). Above 1023, bit 5 is clear and the
    count is unknown. Calls that are still blocked or Pending are not counted.
- A native call that never returns produces no record. Absence means unknown, not success.

### `CaptureMiss`

Emitted at most once per TapHoldChords **decision** request, when the controller declares that ACCEPTED request
expired unclaimed. The request is identified by the gesture's original deadline D, not by `not_before`. Background
leases, rejected requests and replaced requests never emit it.

- `value` = the request sequence. Context = the request's epoch and the controller's applied frontier.
- `extra` = [original D µs, readiness-sample time µs, sample revision]. Expiry is D + 10 ms.
- `flags` = owner readiness bits from a **diagnostic snapshot**. The Actor copies the snapshot at existing observation
  points, before and after each output step and at faults; it retains two and the controller uses the latest one taken
  at or before D + 10 ms.
  - The sample has its own time. It may be before D or, when the owner is blocked in a native call, well before.
    **It is not a measurement of the state at D.**
  - Bits:

    | Bit | Meaning |
    | --- | --- |
    | 0 | revision pending (lighting not complete) |
    | 1 | output command in flight |
    | 2 | frame job in flight |
    | 3 | required `device.status` reply awaited |
    | 4 | status request being sent |
    | 5 | clears pending |
    | 6 | owner quarantine |
    | 7 | event overflow |
    | 8 | partial frame |
    | 9 | input not continuous |
    | 10 | an optional lighting reply is outstanding (does NOT block Ready today) |
    | 11 | no exhausted read inside the ORIGINAL request bounds `[not_before, expires_at)` |
    | 12 | epoch mismatch |
    | 13 | UNKNOWN: no usable snapshot; the readiness bits are not known |
    | 14 | the owner state lock was busy |
    | 15 | the snapshot's identity (epoch) did not match the request |

  - When bit 13 is set, a clear bit is NOT evidence that the condition was absent. D and the sequence stay known.

### `DeviceReplyError`

The device answered a Beckon command with an `error`, matched by RPC id (and method when supplied) to the command's
ORIGINAL metadata.

- `value` = the RPC id.
- `flags`: bits 0–2 method (as `ActorWrite`), bit 3 required (`device.status`) vs optional (lighting), bit 4 the code
  field is valid.
- `extra` = [send-complete → original reply receipt µs, encoded error code, ORIGINAL revision].
  - The interval can include scheduling, driver queues and read processing; it is not exact device response time.
  - The code is taken only from an integer `error` or an integer `error.code`. It is zig-zag encoded so the sign is
    reversible: 0→0, −1→1, 1→2, −2→3, and so on. Decode with `(v >> 1) ^ -(v & 1)`.
  - A missing, non-integer or out-of-range code is `None` with bit 4 clear, never 0.
- No message text, payload or unknown method name is ever recorded.
- The existing behaviour is unchanged: an optional error still marks `output_failed`, and a required error still raises
  `BadStatusReply`. This record precedes them.

## Future attended one-press proposal (not automatic authorization)

1. Review/build the exact candidate and retain binary/source identities. Prepare
   rollback; get fresh attendance before replacing the sole working HID owner.
2. For that single candidate handoff only, put `BECKON_INPUT_DIAGNOSTICS=1` in the
   candidate launchd job's `EnvironmentVariables`, keeping the existing stderr
   destination. Do not query from a Swift/Python/helper process, request access,
   change TCC or start a parallel probe.
3. Capture the new PID's start and two permission records. Once startup settles,
   within120s make **one** agreed manual press/release (binding-only first, or the
   mic control instead when isolating posting). Record which configured ordinal
   was pressed and whether it physically worked. Do not infer mic acceptance from
   a binding test. Retain only this PID's diagnostic lines, counters and end.
4. Locate the last proven stage. Denied listening supports a grant hypothesis;
   granted only rules out that simple startup-grant explanation. Unknown remains
   unknown. Receipt without decode points to frontend filters; decoded without
   admission to controller flags; accepted binding without submission to State
   phases; submitted job without success to source outcome; poster invocation
   without success to its typed failure/preflight. No receipt with zero diagnostic
   drops plus report counts still does not prove what hardware sent.
5. For C2 admission failure, retain the complete six-record group (or explicit
   `TimingUnknown`) adjacent to that down, plus its epoch/frontier/ordinal and
   cumulative drops/end. Compare issue body/return against original expiry, requested
   wake against first actual next entry, and actual Ready/lease against admission.
   Ready absent, lost history or missing groups stay unknown; they are not grounds
   for raising the TTL or granting admission. One AG6 binding press/release is the
   minimum future test; it does not exercise or require successful chord posting.
6. Parent decides recovery or the next bounded hypothesis. No automatic repeat,
   regrant, synthetic key, source action, or second candidate launch is prescribed.
