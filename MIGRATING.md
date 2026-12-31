# Moving to Swift Beckon

Beckon 0.12.0 replaces the Rust daemon and companion with one Mac app
for the Creator Micro 2. The previous source and downloads remain in
[the 0.5.0 release](https://github.com/tmcinerney/beckon/releases/tag/v0.5.0).
Keep a copy of your working app and configuration until you have tested
the new one.

## From the Rust app or daemon

1. **Check your other keyboards.** Glove80 bindings, MacBook hotkeys,
   Herdr sources and the old Lua configuration stop working when the
   daemon stops. Recreate any shortcuts you need in another tool before
   switching. Swift Beckon only listens to the Micro.
2. **Back up local files privately.** Preserve `~/.config/beckon` and
   `~/.local/state/beckon` or their XDG equivalents. These can include
   session identifiers and pairing credentials. Avoid `brew uninstall --zap`
   on the old cask. It can remove both directories.
3. **Stop the old controller.** Quit the companion and stop the
   `beckon daemon` process using the service manager that started it.
   Remove its login job from the same configuration. For Nix, remove
   the service declaration and apply the host configuration. Check for
   a loaded agent with `launchctl list | grep -i beckon`. If a stale
   `beckon.sock` remains, first verify there is no running daemon or
   active listener, then move just that socket aside. The Swift app
   refuses to compete with an old controller.
4. **Choose one installation.** When the cask offers at least 0.12.0,
   existing Homebrew users can run the commands below. For a manual
   install, move the old app outside Applications and use the signed ZIP.
   Keep Nix and Homebrew from managing the same app path.

   ```sh
   brew info --cask tmcinerney/tap/beckon
   brew upgrade --cask tmcinerney/tap/beckon
   ```

5. **Recreate Micro bindings.** Swift reads the layout saved by Input
   and stores assignments in the [local preferences file](swift/README.md#local-settings-and-rollback).
   The default is `~/.config/beckon/pad-layout.json`. It leaves
   the Rust TOML, old bindings and Input layout alone. In Input, assign
   a unique API action to each switch you want to use, then quit Input.
   Open Beckon, select the layer, assign a key and test the result.
   Review Input Monitoring and any shortcut permissions for this app.

The bundled `beckonctl` talks to the running app. Scripts that use
`beckon bind`, the old daemon socket or InputKit pairing need to change.
See [agent commands and the bundled skill](swift/BindingRequests.md).
Command access is optional and starts off on a new installation.

## From a Swift preview

Export your saved preferences under **Device → Backup**. If you installed
agent links, choose **Device → Agent tools → Remove links** in the old
copy before moving it. Quit the preview. Install one copy of the new app,
open it and check the saved assignments and integration switches. Use
**Install links** to point your agent tools at the new location.
Homebrew also exposes `beckonctl` on its own path.

The app and helper keep their Swift signing identifiers. macOS may ask
again for permission after a signing change. Confirm the on-pad layer
and try a single harmless assignment before using shortcuts. A saved
binding can be paused if the device, layout or target changed.

## Roll back

Remove Swift Beckon’s optional tool links, then quit it before moving the
app. Restore the previous version and its matching settings from your
backup. Restart only its controller. An earlier Swift preview may reject
newer settings. Store your original backup separately until rollback is
no longer needed.
