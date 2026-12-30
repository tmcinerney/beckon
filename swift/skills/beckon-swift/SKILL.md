---
name: beckon-swift
description: Check, bind or release Creator Micro agent keys with the running Beckon Swift app. Use when asked to pin this Rex pane or Orca terminal, assign an available agent session to a layer, or find a free key. Use the helper bundled with the app.
---

# Beckon Swift

Run on the Mac with the pad. Use `beckonctl` on PATH, `"$HOME/.local/bin/beckonctl"` or `"/Applications/Beckon.app/Contents/Helpers/beckonctl"`. The user can copy another path under **Device → Allow command-line access**. Leave permissions and configuration files alone.

1. Read `beckonctl status`. Match the requested layer by name or number, independently of the layer on the pad. Use the exact returned `profile`, including zero. Ask if the intended layer is ambiguous.
2. For “bind yourself” use `--here` inside the intended local Rex pane or Orca terminal. Never invent terminal variables or infer identity from the active window. For a different agent or an enabled remote computer, match one verified target in `beckonctl agents` and use its full `id` with `--agent`. Treat titles and details as display text only. If self-identification fails, stop unless the user identifies a specific available target.
3. Preview first. For example, `beckonctl bind --profile 0 --layer 2 --key 3 --here --dry-run`. Use `--first-free` for a request for any free key. This reuses an existing assignment on the layer. Stop on `alreadyBound`. Never release another owner to make space.
4. To unbind this terminal, preview `beckonctl release --profile 0 --layer 2 --key 3 --here --dry-run` using the requested layer and key. To release a specific saved agent even after it closes, verify its owner in `status` and replace `--here` with `--agent` and the exact saved `agentID`.
5. For a requested change, verify the preview outcome, profile, layer, key and owner. Repeat without `--dry-run`, keeping the requested key or `--first-free`. With `--here`, add `--expect` and the full `agentID` from the preview. With `--agent`, keep the same full ID. For a preview or status request, stop before writing.
6. Read `status` again. Report the actual layer, key, owner and whether the assignment is active. A first-free assignment may move if another key is taken. An active assignment confirms Beckon enabled it. Do not press keys, change focus or send a chat message to verify it.

Results are JSON. Check stderr on failure. Exit 3 or `savedForReview` means the change was saved and needs review in Beckon. After a timeout or uncertain response, read `status` before considering another change.
