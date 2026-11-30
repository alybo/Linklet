#!/usr/bin/env python3
"""Build a local Linklet.app, refreshing the compatible converter pin first."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
PROJECT = ROOT / "Linklet/Linklet.xcodeproj"
PROJECT_FILE = PROJECT / "project.pbxproj"
LOCK = PROJECT / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
NOTICE = ROOT / "Linklet/Linklet/Resources/AdGuard/NOTICE.txt"
CONVERTER = "https://github.com/AdguardTeam/SafariConverterLib.git"
REVIEWED_CONVERTER_BUILD_FILES = {
    "Package.swift": "27eae17d49bee0df89013d04d591fa122bef8b981335206d9cb3c89b2656d6b7",
    "Plugins/GenerateVersion/plugin.swift": "b32895a75f5791c65589eec7166be16087f1db2f084c689b15b525d447973829",
}


def latest_converter_tag(refs: str, major: int) -> tuple[tuple[int, int, int], str]:
    tags = {}
    peeled = {}
    pattern = re.compile(r"([0-9a-f]{40})\s+refs/tags/v(\d+)\.(\d+)\.(\d+)(\^\{\})?")
    for line in refs.splitlines():
        match = pattern.fullmatch(line)
        if match is None:
            continue
        revision, tag_major, minor, patch, is_peeled = match.groups()
        version = (int(tag_major), int(minor), int(patch))
        if version[0] == major:
            (peeled if is_peeled else tags)[version] = revision
    if not tags:
        raise ValueError(f"No stable SafariConverterLib {major}.x release tags")
    latest = max(tags)
    return latest, peeled.get(latest, tags[latest])


def refresh_converter(build_command: list[str]) -> dict[Path, bytes]:
    notice = NOTICE.read_text()
    pin = re.search(r"^Version: (\d+)\.(\d+)\.(\d+)\nRevision: ([0-9a-f]{40})$", notice, re.MULTILINE)
    if pin is None:
        raise ValueError("Missing SafariConverterLib version and revision in NOTICE.txt")
    current = tuple(map(int, pin.groups()[:3]))
    old_revision = pin[4]
    refs = subprocess.check_output(
        ["git", "ls-remote", "--tags", CONVERTER, f"refs/tags/v{current[0]}.*"],
        text=True, timeout=20,
    )
    latest, revision = latest_converter_tag(refs, current[0])
    if latest <= current:
        print(f"SafariConverterLib {'.'.join(map(str, current))} is current", flush=True)
        return {}
    project = PROJECT_FILE.read_text()
    old_requirement = f'repositoryURL = "{CONVERTER}"; requirement = {{kind = revision; revision = {old_revision}; }};'
    if project.count(old_requirement) != 1:
        raise ValueError("SafariConverterLib pin differs from NOTICE.txt")
    saved = {path: path.read_bytes() for path in (PROJECT_FILE, LOCK, NOTICE)}
    version = ".".join(map(str, latest))
    try:
        PROJECT_FILE.write_text(project.replace(old_requirement, old_requirement.replace(old_revision, revision)))
        subprocess.run([*build_command, "-resolvePackageDependencies"], check=True)
        pins = json.loads(LOCK.read_text())["pins"]
        if not any(pin["identity"] == "safariconverterlib" and pin["state"]["revision"] == revision for pin in pins):
            raise ValueError("Xcode did not resolve the requested SafariConverterLib revision")
        NOTICE.write_text(notice[:pin.start()] + f"Version: {version}\nRevision: {revision}" + notice[pin.end():])
    except BaseException:
        restore(saved)
        raise
    print(f"Updated SafariConverterLib to {version} ({revision[:7]})", flush=True)
    return saved


def restore(saved: dict[Path, bytes]) -> None:
    for path, contents in saved.items():
        path.write_bytes(contents)


def reviewed_plugin_flags(checkouts: Path) -> list[str]:
    converter = checkouts / "SafariConverterLib"
    # Xcode's flag is invocation-wide. Keep its normal checks when another
    # package introduces a build tool or the reviewed plugin or manifest changes.
    for relative, digest in REVIEWED_CONVERTER_BUILD_FILES.items():
        path = converter / relative
        if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            return []
    for pin in json.loads(LOCK.read_text())["pins"]:
        name = pin["location"].rstrip("/").rsplit("/", 1)[-1].removesuffix(".git")
        if name == "SafariConverterLib":
            continue
        manifests = list((checkouts / name).glob("Package*.swift"))
        if not manifests or any(re.search(r"\.buildTool\s*\(", path.read_text()) for path in manifests):
            return []
    return ["-skipPackagePluginValidation"]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--derived-data", type=Path, default=ROOT / "build/local/DerivedData")
    parser.add_argument("--packages-dir", type=Path)
    parser.add_argument("--skip-converter-update", action="store_true")
    args = parser.parse_args()
    derived_data = args.derived_data.resolve()
    command = [
        "xcodebuild", "-project", str(PROJECT), "-scheme", "Linklet",
        "-sdk", "macosx", "-derivedDataPath", str(derived_data),
    ]
    if args.packages_dir:
        command += ["-clonedSourcePackagesDirPath", str(args.packages_dir.resolve())]
    checkouts = (args.packages_dir or derived_data / "SourcePackages").resolve() / "checkouts"
    saved = {}
    if not args.skip_converter_update:
        try:
            saved = refresh_converter(command)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            print(f"Converter refresh unavailable; using the locked package: {error}", file=sys.stderr, flush=True)
    try:
        if not (checkouts / "SafariConverterLib/Package.swift").exists():
            subprocess.run([*command, "-onlyUsePackageVersionsFromResolvedFile", "-resolvePackageDependencies"], check=True)
        subprocess.run([
            *command, "-configuration", "Release", "-destination", "generic/platform=macOS",
            "-disableAutomaticPackageResolution", "-skipPackageUpdates",
            *reviewed_plugin_flags(checkouts),
            "ARCHS=arm64 x86_64", "ONLY_ACTIVE_ARCH=NO", "CODE_SIGNING_ALLOWED=NO", "build",
        ], check=True)
    except BaseException:
        restore(saved)
        raise
    print(derived_data / "Build/Products/Release/Linklet.app")


if __name__ == "__main__":
    main()
