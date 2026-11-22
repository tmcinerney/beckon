#!/usr/bin/env python3
"""Stage a standalone macOS bundle. Never install, launch, or change permissions."""

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess


BUNDLE_ID = "sh.trav.beckon"
AGENT_ID = BUNDLE_ID + ".agent"
COMPANION_EXECUTABLE = "BeckonCompanion"
DAEMON_EXECUTABLE = "beckon"


def run(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout


def dependencies(output):
    # otool's first line names the inspected image; remaining lines are LC_LOADs.
    result = []
    for line in output.splitlines()[1:]:
        match = re.match(r"\s+(.+?) \(compatibility version ", line)
        if match:
            result.append(match.group(1))
    return result


def system_library(path):
    # AIDEV-NOTE: Fail closed on traversal; cached system dylibs need not exist on disk.
    if ".." in Path(path).parts and path.startswith(("/usr/lib/", "/System/Library/")):
        raise ValueError(f"system dependency contains traversal: {path}")
    return path.startswith(("/usr/lib/", "/System/Library/"))


def validate_output(output):
    if output.suffix != ".app" or output.exists() or output.is_symlink():
        raise ValueError("staging output must be a new .app path (never overwrite or follow a symlink)")
    protected_roots = (Path("/System"), Path("/Library"), Path("/nix/store"), Path.home() / "Library")
    protected = {
        Path(str(candidate).casefold())
        for root in protected_roots
        for candidate in (root.absolute(), root.resolve())
    }
    # AIDEV-NOTE: Check both views so neither symlinks nor '..' hide an app/install ancestor.
    for candidate in (output.absolute(), output.resolve()):
        if any(parent.suffix.casefold() == ".app" for parent in candidate.parents):
            raise ValueError("staging output must not be inside another .app")
        if any(parent.name.casefold() == "applications" for parent in candidate.parents):
            raise ValueError("staging output must not be inside an Applications directory")
        if any(Path(str(candidate).casefold()).is_relative_to(root) for root in protected):
            raise ValueError("staging output must not be inside a protected installation root")


def info(version, build):
    if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", version):
        raise ValueError("version must be numeric major.minor[.patch]")
    if not re.fullmatch(r"\d+(?:\.\d+){0,2}", build):
        raise ValueError("build must be numeric, with at most three components")
    return {
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleName": "Beckon",
        "CFBundleDisplayName": "Beckon",
        "CFBundleExecutable": COMPANION_EXECUTABLE,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        # The companion supports 13, but the verified Rust package targets 14.
        "LSMinimumSystemVersion": "14.0",
        "NSHighResolutionCapable": True,
    }


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def stage(daemon, companion, output, version, build):
    metadata = info(version, build)
    for source in (daemon, companion):
        if not source.is_file():
            raise ValueError(f"missing input executable: {source}")
    validate_output(output)
    contents = output / "Contents"
    binaries = contents / "MacOS"
    frameworks = contents / "Frameworks"
    binaries.mkdir(parents=True)
    frameworks.mkdir()
    (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
    shutil.copy2(daemon, binaries / DAEMON_EXECUTABLE)
    shutil.copy2(companion, binaries / COMPANION_EXECUTABLE)
    copied = {}
    visiting = set()

    def relocate(image):
        if image in visiting:
            return
        visiting.add(image)
        for dependency in dependencies(run("/usr/bin/otool", "-L", str(image))):
            if system_library(dependency):
                continue
            # A dylib's own LC_ID is included by otool -L.
            if dependency == "@rpath/" + image.name and image.parent == frameworks:
                continue
            if not dependency.startswith("/"):
                raise ValueError(f"unresolved dependency {dependency} in {image}")
            source = Path(dependency).resolve(strict=True)
            destination = frameworks / Path(dependency).name
            previous = copied.get(destination.name)
            if previous and previous != source:
                raise ValueError(f"dependency name collision: {destination.name}")
            if previous is None:
                copied[destination.name] = source
                shutil.copy2(source, destination)
                destination.chmod(destination.stat().st_mode | 0o200)
                run("/usr/bin/install_name_tool", "-id",
                    "@rpath/" + destination.name, str(destination))
                relocate(destination)
            prefix = "@loader_path/" if image.parent == frameworks else "@loader_path/../Frameworks/"
            image.chmod(image.stat().st_mode | 0o200)
            run("/usr/bin/install_name_tool", "-change", dependency,
                prefix + destination.name, str(image))

    for binary in (binaries / DAEMON_EXECUTABLE, binaries / COMPANION_EXECUTABLE):
        relocate(binary)
    # Verify every non-system reference resolves inside this bundle.
    for image in (*binaries.iterdir(), *frameworks.iterdir()):
        for dependency in dependencies(run("/usr/bin/otool", "-L", str(image))):
            if system_library(dependency):
                continue
            if image.parent == frameworks and dependency == "@rpath/" + image.name:
                continue
            if not dependency.startswith("@loader_path/"):
                raise ValueError(f"external dependency remains: {dependency}")
            resolved = (image.parent / dependency.removeprefix("@loader_path/")).resolve()
            if not resolved.is_relative_to(output.resolve()) or not resolved.is_file():
                raise ValueError(f"unresolved bundled dependency: {dependency}")
    return {
        "bundle_id": BUNDLE_ID,
        "agent_id": AGENT_ID,
        "version": version,
        "build": build,
        "input_sha256": {"daemon": digest(daemon), "companion": digest(companion)},
        "bundled_libraries": {name: str(source) for name, source in copied.items()},
        "installed": False,
        "launched": False,
        "notarized": False,
    }


def sign(output, identity):
    # AIDEV-NOTE: Sign leaf code first; --deep is verification-only, not signing.
    for library in sorted((output / "Contents/Frameworks").iterdir()):
        run("/usr/bin/codesign", "--force", "--sign", identity, "--timestamp",
            "--options", "runtime", str(library))
    run("/usr/bin/codesign", "--force", "--sign", identity, "--timestamp",
        "--options", "runtime", "--identifier", AGENT_ID,
        str(output / "Contents/MacOS/beckon"))
    run("/usr/bin/codesign", "--force", "--sign", identity, "--timestamp",
        "--options", "runtime", str(output))
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(output))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--daemon", type=Path, required=True)
    parser.add_argument("--companion", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--identity", help="optional codesign identity; otherwise unsigned staging only")
    args = parser.parse_args()
    receipt = stage(args.daemon, args.companion, args.output, args.version, args.build)
    if args.identity:
        sign(args.output, args.identity)
    receipt["developer_signed"] = bool(args.identity)
    receipt["output"] = str(args.output)
    print(json.dumps(receipt, indent=2))


if __name__ == "__main__":
    main()
