# Security

## Report a vulnerability

[Open a private report on GitHub](https://github.com/tmcinerney/beckon/security/advisories/new).
Include the Beckon version, macOS version, connection type, expected
behaviour and a minimal reproduction with invented data. Keep sensitive
details out of public issues, pull requests and screenshots.

Do not attach a real pad layout, preference export, full activity log,
terminal output containing session IDs, pairing secrets or signing keys.
If an example needs a key assignment, substitute a synthetic target.

## Permissions and data

- **Input Monitoring** allows access to keyboard input across the Mac.
  Beckon filters for Creator Micro vendor reports. Run only one controller.
- **Sending shortcuts** requires broader control of the Mac. A global
  shortcut may reach the app in front. Leave this permission off if you
  only need actions that do not send keystrokes.
- **Command-line access** starts off. While enabled, other programs running
  as your Mac user can read discovered session titles and request agent
  binding changes. Disable it in **Device** to close access. Removing
  helper links alone leaves the setting unchanged.
- **Preferences and backups** can contain app paths and identifiers for
  computers, panes and chats. Keep them private. Restore only a trusted
  backup and review the proposed assignments before saving.

If an action behaves unexpectedly, pause bindings and stop listening before
investigating. See the [app guide](swift/README.md#before-listening) and
[CLI guide](swift/BindingRequests.md) for setup and recovery.
