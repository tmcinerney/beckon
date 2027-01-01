# Bind a key from an agent session

Use the `beckonctl` helper bundled with Beckon on the Mac running the app. Beckon owns discovery, saved bindings and the connection to the pad. The client sends a request to the running app over a local socket. It never starts another service.

The [security guide](../SECURITY.md#permissions-and-data) covers which
programs can use this access. To review one proposal without enabling the
socket, [paste a binding request](#review-a-proposal-with-command-line-access-off).

## Allow command-line access

1. In Beckon, enable the desired provider under **Device → Integrations**. Verify the pad and any existing assignments.
2. Turn on **Device → Allow command-line access**. This setting is off by default. While it is on, any program running under your Mac account can read agent names from enabled integrations and binding status and assign or release agent keys. The commands cannot press a key, focus an app, send a shortcut or edit the pad’s hardware mapping.
3. Keep the app in a stable location such as `/Applications/Beckon.app`. Go to **Device → Agent tools → Install links**. This adds `~/.local/bin/beckonctl`, `~/.agents/skills/beckon-swift` and, if Claude Code is present, `~/.claude/skills/beckon-swift`. It leaves existing files alone. **Copy CLI path** works even if your shell does not search `~/.local/bin`.

The same links can be managed directly. Use the full path the first time.

```sh
"/Applications/Beckon.app/Contents/Helpers/beckonctl" tools install
"$HOME/.local/bin/beckonctl" tools status
```

Start a fresh terminal agent session and ask it to “Use beckon-swift to bind this session to the first free key on the Rex layer.” In Codex you can invoke [the skill](skills/beckon-swift/SKILL.md) as `$beckon-swift`. For Claude Code use `/beckon-swift`. Links follow upgrades in the same location. To move the app, first choose **Remove links** or run `beckonctl tools remove`. This leaves command access and saved assignments intact.

The switch is remembered on this Mac. Turn it off to close access immediately. If there is no layout to show, an enabled switch is available on the connection screen. Quitting the app closes the socket. Saved assignments remain in place.

## Choose a key and target

For an app installed in Applications, start with the following read-only commands. Use your actual app path if it is elsewhere.

```sh
ctl="/Applications/Beckon.app/Contents/Helpers/beckonctl"
"$ctl" status
"$ctl" agents
```

- `status` lists the current profile, the layer on the pad and keys 1–6 on each supported layer. `active` means Beckon has enabled the binding. A physical LED or successful focus needs separate verification. Use the returned zero-based `profile` for changes. It is required if more than one profile exists. Layers and keys start at 1.
- `agents` lists available targets discovered by enabled integrations. An agent’s full `id` identifies the destination. Its title and status can change. Keep this output private.
- `--here` looks up the invoking local Rex pane or Orca terminal. It requires one unambiguous terminal identity. If the agent runs elsewhere, use a verified `--agent ID` from `agents` on the Mac with the pad.

## Preview and save

From the intended terminal, preview a binding on profile 0, layer 2.

```sh
"$ctl" bind --profile 0 --layer 2 --first-free --here --dry-run
```

A preview checks the current setup without saving or reserving the key. An `alreadyBound` result means the same agent already owns a key there. For a `wouldBind` result, confirm the destination, set `agent_id` to the returned `agentID`, then run the change and check its result.

```sh
"$ctl" bind --profile 0 --layer 2 --first-free --here --expect "$agent_id"
"$ctl" status
```

`--expect` checks that the terminal still matches the preview. For a specific session on another computer, use `--agent "$agent_id"` in both the preview and save commands. See [remote Rex](RemoteRex.md) for setup and shared focus limits.

`--first-free` rechecks availability at save time and skips microphone faces. It can pick another free slot if the one shown in the preview has been taken. For a specific key, use `--key 3` in both commands. An explicit key can repeat the same agent on another free key. A command never replaces an existing owner, changes a merged cap or takes over a shared signal.

To remove a pin, use the saved `agentID` for that exact layer and key in `status`. This also works when the pinned session has closed. For example, to release key 3 after checking its owner, preview first and then omit `--dry-run`.

```sh
"$ctl" release --profile 0 --layer 2 --key 3 --agent "$agent_id" --dry-run
```

Commands return JSON. On failure, read stderr. Check `status` after a timeout before retrying any change.

| Exit | Result |
| --- | --- |
| 0 | Read, preview, existing assignment or completed change. Check `outcome`. |
| 1 | Request refused or connection failed. Check the running app, pad, approval, target and key. Finish edits and release any held keys. |
| 2 | Invalid command. See `beckonctl --help`. |
| 3 | `savedForReview`. The change was saved. Check the setup in Beckon before using the keys. |

## Review a proposal with command-line access off

Open **Layer → Layer tools… → Paste binding request…** and paste one JSON request. **Review request** shows the locally discovered agent, source, layer and key. **Add to draft** stages the binding. Choose **Save** or **Save & Review…** to keep it. An already assigned agent keeps its existing binding and gesture.

The request names one zero-based profile, one one-based layer and one key from 1–6. Use an exact destination reported by the enabled local integration. A title alone cannot identify the agent. A shared signal, merged cap or different existing binding makes the key ineligible. Refresh the review if the agent or layout changes.

Both examples use synthetic identifiers. Replace them only with verified identifiers for an existing local target. Keep binding requests private.

**Rex pane**

```json
{
  "version": 1,
  "profile": 0,
  "layer": 2,
  "slot": 1,
  "target": {
    "action": "rex.focus",
    "parameters": {
      "hostID": "00000000-0000-4000-8000-000000000001",
      "sessionID": "session:00000000-0000-4000-8000-000000000002",
      "windowID": "window:00000000-0000-4000-8000-000000000003",
      "blockID": "block:00000000-0000-4000-8000-000000000004",
      "program": "claude"
    }
  }
}
```

**Orca terminal agent**

```json
{
  "version": 1,
  "profile": 0,
  "layer": 4,
  "slot": 1,
  "target": {
    "action": "app.orca.focus",
    "parameters": {
      "surface": "terminal",
      "session": "00000000-0000-4000-8000-000000000005",
      "pane": "sample-terminal-tab:00000000-0000-4000-8000-000000000006"
    }
  }
}
```

Orca terminal agents can be pinned. Native chats remain unavailable until Orca can select and verify an exact tab. See [desktop integrations](DesktopIntegrations.md).
