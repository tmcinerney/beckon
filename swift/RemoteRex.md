# Rex on another computer

Open Rex on this Mac and connect to the saved computer there first. Start Beckon, then open **Device → Integrations**. **Rex** still refers to this Mac. Each **Rex · Computer** entry has its own switch, initially off. Enable the computer you want, then choose the agent by session and window in the key inspector. Check the viewer label and client ID before saving and approving the binding.

**Pane focus is shared.** Everyone viewing that session can see a switch. Rex’s [Remote Control setting](https://www.superlogical.com/rex/docs/reference/mac-settings) governs whether the viewer accepts a request. If Rex times out, inspect its window before trying again. A selection may already have arrived.

## Which computers appear

When you open Integrations or restore a saved computer, Beckon uses the CLI bundled with the single running Rex app. It reads the local server’s saved computers with `hosts.list`. That read has a 400 ms process budget and never probes another computer. Choose **Refresh integrations** after adding a computer or starting Rex. A roaming home’s other entries and hosts without a unique saved ID and name are omitted.

This version supports a saved SSH address as the first endpoint. [Rex may start a missing server for bare SSH](https://www.superlogical.com/rex/docs/linux/remote-access), so Beckon always supplies an explicit Unix socket. If the saved address lacks a socket, Beckon uses this Mac’s primary Rex socket path on the other computer. For different paths, the saved address needs the remote socket. Beckon never tries another endpoint, starts a session, or asks the app to connect a host. Changing the endpoint requires enabling the integration again.

The opt-in trusts the saved SSH endpoint for discovery. If Rex saved a server ID, Beckon checks that too. Otherwise the server ID first comes from discovery and is pinned when you bind a key.

## SSH and authentication

The bundled CLI opens a separate SSH connection. Only for an explicit SSH socket route, it inherits the local `SSH_AUTH_SOCK` available to Beckon. Beckon does not request agent forwarding. The system SSH client still applies your own SSH configuration. A custom agent selected in [Rex’s Mac settings](https://www.superlogical.com/rex/docs/reference/mac-settings#ssh) may be unavailable to the CLI. If connection verification fails, check the host key, socket path and SSH agent. Beckon discards SSH error text and cannot distinguish all login failures from other connection errors.

Remote connection and individual request timeouts are two seconds. The remote CLI process gets up to 2.5 seconds for discovery or polling and four seconds for selection or verification.

## What a key remembers

A remote key belongs to the Mac that owns the pad. Exported preferences
contain machine-specific references. [Back them up privately](README.md#local-settings-and-rollback)
and verify the target and viewer on the destination Mac before using them.

The computer’s saved record ID selects the provider. The key pins the remote server, session, window, block, program and viewer client ID. No address, credentials, display name or terminal text is stored in the binding. Local Rex assignments and terminal-based binding keep their existing meanings.

Rex gives a Mac a separate client ID on each server. The remote PID can belong to SSH. Beckon verifies the local process and Unix peer, then offers sessions already attached to one connected macOS Rex viewer with the same label and version. Labels are self-reported. Rex does not prove that the two clients belong to one Mac. **Only approve a viewer you recognize.** The picker shows the ID suffix and the full ID in help. Duplicate labels or a changed viewer block the switch. If Rex assigns a new ID, refresh, choose the new viewer and review the binding again.

Each status batch checks the route and reads only the requested pins on that computer. A switch rechecks the viewer and target, requests [Go to Session](https://www.superlogical.com/rex/docs/reference/mac-actions) for that exact viewer, and waits for its acknowledgement before changing shared pane focus. Beckon skips the focus write if the pane is already selected. Missing agents and offline computers keep their assignments. No press is replayed.

[Rex’s focus operation](https://www.superlogical.com/rex/docs/reference/api#sessionfocus_block) takes a session and block ID without a window or revision precondition. A pane can move between the last check and the write, which may focus its new window. Beckon reads back the original target and reports a mismatch without trying to undo the switch. A positive readback confirms shared pane focus. Checking that the local app is frontmost cannot prove which window is visible.

## Checks

Run the standalone Lua tests with `BECKON_TEST_LUA` set to the absolute interpreter path. They use a recording fake for all selection and refusal cases. To opt into discovery and status reads on one connected computer with a reporting agent, set `BECKON_TEST_REMOTE_REX` to its exact saved name.

```sh
./swift/run-swift test --filter RexFocusTests
```

The optional read check never presses a key. A real switch with two viewers and a physical pad still needs a separately authorized test.
