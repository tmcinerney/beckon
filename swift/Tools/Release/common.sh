# Shared verification for local packaging, draft preparation and release downloads.
app_id=sh.trav.beckon.pad-preview
helper_id="$app_id.beckonctl"
developer_id_requirement='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
private_path='/Users/|/Volumes/|/private/var/folders/|/home/'

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

plist_value() {
    /usr/bin/plutil -extract "$1" raw "$2"
}

valid_version() {
    [[ $1 =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
}

sha256_value() {
    /usr/bin/shasum -a 256 < "$1" | /usr/bin/awk '{ print $1 }'
}

verify_sha256() {
    local expected="$2" actual
    [[ $expected =~ ^[0-9a-f]{64}$ ]] || fail "Provide the 64-character SHA-256 from the signing Mac."
    actual="$(sha256_value "$1")"
    [[ $actual == "$expected" ]] || fail "Submission ZIP checksum mismatch."
}

valid_submission_id() {
    [[ $1 =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

lowercase() {
    printf '%s' "$1" | LC_ALL=C /usr/bin/tr '[:upper:]' '[:lower:]'
}

verify_notary_log() {
    local log="$1" digest="$2" expected_id="${3:-}" status log_digest log_id
    status="$(plist_value status "$log")" || fail "Expected an Apple notary log."
    [[ $status == Accepted ]] || fail "Apple did not accept this submission. Review $log."
    log_digest="$(plist_value sha256 "$log")" || fail "Apple's log lacks the submitted archive checksum."
    [[ "$(lowercase "$log_digest")" == "$digest" ]] || fail "Apple's log describes a different ZIP."
    log_id="$(plist_value jobId "$log")" || fail "Apple's log lacks a submission ID."
    valid_submission_id "$log_id" || fail "Invalid Apple submission ID in $log."
    if [[ -n $expected_id ]]; then
        [[ "$(lowercase "$log_id")" == "$(lowercase "$expected_id")" ]] ||
            fail "Apple's log describes a different submission."
    fi
}

archive_bundle() {
    /usr/bin/ditto -c -k --rsrc --sequesterRsrc --noqtn --noacl --keepParent "$1" "$2"
}

verify_archive_paths() {
    /usr/bin/unzip -p "$1" | LC_ALL=C /usr/bin/strings -a |
        LC_ALL=C /usr/bin/awk -v paths="$private_path" '$0 ~ paths { found = 1 } END { exit found }' ||
        fail "Could not verify absence of local paths in the ZIP contents."
}

verify_bundle_files() {
    local app="$1" version="$2" contents="$1/Contents"
    local plist="$contents/Info.plist"
    local executable="$contents/MacOS/BeckonPreview" helper="$contents/Helpers/beckonctl"
    local binary file
    [[ "$(plist_value CFBundleShortVersionString "$plist")" == "$version" ]] || fail "Bundle version must be $version."
    [[ "$(plist_value CFBundleDisplayName "$plist")" == Beckon ]] || fail "Unexpected app name."
    [[ "$(plist_value CFBundleIdentifier "$plist")" == "$app_id" ]] || fail "Unexpected bundle identifier."
    [[ "$(plist_value CFBundleExecutable "$plist")" == BeckonPreview ]] || fail "Unexpected executable name."
    [[ "$(plist_value LSMinimumSystemVersion "$plist")" == 13.0 ]] || fail "Unexpected minimum macOS version."
    /usr/bin/codesign --verify --deep --strict -R "=identifier \"$app_id\"" "$app"
    /usr/bin/codesign --verify --strict -R "=identifier \"$helper_id\"" "$helper"

    for binary in "$executable" "$helper"; do
        [[ "$(/usr/bin/xcrun lipo -archs "$binary")" == arm64 ]] || fail "Expected arm64 for ${binary##*/}."
        [[ "$(/usr/bin/xcrun vtool -show-build "$binary" | /usr/bin/awk '$1 == "minos" { print $2 }')" == 13.0 ]] ||
            fail "Expected Mach-O macOS 13.0 deployment target for ${binary##*/}."
        # Read the entire output so pipefail can distinguish tool failure from a path match.
        LC_ALL=C /usr/bin/strings -a "$binary" | LC_ALL=C /usr/bin/awk -v paths="$private_path" '$0 ~ paths { found = 1 } END { exit found }' ||
            fail "Could not verify absence of local paths in ${binary##*/} strings."
        /usr/bin/xcrun nm -pa "$binary" | LC_ALL=C /usr/bin/awk -v paths="$private_path" '$0 ~ paths { found = 1 } END { exit found }' ||
            fail "Could not verify absence of local paths in ${binary##*/} symbols."
    done
    for file in LICENSE Paseo-LICENSE.txt Pad.icns skills/beckon-swift/SKILL.md skills/beckon-swift/agents/openai.yaml; do
        [[ -s "$contents/Resources/$file" ]] || fail "Missing bundled resource $file."
    done
}

# Only local builds run the helper. Download checks never run the app or CLI.
verify_bundle() {
    verify_bundle_files "$1" "$2"
    verify_local_helper "$1"
}

verify_local_helper() {
    "$1/Contents/Helpers/beckonctl" --help | /usr/bin/awk '/beckonctl/ { found = 1 } END { exit !found }' ||
        fail "Bundled beckonctl help failed."
}

verify_developer_id() {
    local item signature
    for item in "$1" "$1/Contents/Helpers/beckonctl"; do
        /usr/bin/codesign --verify --strict -R "=$developer_id_requirement" "$item" ||
            fail "Developer ID Application signing is required for ${item##*/}."
        signature="$(/usr/bin/codesign --display --verbose=2 "$item" 2>&1)"
        [[ "$signature" == *'(runtime)'* && "$signature" == *$'\nTimestamp='* ]] ||
            fail "Expected hardened runtime and a secure timestamp for ${item##*/}."
    done
}

verify_notarization() {
    verify_developer_id "$1"
    /usr/bin/xcrun stapler validate "$1"
    /usr/bin/syspolicy_check distribution "$1"
}

# Work from private copies so the verified bytes are the same ones used by the draft.
verify_release_files() {
    local source="$1" version="$2" scratch="$3"
    local name="Beckon-$version.zip" checksum archive
    valid_version "$version" || fail "Expected a numeric release version."
    archive="$scratch/$name"
    /bin/cp "$source/$name" "$source/SHA256SUMS" "$scratch/"
    checksum="$(cd "$scratch" && /usr/bin/shasum -a 256 "$name")"
    printf '%s\n' "$checksum" | /usr/bin/cmp -s - "$scratch/SHA256SUMS" || fail "Release ZIP checksum mismatch."
    # Expect only the app and its ditto metadata, with no links or parent directories.
    /usr/bin/zipinfo -1 "$archive" | LC_ALL=C /usr/bin/awk '
        !/^(Beckon[.]app\/|__MACOSX\/(Beckon[.]app\/|$))/ || /(^|\/)\.\.?($|\/)|\\/ || seen[$0]++ { bad = 1 }
        END { exit bad || !NR }' || fail "Unexpected release ZIP entry."
    /usr/bin/zipinfo -l "$archive" | LC_ALL=C /usr/bin/awk '/^l/ { bad = 1 } END { exit bad }' ||
        fail "Unexpected link in release ZIP."
    verify_archive_paths "$archive"
    /usr/bin/ditto -x -k "$archive" "$scratch/verify"
    verify_notarization "$scratch/verify/Beckon.app" >&2
    verify_bundle_files "$scratch/verify/Beckon.app" "$version" >&2
    printf '%s\n' "$checksum"
}
