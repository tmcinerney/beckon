# Signed macOS installation

The native companion and the input daemon are different processes. Packaging a
signed GUI that launches an ad-hoc-signed daemon does not give that daemon a stable
signing identity.

## Bundle layout

`scripts/macos/bundle.py` stages a new, standalone `Beckon.app`:

- `Contents/MacOS/BeckonCompanion`: existing Swift configuration companion.
- `Contents/MacOS/beckon`: Rust CLI and daemon (`beckon daemon`).
- `Contents/Frameworks`: copied non-system dylibs, with bundle-relative load paths.

The stable bundle identifier is `sh.trav.beckon`; the embedded daemon is signed
as `sh.trav.beckon.agent`. Keep the same Developer ID team across releases.
The companion does not acquire device access or launch another daemon on opening.
Existing explicit Connect behavior is unchanged.

Build the Swift input with the documented `swift/run-swift` wrapper. Supply a
verified Rust package executable, not a wrapper or an arbitrary working-tree build:

```sh
nix develop --command python3 -B scripts/macos/bundle.py \
  --daemon /absolute/verified/package/bin/beckon \
  --companion /absolute/verified/beckon-configuration \
  --output /absolute/new/staging/Beckon.app \
  --version 0.5.0 --build 20261120.1 \
  --identity 'Developer ID Application: Your Name (TEAMID)'
```

Use a new `.app` output in a dedicated build or temporary staging directory.
Before writing, the script checks both the absolute supplied path and its
symlink-resolved path. It rejects existing outputs (including dangling symlinks),
any `.app` ancestor, any directory named `Applications` at any depth, and paths
under `/System`, `/Library`, `/nix/store` or the current user's `~/Library`.
Ancestor and protected-root comparisons are case-insensitive; protected roots
are also symlink-resolved. Thus `/Applications`, `~/Applications`, other users'
Applications directories and mounted-volume Applications directories are not
staging destinations. Ordinary build/temp paths and symlink aliases into safe
staging directories remain allowed. These conservative checks do not discover
every custom live installation path or protect against concurrent filesystem
changes; use a staging directory you control, separate from any live installation.

Only `/usr/lib/` and `/System/Library/` dependency paths are exempt from copying.
References beginning with either prefix and containing a `..` component fail
closed during both initial inspection and final dependency validation, even if
the traversal would remain inside the system directory. This check does not
require cached system dylibs to exist on disk.

Omit `--identity` for unsigned staging. Staged unsigned inputs have been modified and
their original signatures must not be treated as valid. Signing happens inside-out,
with hardened runtime and secure timestamps; no private keys are exported.
The script never installs, launches, registers a service, uploads for notarization,
changes configuration, or grants/resets permissions. Failed stages are left for
inspection, not retried or automatically removed.

The final signing step verifies structural signature validity. Independently check
the certificate/team and designated requirements of the bundle and daemon before
installation. A valid signature is not proof of notarization, Gatekeeper acceptance,
permission retention, device behavior, or compatibility with an installed version.

## Managed deployment contract

Distribute an immutable signed artifact and pin its exact hash. Do not sign
in-place in `/nix/store`, put private signing keys in Nix inputs, or sign as a side
effect of each host activation.

The managed app installation, CLI entry point and LaunchAgent must all select the
same signed artifact. The LaunchAgent must execute the embedded daemon with the
`daemon` argument, retain the existing state directory and use Interactive process
scheduling. Do not leave an old Nix daemon active alongside it.

Canonical device configuration must include the intended microphone hold grace
and Enter action, matching the device's existing keymap. Preserve the binding
ledger, presentation settings and other layers; packaging does not change them.

Before changing an active installation, pin/check its actual process, launch
configuration and state; obtain explicit switch approval; back up changed files;
and prepare user-gated recovery. No automatic rollback or permission database reset.
The installed bundle location must be consistent across updates.

## Acceptance

1. Verify bundle/helper signatures, team and all bundled dependency paths.
2. Verify one daemon owns the socket, uses the intended config, and has its actual
   Input Monitoring and posting permissions.
3. Observe macOS's permission attribution to the bundle/helper; do not infer it
   from the GUI's name.
4. Install a second correctly signed build and verify permissions remain granted
   in the newly running process. Static designated-requirement compatibility alone
   is not a TCC acceptance test.
5. Test mic, Enter tap and held Cmd+Enter separately with the user.

Known capture/lighting timing failures are not fixed by signing. Report installation
acceptance independently from physical control reliability. Another session may
own cleanup; do not remove its recovery builds or permission entries implicitly.
