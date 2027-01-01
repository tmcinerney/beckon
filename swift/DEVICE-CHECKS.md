# Test a Creator Micro change without the pad

Run this from the repo root on macOS with Xcode and Swift 6.

```sh
./swift/check-pad
```

The check uses the real Swift service with a simulated Creator Micro 2 Pro.
It works with the pad unplugged and every integration closed. It does not
install an app, open HID, post keystrokes, take focus, use the microphone
or ask for permissions. Logs stay in `swift/.build/check-pad.*/tests.log`.
A missing suite, skipped test or failed assertion fails the command.

Run it during development. The standard simulator tests also run under
[`./swift/check-preview`](README.md#implementation-and-checks), which adds
the full package tests, offscreen UI checks, coverage, concurrent runs,
Thread Sanitizer and local archive verification. The GitHub job counts
XCTest and Swift Testing once and reports line coverage. A repeat
under Thread Sanitizer exercises the same code again. The five opt-in
Rex and Orca tests need live applications or a saved remote computer.
The [physical checklist](#when-to-check-the-actual-pad) covers visible
lights, foreground focus and input delivery.

To check command access in isolation, run
`./swift/run-swift test --filter 'BeckonCommandsTests|AgentCommandTests'`.
These tests use private test sockets, temporary preferences, simulated
agents and an offscreen window. They cover opt-in and revocation, dry runs,
conflicting keys, reconnects, closed agents and saved assignments.
`./swift/check-integrations` repeats the agent workflow with a third-party
sample and all bundled app integrations removed.

## How the check works

[VirtualMicro](Tests/CreatorMicroMonitorTests/DeviceSimulator/VirtualMicro.swift)
replaces the IOKit transport. Reports enter the production callback queue.
The normal decoder, file checks, approval, gestures, bindings, lighting,
timers and shutdown all run. Temporary preferences and a private lease keep
the tests separate from the running app. The simulated Mac records requested
app activations, Rex selections and actual Core Graphics event objects in memory.

[PadFirmware](Tests/CreatorMicroMonitorTests/DeviceSimulator/PadFirmware.swift)
parses the outgoing bytes independently. It tracks its own layer, lighting
overrides and saved-light preview. Tests compare those with the expected
physical switches, service state and action requests. A successful write,
an acknowledgement and a change in the simulated pad are separate observations.

| Check | What would fail |
| --- | --- |
| Bluetooth session | Restoring shortcut permission leaves the mic unavailable, agent taps break dictation, or opening an unlinked editor changes the layer or pulls focus back |
| Wide mic | One order of contact fails, two shortcuts fire, a release is early, or either LED misses red or fails to clear |
| Per-key effects | A user-selected pulse loses its color, speed, brightness or grouping on USB or Bluetooth, or releasing the first switch clears a merged cap |
| Split mic | An unassigned neighbour starts dictation or lights up |
| [Entering an agent layer](Tests/CreatorMicroMonitorTests/DeviceSimulator/PadAgentEntryTests.swift) | No colour requests before a press, a transient missing status stalls lighting, or passing through a layer starts unnecessary reads |
| Bluetooth reconnect | The first confirmed layer sends colours while the simulated preset is still loading, or a reconnect dispatches an action |
| USB with lighting off | Bluetooth agent settings cause USB LED writes, unplug fails to release the held shortcut, or a late release repeats it |
| Agent feedback | The brighter key fails to follow a verified selection, two done agents look identical, an external change is missed with the window closed, or lighting carries across layers |
| Layer changes | Focus during a rapid cycle, feedback loops, launching closed apps, trusting a switch without checking the active layer |
| Transport faults | A delayed reply overwrites a newer light, a missing reply triggers repeated resets, or a truncated request, lost release or reconnect causes replay |
| Permissions and files | A changed layout or revoked posting access still allows an action |

The simulator can drop initial colour commands or acknowledge them while
a preset loads. The tests cover a layer switch and the first layer read
after reconnect. Beckon lets a newly confirmed Bluetooth layer settle for
300 ms before sampling steady agent colours. Physical press and release
feedback can proceed independently. The simulator's 160 ms and 240 ms
preset loads are synthetic. The Beckon interval is a scheduling choice.

For key light updates and resets the simulator returns the form observed
in Input's RPC receipts, `{"result":{},"id":38,"method":"kb.sa.rgb"}`.
Beckon accepts that empty object only with the method name and a matching
outstanding request. An unrelated or missing reply cannot confirm a light.
The Dock test also covers an idle selected agent and a completed neighbour
with the layer backlight off. The assertion checks the commands and replies.
Only a person looking at the pad can verify the LEDs.
Check **Activity → Agent lights on entry** before a press. Record the
layer and keys separately from the latest update and reset. The entry
record stays in memory until a new batch, reconnection or **Clear all**.

One Bluetooth replay models an idle pad that acknowledges two colours
while its keys and ring stay dark. A 181 ms tap on the first key reveals
the second key's stored colour and the device's ring. The test checks that
Beckon requests focus once and sends no new colour for the untouched key
or ring. Work Louder documents a physical key press to wake the Pro and
describes adaptive and fixed sleep in firmware 0.7.0. The saved Input
files in the test setup had no adjustable interval. InputKit documents an
accepted lighting update and provides no command for waking the pad or
reading visible output. The actual idle interval, power state and ability
to restore visible lights from macOS app activation alone remain unverified.
[Creator Micro 2 setup](https://www.worklouder.cc/setup/creator-micro-2) ·
[Firmware 0.7.0 release notes](https://github.com/worklouder/cm-v2-fw-releases/releases/tag/v0.7.0) ·
[InputKit API](https://github.com/worklouder/input-kit/blob/main/docs/API.md)

The Bluetooth tests hold the first reply while another agent colour is
queued. A reply starts a 50 ms interval before the next status. A 250 ms
fallback keeps the queue moving on a silent link. These are scheduling
choices in Beckon. Tests also issue a press and release while a status
is waiting, change layers and deliver a timer from a retired connection.

The model covers Beckon's commands for firmware 0.7.0. It enforces the
subset Beckon should send. See the [wire references](README.md#implementation-and-checks)
and the [firmware notes on Smart Action lighting](https://github.com/uygar/unofficial-worklouder/blob/c12a6e78c8aa03035a6ccccb2681205b931bc3ee/notes/config-and-commands.md#kbsargb-both).
The simulator cannot establish the behavior of a new firmware version.

## Replay and optional local inputs

[PadReplayTests](Tests/CreatorMicroMonitorTests/DeviceSimulator/PadReplayTests.swift)
keeps two attended USB traces as event fields and elapsed milliseconds.
It replays 43 notifications and four disconnect or reconnect events.
Packet framing is reconstructed. Bluetooth uses measured tap and hold
lengths with synthetic timing between presses and small fragments for stress.
The 4.23 s wide hold starts on the observed right switch. The overlap is
synthetic. The optional VoiceInk check holds the shortcut for that duration
on the real clock. The service's own timers also run normally.

One physical hold produced a 54 ms press, a 28 ms gap and a 1,027 ms press.
A tap binding can act on the short part. A full release followed by a new
press differs from repeated down reports on one contact. Keep that trace
when evaluating debounce and compare with deliberate double taps.

All three optional inputs below can be combined. Each works independently.

```sh
./swift/check-pad --input-cache "/path/to/input/devices"
./swift/check-pad --voiceink "/path/to/VoiceInk"
BECKON_TEST_LUA="/absolute/path/to/lua" ./swift/check-pad
```

* **Saved Input layout.** Supply a local `devices` directory containing one
  matching Pro cache. Tests read `keymap.json` and `smart_actions.json` in
  place. The reference has five layers with two mic routes on layer 2 and
  six agent positions on layers 2–4. A mismatch means the recorded scenario
  needs review. Other layouts can be valid. The app has no dependency on
  those names or assignments. Keep private layouts and logs out of Git.
* **VoiceInk.** Supply a local checkout of [VoiceInk 2.30](https://github.com/Beingpax/VoiceInk/tree/baf4556c6d62d70d2f85d4526f39bca26d362c0f)
  or a directory with its four original files listed in [stage](Tools/VoiceInkChecks/stage).
  The runner verifies their checksums and builds a disposable package.
  Beckon mirrors the chosen shortcut without reading VoiceInk’s settings.
  The upstream test monitor and mode handler receive Beckon's events
  through an in-memory tap. A fake recorder distinguishes start and stop
  requests in Push to Talk, Hybrid, Toggle and Double Tap, including slow
  startup and an unplug. No VoiceInk source ships in the app.
* **Rex.** Set `BECKON_TEST_LUA` to an absolute path to a trusted standalone
  Lua interpreter. The focus and status scripts run with a fake Rex server.
  The runner disables discovery of real panes, even if enabled in your shell.

## When to check the actual pad

Do one attended pass after changing firmware, transport, the physical layout,
permissions or the integration. Confirm the reported layer matches the pad.
Enable the reviewed mic binding and press lighting for the current transport.
With VoiceInk running in **Push to Talk**, hold the wide mic until its panel
appears. Check that both LEDs turn red. Release and confirm both lights
restore, VoiceInk stops and Beckon counts one press.

Check Bluetooth agent selection and lighting first
with the pad awake. Then check dictation and USB separately.
With USB lighting off, check the shortcut start and release
in VoiceInk and expect the device's own lighting. The USB replay checks one
release on disconnect and a fresh gesture after reconnect using a simulated
keyboard. It does not record audio or exercise VoiceInk.
For agent or layer changes, start on a different layer with **+ Agents**
on the active connection and automatic switching enabled. Click the linked
app in the Dock. Let the pad switch and check the keys **before pressing
anything**. Record whether the ring is lit as well as the key colours.
For two completed agents with default lights, expect violet for the
focused pane and green for the other. If both keys are acknowledged but
dark, compare the untouched key and ring before and after a single tap
on the already selected agent. Only tap if the binding is safe to run.
Check that the brighter light follows a selection. Repeat entry with the
layer sensor and confirm
that cycling past the layer leaves no stray lights. Inspect a different layer in
Beckon and confirm the pad and agent selection stay put. Reopen Beckon
and check that the verified setup returns without triggering any actions. Stop if another app or device responds unexpectedly.

The simulator cannot verify macOS permissions, actual Bluetooth delivery,
key mechanics, visible light, app focus or sound capture. Red means Beckon
is holding the shortcut. VoiceInk owns the recording state.
