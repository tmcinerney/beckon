# Add actions to Beckon

Use the smallest option that can describe the behavior. The [app guide](../README.md#optional-integrations-and-presets)
covers enabling an installed integration. A Swift provider can live in its
own repository and becomes part of the app when built. A shortcut preset
is data you can import without recompiling.

| Need | Where to put it |
| --- | --- |
| Focus a running app | Pick the app under **Key → Assign…** |
| Send a shortcut to the foreground app or mirror a key down and up globally | Record a shortcut under **Key → Assign…** |
| Choose a color or animate one key | Open Key light on its binding |
| Offer a named set of app shortcuts | Import a JSON preset |
| Discover targets, act on a specific session or report live status | Register a Swift package |

## Share named shortcuts

Copy [WritingTools.json](../Examples/WritingTools.json) and change the app ID, titles and key combinations. Choose **Device → Integrations → Add Preset…**. Review the full list before adding it to a draft.

- Use version 1, a unique ID like `preset.example.writing` and one bundle identifier. Include the five fields in the example.
- Supply 1–16 distinct titles and distinct shortcuts. Use the displayed modifier order, for example `⌃⌥⌘D`. Each shortcut includes Command and a US letter or digit. Q and W are reserved.
- Keep the file under 16 KiB. The importer accepts data only. It cannot install code, change key assignments, launch apps or request permissions.
- A preset stays on the Mac. The saved binding refers to its ID, app path, bundle ID and exact shortcut. The app must be running when you choose the action and in front when you use it. A new row at the same index cannot replace a missing destination.

## Build an integration in a separate repository

[StudioSessions](../Examples/StudioSessions) is a standalone example with simulated sessions. The example imports only `BeckonActions`. The host links reviewed Swift code at build time. There is no runtime loader for untrusted executable plug-ins. Compiled code has the host app’s privileges. Review it before building.

1. Make a Swift package that exports a library. Point its [local dependency](https://docs.swift.org/main/documentation/packagedescription/package/dependency/package%28path%3A%29/) to this same `IntegrationKit` directory. Reference `.product(name: "BeckonActions", package: "IntegrationKit")` from the library target. Use one checkout of the kit throughout the graph.
2. Implement [ActionProvider](Sources/BeckonActions/ActionProvider.swift). Return an [Integration](Sources/BeckonActions/Integration.swift) whose factory builds the providers. The IDs declared in `actions` must match the providers exactly. Give each integration and action a stable, namespaced ID. Increment `revision` when approved behavior changes.
3. Add the package path in [the app manifest](../Package.swift), then add its product to the `bundled` dependencies. For the example in this tree, add `.package(path: "Examples/StudioSessions")` to the dependency list and `.product(name: "StudioSessions", package: "StudioSessions")` alongside `"RexFocus"` in the non-core build.
4. In [BundledIntegrations.swift](../Sources/BundledIntegrations/BundledIntegrations.swift), import the module inside the optional build guard and append `StudioSessions.integration` to the optional list. Rebuild and enable **Studio** in **Device → Integrations**. The same editor, review and service handle these actions without provider-specific views.

## What an action supplies

- **Descriptor** gives the picker a name, setup hints, empty state and disclosure. The trigger is a tap operation or a held pair. The host can dispatch a tap operation on a tap, double tap or long press. The optional agent role enables agent suggestions and status light controls.
- **Title** gives a human-readable label for saved identifiers without launching an app or contacting a client. The exact reference stays separate from the label and list position.
- **Manual entry** is optional. Supply a `ManualActionEntry` descriptor to collect a label and a target such as a conversation link. Parse and validate it without I/O. Discovery validates the saved reference again before the operation becomes available.
- **Discover** returns the current choices and resolves saved references without performing actions. Use `displayTitle` for a fresh name without changing the saved identity. Return an unavailable result when the original target is missing or ambiguous. Bind operations to the client discovered at review and recheck it immediately before acting. Support cancellation and impose timeouts on external requests.
- **Tap** performs the requested operation. **Hold** returns a release closure after a successful down. Release must stay safe when the target disappears or permission changes.
- **Errors** normally withdraw the provider’s operations on failure. Use [TargetSpecificActionError](Sources/BeckonActions/TargetSpecificActionError.swift) only when the failure is confined to one destination and all other operations remain trustworthy.
- **Activity** is optional. Share one [source](Sources/BeckonActions/ActionActivity.swift) across a client’s actions and respond only for requested identifiers. Omit stale observations. Report a phase and selection. Beckon maps these to colors, animations and power limits.

Beckon owns profiles, layers, key groups, gestures, review, transport and lighting. The provider never needs to parse hardware reports. A key press overrides status until release. The active app link, available integrations and targets assigned on each layer are independent.

## Offer targets to terminal sessions

The [agent CLI](../BindingRequests.md) uses the same provider as the picker.
A descriptor with the agent role and tap trigger makes available choices
discoverable by `beckonctl agents`. Include at least one destination parameter
that identifies the specific session. The host derives a stable ID from
each action reference. Keep mutable names and activity out of that reference.
`--agent ID` works without extending the command parser. For `--here`, supply
the local provider’s `terminalVariable` and a matching verified terminal
identity on the choice. Leave it unset for remote providers. The client sends only explicitly
supported terminal variables. Adding another variable needs a client change.

## Local verification

From the repository root on a Mac with Xcode, run `./swift/check-integrations`. The script builds a core executable and checks that it excludes the optional Rex, Orca and Claude providers. It then rebuilds a disposable host with Studio in a sibling package. A native picker test selects a target, saves and reloads the binding’s light, executes a simulated action and checks the selection change. A second test binds and releases a Studio session through the command handler. The script never opens the installed app or the physical device.

For a minimal app use `BECKON_CORE_ONLY=1 ./swift/build-preview`. Compiled optional integrations start disabled in the standard build. Removing a module or switching it off preserves saved assignments. Missing providers cannot execute them.
