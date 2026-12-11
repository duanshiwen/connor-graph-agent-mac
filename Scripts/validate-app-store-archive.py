#!/usr/bin/env python3
"""Check local Mac archive structure/signing, without claiming Apple acceptance."""
import argparse
import datetime
from pathlib import Path
import plistlib
import subprocess
import sys


def run(*args):
    return subprocess.check_output(args, stderr=subprocess.PIPE)


def check(archive, allow_unsigned=False, team_id=None):
    apps = list((archive / "Products/Applications").glob("*.app"))
    if len(apps) != 1:
        raise ValueError("archive must contain exactly one app in Products/Applications")
    app = apps[0]
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    required = ["CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion",
                "NSCameraUsageDescription", "NSMicrophoneUsageDescription",
                "NSContactsUsageDescription", "NSCalendarsFullAccessUsageDescription",
                "NSLocationWhenInUseUsageDescription", "NSSpeechRecognitionUsageDescription"]
    for key in required:
        if not str(info.get(key, "")).strip():
            raise ValueError(f"missing Info.plist value: {key}")
    if info.get("ConnorDistributionChannel") != "app-store":
        raise ValueError("archive was not built with the AppStore configuration")
    if info.get("LSApplicationCategoryType") != "public.app-category.productivity":
        raise ValueError("missing productivity category")
    manifest = app / "Contents/Resources/PrivacyInfo.xcprivacy"
    privacy = plistlib.loads(manifest.read_bytes())
    categories = {entry["NSPrivacyAccessedAPIType"] for entry in privacy["NSPrivacyAccessedAPITypes"]}
    if not {"NSPrivacyAccessedAPICategoryUserDefaults", "NSPrivacyAccessedAPICategoryFileTimestamp"} <= categories:
        raise ValueError("privacy manifest is missing required API categories")
    kernel = app / "Contents/Frameworks/libconnor_memory_search_kernel.dylib"
    executable = app / "Contents/MacOS" / info["CFBundleExecutable"]
    # Audit every shipped Mach-O, including vendor frameworks, for architecture parity.
    binaries = []
    for path in app.rglob("*"):
        if path.is_file() and not path.is_symlink() and b"Mach-O" in run("/usr/bin/file", "-b", str(path)):
            archs = run("/usr/bin/lipo", "-archs", str(path)).decode().split()
            if not {"arm64", "x86_64"} <= set(archs):
                raise ValueError(f"missing universal slices: {path.relative_to(app)} ({archs})")
            binaries.append(path)
    if kernel not in binaries or executable not in binaries:
        raise ValueError("main executable or embedded Rust search library is missing")
    if allow_unsigned:
        print(f"PASS: unsigned archive structure; {len(binaries)} universal Mach-O files")
        print("NOT validated: signing, provisioning, sandbox runtime, Apple upload or App Review")
        return
    if not str(info.get("NSHumanReadableCopyright", "")).strip():
        raise ValueError("copyright rights holder must be provided before export")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))
    entitlements = plistlib.loads(run("/usr/bin/codesign", "-d", "--entitlements", ":-", str(app)))
    required_entitlements = ["com.apple.security.app-sandbox", "com.apple.security.network.client",
                             "com.apple.security.network.server", "com.apple.security.files.user-selected.read-write",
                             "com.apple.security.files.bookmarks.app-scope"]
    for key in required_entitlements:
        if entitlements.get(key) is not True:
            raise ValueError(f"signature lacks required entitlement: {key}")
    for key in ("com.apple.security.get-task-allow", "get-task-allow",
                "com.apple.security.cs.disable-library-validation", "com.apple.security.cs.allow-unsigned-executable-memory"):
        if entitlements.get(key):
            raise ValueError(f"unexpected distribution entitlement: {key}")
    profile = plistlib.loads(run("/usr/bin/security", "cms", "-D", "-i", str(app / "Contents/embedded.provisionprofile")))
    if profile["ExpirationDate"] < datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None):
        raise ValueError("provisioning profile has expired")
    teams = profile.get("TeamIdentifier", [])
    if len(teams) != 1 or (team_id and team_id not in teams):
        raise ValueError("provisioning profile Team ID does not match requested team")
    for binary in binaries:
        # -dv writes signature metadata to stderr, including for valid signatures.
        details = subprocess.run(["/usr/bin/codesign", "-dv", str(binary)], capture_output=True, check=True).stderr.decode()
        if f"TeamIdentifier={teams[0]}" not in details:
            raise ValueError(f"unsigned, ad-hoc or wrong-team binary: {binary.relative_to(app)}")
    print(f"PASS: local archive structure/signatures for {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}); team {teams[0]}")
    print("Apple upload validation, sandbox runtime and App Review remain separate checks.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--allow-unsigned", action="store_true")
    parser.add_argument("--team-id")
    args = parser.parse_args()
    try:
        check(args.archive, args.allow_unsigned, args.team_id)
    except (ValueError, OSError, KeyError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
