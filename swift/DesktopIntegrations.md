# Desktop integrations

Enable the optional Orca or Claude Desktop integration under **Device → Integrations**. Use **Key → Assign…** on the layer you want to configure. Each assignment keeps the target you chose.

## Orca

Beckon lists local terminal agents and native chats separately. A terminal binding requires one live pane for the saved agent session. On each press, Beckon rechecks the terminal’s handle, incarnation, worktree and running Orca instance. Orca must confirm navigation to the same handle, tab and workspace. [Orca CLI terminals](https://orca.dev/docs/cli/reference#terminals), [terminal switch receipt in Orca 1.4.328](https://github.com/stablyai/orca/blob/v1.4.328/src/main/runtime/terminal/focus/terminal-focus.ts)

When navigation succeeds, Beckon asks macOS to bring the same running Orca process forward. Beckon reports **Selected in the background** if Orca confirms the switch and stays behind another app. If Orca quits during the activation request, macOS may reopen it and Beckon requires a fresh review. Orca’s activity read shows the reviewed agent’s phase and provides no selected-tab indication. [Apple app activation API](<https://developer.apple.com/documentation/appkit/nsworkspace/openapplication(at:configuration:completionhandler:)>)

Native chat rows say **Open in Orca**. In [Orca 1.4.328](https://github.com/stablyai/orca/blob/v1.4.328/src/cli/specs/chat.ts), the chat CLI supports `chat rename`. Selecting an existing native chat still requires opening it in Orca. See the [Orca CLI reference](https://orca.dev/docs/cli/reference#chats).

Beckon tracks the upstream requests for native chat focus. In the linked proposal, the handler can select the successor to a cleared chat while returning the original Orca session ID in the receipt. Beckon needs a released command that selects the exact tab or reports its absence, with a receipt identifying the tab it navigated to. An Orca upgrade alone does not enable native-chat bindings. [CLI/plugin request #42069](https://github.com/stablyai/orca/issues/42069), [exact focus request #69992](https://github.com/stablyai/orca/issues/69992), [proposed focus command #70179](https://github.com/stablyai/orca/pull/70179), [reviewed focus handler](https://github.com/stablyai/orca/blob/1b2c694cde7d5ec38a36211997971a6135a7892e/src/main/runtime/rpc/methods/structured-sessions/conversation/structured-agent-session-focus.ts)

## Claude Desktop

1. Find your existing chat in Claude. Copy its `https://claude.ai/chat/…` address from your browser’s address bar. You can also use the conversation UUID or a `claude://claude.ai/chat/…` link. The chat can stay private. [Claude desktop links](https://support.claude.com/en/articles/14729294-open-claude-desktop-with-a-link)
2. In Beckon, choose **Add conversation**, give the key a short label, and paste the address or ID. Keep one signed copy of Claude Desktop open to review the binding. Beckon asks macOS to deliver the link to that reviewed app. If Claude quits during the handoff, macOS may reopen it. [Claude’s macOS signature requirement](https://support.claude.com/en/articles/18483812-set-up-computer-use-for-team-and-enterprise-plans), [Apple URL handoff API](<https://developer.apple.com/documentation/appkit/nsworkspace/open(_:withapplicationat:configuration:completionhandler:)>)
3. On a press, check that Claude shows the intended chat. A macOS receipt confirms link delivery to the reviewed process. Claude may show recent chats if it cannot resolve the ID. [Claude desktop links](https://support.claude.com/en/articles/14729294-open-claude-desktop-with-a-link)

Beckon resolves saved links without learning which chats exist or reading their content. Claude’s chat search is an in-app feature. Its personal export includes chat history and is a point-in-time download. The Enterprise Compliance API can list chats with organization-wide access, and the Agent SDK lists its own Claude Code sessions. Automatic discovery in Beckon needs an official user-scoped way to list the existing Claude Desktop chat IDs and titles. [In-app chat search](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context), [personal export](https://support.claude.com/en/articles/9450526-export-your-claude-data), [Compliance API access](https://platform.claude.com/docs/en/manage-claude/compliance-api-access), [Agent SDK session browser](https://platform.claude.com/cookbook/claude-agent-sdk-05-building-a-session-browser)

## ChatGPT Desktop and Codex Micro

Use ChatGPT’s Codex Micro settings for its native chat keys, status lights and commands. For an exact chat assignment, choose **Custom assignments**. The default follows recently updated chats and can move a chat to a different key. [ChatGPT Codex Micro guide](https://learn.chatgpt.com/docs/features/codex-micro#read-and-switch-chats-with-agent-keys)

To hand the device to ChatGPT, choose **Stop listening** in Beckon before using ChatGPT’s Micro controls. To return it to Beckon, quit ChatGPT and choose **Start listening** or **Try again** in Beckon. Beckon conservatively checks for the running `com.openai.codex` app, including when ChatGPT’s Micro settings are inactive. The installed `ChatGPT.app` identifies itself with that bundle ID. A public device-ownership handoff would be needed before relaxing the guard. [ChatGPT device setup and connection troubleshooting](https://learn.chatgpt.com/docs/features/codex-micro)

ChatGPT Desktop also supports `codex://threads/<thread-id>` links to local Codex chats. The link covers chat navigation. A Beckon key that opens it would still require a safe way for the two apps to hand off the pad. [ChatGPT desktop deep links](https://learn.chatgpt.com/docs/app/commands#deep-links)
