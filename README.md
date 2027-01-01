# Beckon

Beckon is a Mac menu bar app for the [Creator Micro 2](https://www.worklouder.cc/creator-micro-2).
Tap the pad’s layer sensor to reach your photo editing shortcuts and Beckon
brings your open photo editor forward. If you cycle through several layers,
only the last one gets focus.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="site/assets/cover-dark.jpg">
  <img src="site/assets/cover.jpg" alt="Beckon showing an example Editing layer while the physical pad stays on Home">
</picture>

## Do I need Beckon or Input?

[Work Louder’s Input](https://www.worklouder.cc/setup/creator-micro-2)
sets up the hardware. If shortcuts, macros and a layer that follows the
active app cover your needs, Input is enough.

Use Beckon to switch apps **from the pad**, hold a Mac shortcut until
you release a key, or select a particular terminal session and see its
status on a key. App switching and shortcuts work without any optional
integrations. The layout above is an example. Beckon reads the layout
you save in Input.

Use one controller at a time. Quit Input before listening in Beckon.
Choose **Stop listening** in Beckon before opening Input again.

## Install

You need an Apple silicon Mac with macOS 13 or later and a Creator Micro 2
connected by USB or Bluetooth.

**Check the version first.** Swift releases start at **0.12.0**. If
[Releases](https://github.com/tmcinerney/beckon/releases) only lists
0.5.0, that download is the older Rust controller. You can
[build from source](swift/README.md#build-from-source) while you wait.

For an upgrade, read the [migration guide](MIGRATING.md) before removing
anything. Keep a private copy of your settings and stop the old controller.

- **Direct download** — choose a signed Swift release, check the ZIP
  against the accompanying `SHA256SUMS`, then move `Beckon.app` to Applications.
- **Homebrew** — run `brew info --cask tmcinerney/tap/beckon`. Once the
  cask shows 0.12.0 or later, use `brew install --cask tmcinerney/tap/beckon`
  for a new installation.

## Try app switching

1. Save your layout in Input. Quit Input and any other app controlling
   the pad. Leave the app you want to switch to running.
2. Start listening in Beckon. If macOS asks for Input Monitoring, review
   the [permission scope](SECURITY.md#permissions-and-data).
3. Choose a layer and use **Layer → Edit app link** to select the running
   app. Save. Under **Device → App switching**, enable **Layer to app**
   and confirm the layer order.
4. Use the physical pad to reach that layer. Beckon waits 600 ms after
   the last tap by default. Browsing in the editor leaves the pad and
   foreground app alone. **On pad** marks the actual layer.

## Assign a key

Give each switch you want Beckon to handle a unique API action in Input.
Keep your other shortcuts and macros. In Beckon, select a layer and a
key, choose **Assign…** and save. A key marked **Managed by Input**
keeps its Input assignment.

- **Shortcuts** can target a specific foreground app or mirror a held
  shortcut across the Mac. Check the [shortcut behaviour](swift/README.md#global-shortcuts-and-dictation)
  and the receiving app’s settings before trying it.
- **Lights** can respond to a press or follow session status. Set up
  each connection in **Device → Lighting and power**, then choose a colour
  and effect under **Key light**. A sleeping Bluetooth pad can stay dark
  until touched.
- **Sessions** are optional. Enable a provider under **Device → Integrations**.
  Choose the target on the key, or [bind it from a terminal](swift/BindingRequests.md).
  See the [desktop integrations](swift/DesktopIntegrations.md) and
  [remote Rex guide](swift/RemoteRex.md) for supported targets.

## Where settings live

Beckon saves key assignments, lighting and layout preferences on this Mac in
[`~/.config/beckon/pad-layout.json`](swift/README.md#local-settings-and-rollback)
or under an absolute `XDG_CONFIG_HOME`. Back up your settings privately
from **Device → Backup**. The file can identify apps, computers and
sessions. Beckon never commits it to a repository or syncs it between Macs.
The pad’s hardware mapping stays in Input.

## Develop

- [App guide and troubleshooting](swift/README.md)
- [Simulator and hardware checks](swift/DEVICE-CHECKS.md)
- [Add a shortcut preset or Swift integration](swift/IntegrationKit/README.md)
- [Run the website and its browser tests](site/README.md)
- [Build, sign and verify a release](swift/RELEASING.md)
- [Contribute a change](CONTRIBUTING.md) or [report a security issue privately](SECURITY.md)

Run the checks from the repository root with Xcode 27 selected.
If you use devenv, `devenv shell` enables the Swift manifest check and
provides Lua for the optional Rex script fixtures.

```sh
./swift/check-pad
./swift/check-preview
./swift/check-integrations
```

Beckon is [MIT licensed](LICENSE). The bundle includes the
[Creator Micro report parser’s license](swift/ThirdParty/Paseo-LICENSE.txt).
