# Working on Beckon

Beckon is the macOS app for Creator Micro 2. Start with the [app guide](swift/README.md).
The Swift package lives under `swift/`. Run the following commands from the repository root.

## Choose the smallest useful check

- For key reports, layer selection, gestures or lighting, run `./swift/check-pad` with its simulator.
- For the app or CLI, run `./swift/check-preview` with Xcode selected. It produces reports and synthetic screenshots under the printed build directory.
- For a provider or package change, run `./swift/check-integrations`. This builds the core without optional providers and exercises a separate integration.
- For documentation, run `node scripts/check-docs.mjs` after staging new files. For the site, follow the [browser checks](site/README.md#local-preview).
- For packaging, use the [distribution checks](swift/RELEASING.md#check-the-build) to verify an ad hoc build locally.

## Preserve the boundaries

- `CreatorMicroMonitor` owns device I/O, key attribution, saved preferences and approval. `BeckonPreview` owns the Mac UI. Keep device writes out of SwiftUI views.
- Keep provider discovery, verification and focus inside the provider. Use the [IntegrationKit contracts](swift/IntegrationKit/README.md) and register optional providers in `BundledIntegrations`. Keep the core usable with none installed.
- `BeckonCommands` is shared by the app and `beckonctl`. The app validates commands and owns the pad. Keep the [CLI guide](swift/BindingRequests.md), [agent skill](swift/skills/beckon-swift/SKILL.md) and examples consistent.
- Inspect the UI with `--paused`. Use synthetic fixtures for tests and screenshots. A simulated reply cannot establish physical light output or foreground focus. Report live [device checks](swift/DEVICE-CHECKS.md) separately.
- Preserve the user's Input mapping, saved bindings and permissions. Keep local exports, app paths, session identifiers, signing material and live logs private. Use the [security policy](SECURITY.md) for reports.
