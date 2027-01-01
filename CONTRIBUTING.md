# Contributing to Beckon

A Creator Micro 2 is optional for development. With Xcode 27 selected on
an Apple silicon Mac, [build the app paused](swift/README.md#build-from-source)
to inspect the editor. `./swift/check-pad` runs the simulated device and
recording fixtures without controlling the pad.

## Prepare a change

1. Describe the specific interaction or failure. Include a small reproducible
   example using invented keys, layer names and session IDs.
2. Add a focused regression test. For a new action, start with the
   [integration example](swift/IntegrationKit/README.md). For a CLI change
   exercise the preview, save and refusal paths with a local fixture.
3. Run the [relevant checks](AGENTS.md#choose-the-smallest-useful-check).
   Update the guide for any command, setting or behaviour that changed.

## Open a pull request

Explain how to verify the change and what you tested. Separate browser,
simulator and physical results. For UI changes use the synthetic app
screenshots from `check-preview`. For hardware results include the transport
and firmware if known. Leave private configuration and raw activity out.

[Report vulnerabilities privately](SECURITY.md). Keep packaged apps and
signing material out of pull requests.
