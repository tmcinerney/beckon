# Beckon for macOS

**Beckon** runs the Creator Micro 2 service, editor and menu bar
in one Swift app on macOS 13 or later. It reads Input’s existing device
configuration and runs with Input closed.
An optional [`beckonctl` client and agent skill](BindingRequests.md) let
terminal sessions request changes from the running Swift app.
Rex is optional. Key lighting, Mac app focus and keyboard shortcuts work
without enabling any integrations.

## Build from source

Use Xcode with a Swift 6 toolchain. CI uses Xcode 27. From the repository
root, build an ad hoc signed local app and open it paused to inspect
the UI without opening HID.

```sh
app="$(./swift/build-preview)" && open "$app" --args --paused
```

The build script leaves a fresh bundle under `swift/.build`. The default
[ad hoc signature](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)
can require new privacy grants after each rebuild. For repeated local builds,
use `./swift/check-preview --sign "$identity"` with one trusted Developer ID
Application or Apple Development identity. The script signs the helper
and app locally, verifies the archive and prints its location. No upload,
secure timestamp or notarization is performed. Keep the verified app
at the same path. The first change of identity may require new grants.
Check which build an Input Monitoring entry belongs to before removing it.

### Before listening

* Use one Creator Micro 2 over USB or an already paired Bluetooth connection.
  Bluetooth can expose the vendor reports on a keyboard interface.
  macOS may require [Input Monitoring](https://support.apple.com/guide/mac-help/control-access-to-input-monitoring-on-mac-mchl4cedafb6/mac).
  The permission covers keyboard input across the Mac. Grant it only to a
  trusted build. The listener filters to the Micro and its vendor reports.
  Normal keyboard output can still reach other apps. Check the assignment
  before pressing a physical key.
* Beckon takes a per-user lock before opening HID. It backs off if it
  detects another copy, Input, ChatGPT Desktop or the Beckon daemon.
  A stale daemon socket can also block it. Quit the competing controller
  before choosing **Try again**. The checks reduce conflicts with other
  apps. They cannot exclude a new controller starting during a request.
* The listener reads `keymap.json` and `smart_actions.json` under
  `~/Library/Application Support/input/devices/`. It never writes Input's
  files, assigns hardware keys or flashes firmware. The pad reports its
  position. Names, app links, macros, icons and lighting come from the saved
  layout, which can differ from the hardware. A missing or ambiguous
  identity prevents direct layer control and reliable key attribution.

### Configure the pad

Pick a layer to inspect it. **On pad** marks the actual layer. Looking at
another layer leaves the pad, the foreground app and active keys alone.
Choose **Switch pad to …** only when you want to move the hardware.
**Managed by Input** marks assignments that belong to Input, including
the encoder, joystick and layer sensor. **Read-only** applies to the whole saved layout when Beckon can’t
verify the pad, including while it’s asleep or disconnected. Beckon explains
how to recover if the layout is missing or ambiguous.

| Where | What you can change |
| --- | --- |
| **Key → Assign…** or **Change…** | One key on the displayed layer. Choose an action, gesture and **Key light**, or remove the assignment. |
| **Layer → Edit app link** | Use this layer’s saved Input link, choose a running app or remove the link. |
| **Layer → Layer tools…** | Review quick setup, copy compatible actions or paste a request from a chat. |
| **Key → Keycap finish** | Match one fitted cap across all layers, including a single wide cap over two switches. |
| **Device → Appearance** | Match the shell, optional frosted frame and default keycaps in the preview. |
| **Device → App switching** | Choose the direction of automatic switching, set the focus delay and check layer order. |
| **Device → Agent tools** | Install or remove the command and agent skill links. This leaves access unchanged. |
| **Device → Allow command-line access** | Let programs on this Mac inspect agent targets and change agent assignments. Off by default. |
| **Device** | Physical keycaps, Bluetooth and USB lighting, available integrations and the local file. |
| **Input** | What each switch sends to macOS, firmware actions, native integrations and saved device presets. |

For an existing setup, export a backup before editing. Open a Device setting
and use **Backup → Export Saved Preferences…**. Older previews may reject
new fields. A shortcut or built-in Mac action needs no plug-in. To choose
a specific agent, enable its provider under **Device → Integrations**.
In **Quick setup…**, select the source you want and review up to six
suggestions for empty agent slots. Existing assignments stay in place.

### Match your Micro

Beckon’s windows follow the Light or Dark appearance you set in macOS.
The pad preview keeps the shell and keycaps you chose when the system switches.

In **Device → Appearance** choose a black or white shell. **Mixed** starts
with frosted caps on keys 1–6 and black caps elsewhere. Choose another
default to change all caps without a custom finish.

For a translucent microphone key, select the wide key and choose
**Key → Keycap finish → Frosted**. Light shows through its face. Black
and white caps show light around their edges. **Use default** removes that
cap’s override. Beckon remembers a wide cap and the two single caps
separately. Switch between them in **Device → Keycaps**.

Appearance is saved immediately on this Mac, separately from the binding
backup. Changing it leaves the pad, Input settings and active bindings
alone. The red mic light indicates a held shortcut. Check the receiving
app to confirm recording.

Work Louder offers [black and white Creator Micro 2 models](https://www.worklouder.cc/creator-micro-2)
and [frosted 1U and 2U keycaps](https://www.worklouder.cc/shop/keysets/wrk-mx-pure-dozen).
The optional [frosted frame](https://www.worklouder.cc/shop/miscellaneous/frosted-frame)
fits the Pro model only.

### What Save does

Edits pause actions while the draft is open. **Save** applies a single key
in an empty or already verified setup. Beckon checks the destination without
invoking it. The assignment stays saved until you change or remove it.
Releasing a held key ends that press. The next press uses the same binding.

After an import, an unverified setup or wider edits, use **Save & Review…**
or **Check setup…**. Confirm the layer order for app links and lighting.
**Use this setup** remembers a fully verified setup on this Mac. A partial setup lasts for this connection. This includes **Use keys
only** while layer confirmation is outstanding. Missing actions stay assigned.

On launch and reconnect Beckon checks the pad identity, profile, layout,
preferences, integrations and available targets again. Changed settings or
an unavailable target can leave keys paused. Check the status at the bottom
of the window. If an app was closed, open it and choose **Retry unavailable
keys** from the menu bar. **Pause bindings** forgets the local approval and
leaves the assignments intact.

Closing the window leaves listening active. Use the grid menu to show the
window, manage bindings, open settings, start or stop listening, or quit.
**Start Listening at Launch** and **Show Window at Launch** default on.
**Open at Login** is optional. `--paused` and `--hidden` override launch
behaviour. Quit drains the listener.

### What a press does

* Click a cap to inspect it. A physical press on a uniquely mapped key
  highlights it while viewing the physical layer. **Test gestures** rehearses input locally.
  **Activity** in the device header shows session totals, requested shortcut events
  and the latest lighting update and restore results. **Clear all** clears
  history and counts. Use these to distinguish a recognised press from an
  action, a device reply and an effect you can actually see.
* In **Device → Keycaps**, merge adjacent switches or split a cap
  across all layers. Remove its assignments before changing shape.
  Positions 11 and 12 start merged. With two distinct API routes, either
  side starts the press and the last release ends it. Splitting restores
  independent controls. Beckon cannot merge firmware macros or identify
  which of two switches sent an identical signal.
* Each key or group has one binding per layer. Change the assignment in
  the key inspector. To copy compatible bindings, open **Layer → Layer tools…**,
  choose a source layer and review the draft before saving. For single actions,
  select a tap (under 500 ms), long press (at least 500 ms, on release)
  or double tap (less than 250 ms between taps). Changing layer, an
  unrelated overlapping press or a disconnect can interrupt a gesture.
  An already submitted action may finish. Interrupted actions never replay.
* **Focus running app** brings a reviewed running app forward. **App shortcut**
  posts to the reviewed app only while it is frontmost. Choose Command
  and a US letter or digit, excluding Q and W. Control, Option and Shift
  are optional. Make sure the shortcut is appropriate in that app. macOS
  [event posting](<https://developer.apple.com/documentation/coregraphics/cgevent/posttopid(_:)>)
  provides no acknowledgement from the receiving app.

### Global shortcuts and dictation

In **Key → Assign… → Shortcut… → Global shortcut**, record the same combination
you configured in your dictation app. For example, record **⌃⌥⌘D** on
your merged microphone key. A press sends the combination down once. The
last switch to come up releases it. A cancellation also attempts a release,
and a ten-minute safety limit handles a lost release. Leave the physical
keyboard and its modifiers released when starting the shortcut.

Global shortcuts reach the whole Mac, including the foreground app, even
when your intended receiver is closed. Review them in a safe window first.
**Review keystroke access…** requests [macOS permission](https://support.apple.com/en-us/149699)
to send keystrokes. This is separate from Input Monitoring and may allow
broad control. Only approve builds you trust.

Beckon never reads VoiceInk’s preferences. Set the shortcut and recording
mode in VoiceInk yourself. Keep both apps’ shortcuts in sync. The older
preview’s two explicit recording chords still load as held global shortcuts.
Review their wider scope before enabling. **The key light shows when
Beckon holds the shortcut.** Check VoiceInk itself for recording status.
A short tap or slow startup in [Hybrid mode](https://github.com/Beingpax/VoiceInk/blob/baf4556c6d62d70d2f85d4526f39bca26d362c0f/VoiceInk/Features/Shortcuts/Coordination/RecordingShortcutManager.swift#L569-L594)
can leave it recording after a release.

### Optional integrations and presets

The Mac actions are built in. Turn on a bundled integration to discover
app-specific targets or show their live status. Turning it off keeps the
bindings and makes them unavailable. Choosing a layer or linking it to an app
does not install an integration or choose any agents.

Use **Integrations → Add Preset…** for a JSON list of named shortcuts tied
to a specific app. Review the bundle identifier and every combination,
then **Add to Draft**. The Mac keeps a copy. Presets cannot run code,
add a global shortcut, open the app or choose physical keys. Open one
copy of the app and assign shortcuts in **Key → Assign…**. Review the actual
app path before enabling. See [the preset example](Examples/WritingTools.json)
and [integration author guide](IntegrationKit/README.md).

### Agent targets and app ownership

A key stores a specific target within its provider. Reopening the picker or
choosing **Refresh available actions** discovers the current list. New sessions
never take someone else's slot. Reusing a target is allowed. The picker
identifies existing assignments on this layer. A Rex pane can be on the
Orca layer. While that layer is active, its indicator uses Rex’s report
of the selected pane and activity in that session. If pressing the key
brings Rex forward, **App to layer** can then switch the pad to Rex.

For [binding from a chat](BindingRequests.md), enable command-line access
under **Device** and use the bundled `beckonctl` client. The app discovers
agents, checks the same key assignments and saves to the same preferences
as the editor. Alternatively, paste a proposal under **Layer → Layer tools…**
to review it manually with command-line access off.

**Remote Rex.** Turn on each saved computer separately under **Device → Integrations**. Review its viewer and shared session before binding. See [Rex on another computer](RemoteRex.md).

**Orca.** The optional provider lists local terminal agents and native chats separately. It verifies the exact terminal and running instance before switching. Orca reports agent activity separately and cannot confirm the currently selected agent. Native chats remain unavailable. See [desktop integrations](DesktopIntegrations.md) for the exact requirements and tested versions.

**Claude Desktop.** Choose **Add conversation** and supply a short label
and an [existing conversation link](https://support.claude.com/en/articles/14729294-open-claude-desktop-with-a-link)
or UUID. The provider checks the running app before handing off the link.
macOS can acknowledge delivery without proving which chat opened. There is
no live chat discovery or activity feed for this action.

**ChatGPT Desktop.** [Native Codex Micro](https://learn.chatgpt.com/docs/features/codex-micro)
keys keep their vendor assignments. Quit Beckon or stop listening
before handing control to ChatGPT. Quit ChatGPT before restarting Beckon’s
listener. The guard currently uses the running process, regardless of
ChatGPT's integration setting.

### Rex agents

Check the pane name, program, session and window in the picker. Beckon pins
the pane identity. A pane can later contain another conversation. A missing
pane stays assigned until you replace it. The name shown during discovery
can change without changing the binding.

The integration uses the short-lived client bundled with the running Rex
app. It does not start a server, type into panes, submit a prompt or
automatically select replacement panes. A fixed [Rex script](https://www.superlogical.com/rex/docs/automate/lua-scripts)
passes IDs as JSON. It checks the local client and destination, requests
[Go to Session](https://www.superlogical.com/rex/docs/reference/mac-actions)
and verifies the active window and focused block through the
[server API](https://www.superlogical.com/rex/docs/reference/api).
Pane focus is shared with other clients looking at that session.

A confirmed pane selection and foreground activation are separate. When
Rex is in the background, Beckon asks [macOS to activate the running copy](https://developer.apple.com/documentation/appkit/nsworkspace/openconfiguration/createsnewapplicationinstance)
once. It verifies the process and reads back the pane again without sending
a second focus command. If the selected pane still matches but macOS leaves
Rex in the background, the window reports that result and the next assigned
key remains available. A missing pane withdraws just its own target.
An untrusted process or ambiguous selection can pause the provider.
The server confirms the pane in that session. A foreground check verifies
the app, but cannot prove which attached session is visible. The
app checks that the original Rex process is running before the request.
If Rex quits during the request, macOS may reopen it. Beckon rejects any
replacement process and requires review.
If Rex refuses, check [Settings → General → Client Info → Remote Control](https://www.superlogical.com/rex/docs/reference/mac-settings).
That setting permits other clients to request actions too. Beckon leaves it
alone. On timeout, inspect Rex before retrying as a request may have arrived.

### Layers and app linking

The tabs, arrows and compact menu change the view. The glowing marker
tracks the reported layer. **Switch pad to …** works on layers 1–6 within
the active profile. Release held keys before switching. A timeout never
retries a switch. Editing and gesture tests suspend automatic switching.

Click the round layer sensor to inspect it. While viewing the current pad
layer, **Cycle pad to …** steps to the next layer with the same focus delay
as a physical tap. Clicking the sensor alone leaves the pad unchanged.

In **Layer → Edit app link**, choose the Input link, a local app or no
app for the displayed layer. Open **Device → App switching** for both
direction switches and the focus delay. Confirm the saved order against
the pad before enabling. An ambiguous match is skipped.

* **App to layer** follows future foreground app changes. Unlinked apps
  leave the layer alone. An app-driven layer change cannot refocus an app.
* **Layer to app** waits for pad confirmation. Physical sensor steps
  start a delay after the last step, 600 ms by default. Select 250 ms
  or 1 s to adjust it. A direct selection bypasses the delay. A closed
  app is skipped. The running-process check and reopening race described
  for Rex apply here too. Initial connection does not activate an app.
* Beckon tracks a requested activation by process for two seconds. Cycling
  back to the same app during that time shares the pending request. The
  first matching foreground notification is consumed once. Beckon cannot
  distinguish that notification from a deliberate switch to the same app.
  A manual switch can therefore be ignored once, or a notification that
  arrives after expiry can look like a manual switch.

**Layer** shows the linked app, backlight and underglow. Click the dial or
joystick to inspect its assignments under **Key**. Edit the physical
assignments in Input.
Icons are native equivalents. Default ChatGPT labels can differ from custom
ones. **Reload layout** restarts listening and rereads the Input cache,
active position and local preferences. **Settings → Reload** rereads local
preferences only. Revert a dirty draft before reloading.

### Lighting and power

**Layer** lets you try lighting on screen. Changing layers or leaving this
section clears the preview. The inner ring and outer glow share Underglow.
Animations approximate saved effects and respect Reduce Motion. Beckon
cannot read actual LED colours.

In **Key → Change… → Key light**, edit one key on one layer. Use **When** for
agent events (press, working, needs attention, done, failed or idle).
Other bindings have an on-press or while-held light. **Off** leaves the
layer’s own light in place for that event. **Use default** removes that
event’s customization. **Solid**, **Breathe**, **Soft pulse** and
**Rainbow** request effects from the firmware. Choose a color for the
first three. Animated effects include speed. The sample animates on the
Mac without sending reports. A press takes precedence over status and
release restores the latest status or the layer light. A merged cap
uses both LED addresses, with a single action and light setting.

In **Device → Lighting and power**, choose physical effects separately for Bluetooth
and USB. Start with **Device** and **Off**. Confirm layer order for changes.

| Control | Choices |
| --- | --- |
| Ring and backlight | **Device** leaves the pad in control. **Layer preset** requests saved effects on confirmed layer changes. **25% limit** caps brighter presets. |
| Key feedback | **Off** leaves the keys alone. **Presses** lights enabled keys only while held. **+ Agents** adds status between presses. Bluetooth key feedback is capped at 25%. |

Agent badges appear in the window regardless of the pad lighting
choice. If you see **Status on screen only**, click **Pad lights…**, select
**+ Agents** for Bluetooth or USB, then **Save & Review…** and enable the
reviewed bindings. The two connections have independent settings.

By default, the focused idle or completed agent is violet. Other completed
agents are green. Blue means working, amber needs attention and pink means
a failure. The focused key is brighter. The on-screen focus badge is separate
from the outline around the key you are editing.
With **+ Agents**, Beckon requests lights for known statuses when the
pad enters the layer, even before a press. Focusing a linked app and
switching with the Beckon window closed both use this path. Inspecting
a layer in the editor leaves the lights on the physical layer.

Open **Activity** to check **Agent lights on entry**. It groups the key
numbers by reply for the last agent layer that requested lights. Later
presses and resets appear separately in **Summary**. A reply confirms
receipt only. The pad doesn't report which LEDs are visibly lit.
On Bluetooth, the ring and agent keys can stay dark until a physical
press wakes them. Beckon has no verified idle timer to display or adjust.
The focus delay controls app switching only.

On Bluetooth, Beckon gives a new layer 300 ms to settle before checking
status. It checks once more after 450 ms if the first result is incomplete.
Between agent colours it waits for a reply and then leaves a 50 ms gap.
After 250 ms without a reply the next colour can proceed. Physical presses
and releases bypass this extra wait.
If the pad doesn’t confirm an initial agent colour within a second,
Beckon can resend that colour once while the same key is still eligible.
This never repeats a key action, shortcut or release.
Beckon reads status after a successful selection and checks for external
changes about every five seconds on Bluetooth or three on USB.
Use **Presses** to stop those background checks when the window is closed.

A merged mic requests both LEDs together, then requests restoration on
release. **Unconfirmed** means Beckon couldn't verify the pad's reply.
The LEDs can still change. A refusal disables further key feedback for
the connection. Changes are temporary
and the last colour can persist
until the pad updates it. Battery and charging state reflect the latest
matching device status. Beckon does not poll for battery changes.

### Local settings and rollback

Beckon reads `$XDG_CONFIG_HOME/beckon/pad-layout.json` when the root is
absolute, otherwise `~/.config/beckon/pad-layout.json`. Save writes a
local file only for a change to preferences. This example matches the
initial physical layout. Use an empty `wideCaps` array for separate keys.

```json
{
  "version": 1,
  "wideCaps": [[11, 12]],
  "followApplications": false
}
```

Keep this file private. It contains machine-specific destinations.
Saving and exporting preferences are local operations. Neither sends the
file to a server. See the [upgrade guide](../MIGRATING.md) before restoring
preferences on a different Mac or replacing an older controller.
A file with only Rex taps keeps the original version 1 `rexBindings`
list, including the host, session, window, block and program. Other
gestures and action kinds use `bindings` instead. Beckon rejects files with both
lists or duplicate fields. It preserves unknown action IDs without running
them. Removing the last assignment omits the list.

Each entry in `bindings` can have a `lighting` object like this one.

```json
{
  "press": { "effect": "pulse", "color": "#EF4051", "brightness": 0.9, "speed": 0.6 },
  "working": { "effect": "breathe", "color": "#8F39F1", "brightness": 0.74, "speed": 0.65 }
}
```

Event names are `press`, `working`, `waiting`, `done`, `failed` and `idle`.
Use `off`, `solid`, `pulse`, `breathe` or `rainbow`. Supply all four fields
for each override, including speed and brightness from 0 to 1. Omit
overrides to use defaults. Color is ignored for rainbow and speed for
static lights.

Automatic approval, integration choices, command-line access, imported
preset definitions and launch preferences stay on this Mac. The backup
contains saved preferences, including app paths and pane IDs. **Backup →
Restore to Draft…** previews binding changes. Review the draft and save
in the new version before reopening an older build. Keep the original
export. A changed Input layout may prevent restoring a stale draft.

Managed files, including symlinks, can be read. Edit their source and
reload. If an outside change is detected during listening, the old
layout is marked stale, tracking pauses and drafts cannot overwrite the
new revision. Cooperating saves share a directory lock. An unrelated
editor that ignores the lock can still race the final replacement.

### Implementation and checks

`CreatorMicroMonitor` owns HID, attribution, gestures, settings and approval.
[`BeckonActions`](IntegrationKit) defines provider contracts. `AppActivation`
owns Mac actions. `BundledIntegrations` registers optional providers such as
`RexFocus`, `OrcaFocus` and `ClaudeFocus`. `PadFileCompatibility` preserves previous file formats. A provider
supplies choices, scoped operations and optional status. The host alone
decides key placement, lighting and device writes.

`LayerDraft` models portable tap intent without local destinations. Backup
is for this Mac.

For routine changes, run [`./swift/check-pad`](DEVICE-CHECKS.md) with Xcode
and Swift 6. The simulator exercises the service over USB and Bluetooth
without requiring a connected pad, privacy grants or running apps. The guide
covers replaying the reference layout and testing against VoiceInk and Rex.

Run the full release checks from the repository root.

```sh
./swift/check-preview
./swift/check-integrations
# Optional Lua checks and read-only discovery with both local apps running
BECKON_TEST_LUA="$(command -v lua)" BECKON_TEST_REX_DISCOVERY=1 \
  BECKON_TEST_ORCA_DISCOVERY=1 ./swift/check-preview
```

The gate checks concurrency and warnings, runs all tests with coverage,
captures offscreen windows, exercises parallel service tests, runs the
service and UI suites under Thread Sanitizer and verifies a signed archive.
It leaves logs, images and checksums under `swift/.build/check-preview.*`.
`--diagnostics` on the app logs limited counters to stderr for up to
15 minutes. Check permissions, keyboard navigation, VoiceOver, real
dictation, both LEDs, app focus and reconnection separately on hardware.

Direct commands are `device.status`, `kb.pl.set`, `lights.preview` and
`kb.sa.rgb`. Reports carry up to 61 bytes of CRLF-delimited JSON on
channel `0x02` with report ID `0x06`. See the [community notes on
firmware 0.7.0](https://github.com/uygar/unofficial-worklouder/blob/c12a6e78c8aa03035a6ccccb2681205b931bc3ee/notes/config-and-commands.md).
Work Louder's [InputKit API](https://github.com/worklouder/input-kit/blob/193eabc58b2fc43e4ff356f974fccc8455e3d2bf/docs/API.md)
uses a different interface through the Input app.
The receive-only framing code comes from
[Paseo's Creator Micro library](https://github.com/mattt/paseo-creator-micro/blob/1e3bbf4a440568bd19d284fbb9bff33e0964e260/Sources/CreatorMicro/Report.swift).
The bundle includes its [MIT license](ThirdParty/Paseo-LICENSE.txt).
