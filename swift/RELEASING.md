# Releasing Beckon for macOS

Beckon ships as an Apple Silicon app for macOS 13 and later. The release tag
and ZIP follow the app's version, for example `v0.12.0` and
`Beckon-0.12.0.zip`. The ZIP contains `Beckon.app` and its bundled
`beckonctl` helper. Keep the existing bundle and helper identifiers so
macOS can recognize upgrades signed by the same team.

## Check the build

Use an Apple Silicon Mac with Xcode 27 selected. Run from the repository root.

```sh
./swift/check-preview
./swift/check-integrations
archive="$(./swift/Tools/Release/package --check)"
./scripts/check-download "$archive"
```

The **Swift app and CLI** job runs these checks on pull requests, in the
merge queue and on pushes to `main` and `v*` tags. It builds a
checksum-verified [Lua interpreter](https://www.lua.org/ftp/) for the Rex
fixtures. For a tagged build it also checks the tag against the app
version. **Docs and site** validates links, workflows and the
[website](../site/README.md). CodeQL scans JavaScript and Actions workflows.
Dependency review checks pull requests for new high and critical
vulnerabilities, including development dependencies. The Swift job
needs no signing secrets or device permissions.

The `-local.zip` is ad hoc signed and intended for these checks. The package
script verifies both binaries' architecture, deployment target, local-path
scrubbing and signatures, then extracts the ZIP and repeats those checks.
The local check requires neither an Apple account nor a connected pad.
The download tests confirm that an ad hoc build, a stale checksum, an
extra file and a symlink cannot pass as a release.

## Sign and notarize

Use a clean checkout of the reviewed commit. Set `version` to the exact
`CFBundleShortVersionString` in `swift/build-preview` and increment
`CFBundleVersion` for each packaged update. Use the project's Developer ID
Application identity for signing and its matching `notarytool` Keychain
profile for submission. Keep each credential in the Keychain on the Mac
that uses it. See [Apple's notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow/).

### Signing and submission on separate Macs

On the signing Mac, set `identity` to the local Developer ID Application
certificate selector, then build and sign the exact ZIP that will go to Apple.

```sh
version=0.12.0
signed_zip="$(./swift/Tools/Release/package --prepare "$version" "$identity")"
prepared_directory="$(dirname "$signed_zip")"
digest="$(cat "$prepared_directory/SUBMISSION_SHA256")"
printf '%s\n' "$digest"
```

Keep the prepared directory on the signing Mac. Copy the ZIP and the sibling
`swift/Tools/Release/notary` and `swift/Tools/Release/common.sh` files to a
private, writable directory on the submitting Mac. The command keeps the
submission ID and log in a new folder alongside the ZIP. Use the SHA-256
printed on the signing Mac as `digest`. Set `signed_zip` to the local copy.
The submitting Mac needs `notarytool` from Xcode or the Command Line Tools
and its local Keychain profile.

```sh
./notary --check "$signed_zip" "$digest"
```

Once the release owner approves this submission to Apple, set `profile` to
the submitting Mac's Keychain profile and submit the verified ZIP.

```sh
notary_log="$(./notary --submit "$signed_zip" "$digest" "$profile")"
```

If the wait times out, use `./notary --resume "$signed_zip" "$digest"
"$profile" "$submission_id"` with the existing ID printed by the command.
Review the returned `notary-log.json` and its warnings. Transfer that log
back to the signing Mac and set `notary_log` to its local path there. On
the original clean checkout, finalize the package.

```sh
archive="$(./swift/Tools/Release/package --finish "$prepared_directory" "$notary_log")"
package_directory="$(dirname "$archive")"
```

Finalization checks the source commit and matches Apple's reported SHA-256 to
the original ZIP. The signing Mac fetches the ticket from Apple with `stapler`
and attaches it to the app extracted from that ZIP. The package preserves
both signed executables byte-for-byte and verifies the final archive against
macOS distribution policy. See [Apple's Gatekeeper troubleshooting guide](https://developer.apple.com/forums/thread/706379).

### Signing and submission on one Mac

After the release owner approves submission to Apple, set `identity` and
`profile` to the local selectors and run all three steps together.

```sh
version=0.12.0
archive="$(./swift/Tools/Release/package --notarize "$version" "$identity" "$profile")"
package_directory="$(dirname "$archive")"
```

Both routes use secure timestamps and the hardened runtime. Review the
notary log before sharing the final `Beckon-$version.zip` and `SHA256SUMS`.
The work directory also contains local verification files.

Test the final ZIP on a clean supported Apple Silicon Mac as a downloaded
app. Verify Gatekeeper launch, permissions and relaunch, opening at login,
device listening and shortcuts. Exercise the documented upgrade from the
old installation and verify preferences and permissions using the same
signing team.

## Prepare the GitHub release

Set `repository` to the GitHub owner and repository name and `notes` to the
reviewed release-notes file. Preview the verified assets, source commit and
notes locally.

```sh
./swift/Tools/Release/draft "$repository" "$version" "$package_directory" "$notes"
```

After approval to create and push the release tag, push the exact
`v$version` ref for the verified source commit. Check the tag run before
creating a draft. After approval for the
GitHub release draft, run the same command adding `--create-draft`. The
script checks the existing remote tag against the package's source commit
and leaves the draft unpublished. Follow the draft link and verify the tag,
notes and both assets before separately approving publication. If an
upload fails partway, inspect the existing draft before retrying. See
[GitHub CLI release creation](https://cli.github.com/manual/gh_release_create).

## Check the published download

For a stable release the read-only [download check](../.github/workflows/release-check.yml)
fetches both public files, compares the checksum, inspects the ZIP entries
and checks the app version, bundled helper, signatures, stapled ticket
and Gatekeeper assessment. It never runs either downloaded binary. You can
repeat the same verification locally in a new, empty directory.

```sh
download_dir="$(mktemp -d)"
gh release download "v$version" --repo "$repository" --dir "$download_dir" \
  --pattern "Beckon-$version.zip" --pattern SHA256SUMS
./swift/Tools/Release/verify "$version" "$download_dir"
```

Compare the printed digest with the signing Mac's final checksum before
updating the tap. The [website deployment](../site/README.md#publish)
reads the latest public release when explicitly started. Check the new
download link, package and release notes on the deployed page before
directing users there.

## Homebrew

Update the existing Beckon cask after the GitHub release and installation
migration have been verified. Point the cask to the released tag and ZIP,
update its SHA-256 from the final release and use the `Beckon.app` bundle.
Verify the cask upgrade and the migrated installation before publishing the
tap change. See the [Homebrew Cask Cookbook](https://docs.brew.sh/Cask-Cookbook).
