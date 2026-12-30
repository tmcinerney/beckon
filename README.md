# Beckon

Use a [Creator Micro 2](https://www.worklouder.cc/creator-micro-2) to switch
between agent sessions, bring a running app forward or hold a dictation
shortcut. Beckon is a Swift menu bar app for macOS. It handles the USB or
Bluetooth connection, shows your layout and runs your assignments in one
process.

## Get started

Use an Apple Silicon Mac running macOS 13 or later. If you used the Rust
app or a Swift preview, read the [upgrade guide](MIGRATING.md) first.

1. Set up your pad in Work Louder Input. Give each switch you want Beckon
   to handle its own API action. Keep ordinary keys and macros in Input.
2. Quit Input and any other app controlling the pad, including ChatGPT
   Desktop. Open Beckon and grant Input Monitoring if macOS asks. This
   permission covers keyboard input across the Mac. Beckon filters for
   the Micro’s vendor reports.
3. Click a layer and a key. Choose **Assign…** to set an action, gesture
   and light. **Managed by Input** means the switch still uses an Input
   assignment. **On pad** shows the physical layer while you browse.
4. Save the assignment. Check the layer order when setting up automatic
   app switching or pad lighting. Closing the window leaves Beckon running
   in the menu bar.

### Install

Choose the signed `Beckon-<version>.zip` from
[Releases](https://github.com/tmcinerney/beckon/releases) for version
0.12.0 or later. Move `Beckon.app` into Applications. When Homebrew shows
0.12.0 or later for the cask, you can install it instead.

```sh
brew info --cask tmcinerney/tap/beckon
brew install --cask tmcinerney/tap/beckon
```

If only 0.5.0 is available, that release still uses Rust. You can
[build the Swift app locally](swift/README.md#build-from-source) with Xcode.

## Choose what a key does

| Goal | Set it up in Beckon |
| --- | --- |
| Hold a shortcut while speaking | Use **Key → Assign… → Shortcut…** and match the shortcut in your dictation app. A global shortcut reaches the foreground app too. |
| Follow the app you are using | Link the app in **Layer**, then choose the switching direction and delay in **Device → App switching**. |
| Jump to a specific pane | Enable a provider in **Device → Integrations**, then select a target in **Key**. Each layer can have its own assignments. |
| Show an agent’s status | Enable agent lights for the connection in **Device → Lighting**. Choose colours and effects under **Key light**. A sleeping pad can stay dark until touched. |
| Set up a session from a terminal | Turn on **Device → Allow command-line access** and follow the [CLI and agent skill guide](swift/BindingRequests.md). |

Rex supports local panes and [saved remote computers](swift/RemoteRex.md).
Orca supports terminal agents. Native Orca chats require manual selection.
Claude Desktop accepts a specific conversation link. ChatGPT Desktop
uses its own Micro controls. See [desktop integration limits](swift/DesktopIntegrations.md)
before assigning a key.

## Develop

- [App guide and troubleshooting](swift/README.md)
- [Simulator and hardware checks](swift/DEVICE-CHECKS.md)
- [Add a shortcut preset or Swift integration](swift/IntegrationKit/README.md)
- [Build, sign and verify a release](swift/RELEASING.md)

Run the checks from the repository root with Xcode selected.
If you use devenv, `devenv shell` enables the Swift manifest check and
provides Lua for the optional Rex script fixtures.

```sh
./swift/check-pad
./swift/check-preview
./swift/check-integrations
```

Beckon is [MIT licensed](LICENSE). The bundle includes the
[Creator Micro report parser’s license](swift/ThirdParty/Paseo-LICENSE.txt).
