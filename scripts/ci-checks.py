#!/usr/bin/env python3
"""The checks that need no Mac, run before any macOS minute is spent.

    python3 scripts/ci-checks.py

Exits non-zero with every problem listed, so one run shows them all.
"""
import json
import os
import plistlib
import re
import subprocess
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
problems = []


def tracked():
    return subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, check=True).stdout.decode().split("\0")


files = [path for path in tracked() if path]
# The app's own checks start once its package is in the tree; before that, master holds the 2019 app.
modern = "MatchTrackerKit/Package.swift" in files

# Property lists, privacy manifests, icon descriptions and entitlements must parse.
for path in files:
    full = os.path.join(ROOT, path)
    if path.endswith((".plist", ".xcprivacy", ".entitlements")):
        try:
            with open(full, "rb") as file:
                plistlib.load(file)
        except Exception as error:
            problems.append(f"{path}: not a valid property list ({error})")
    elif path.endswith(".json"):
        try:
            with open(full) as file:
                json.load(file)
        except Exception as error:
            problems.append(f"{path}: not valid JSON ({error})")

# Every target that ships needs a privacy manifest.
for folder in ["iOS App", "iOS Widgets", "Watch App", "Watch Widgets"] if modern else []:
    if f"{folder}/PrivacyInfo.xcprivacy" not in files:
        problems.append(f"{folder}: no PrivacyInfo.xcprivacy")

# One version and one build number for everything, or App Store Connect refuses the upload.
project = open(os.path.join(ROOT, "MatchTracker.xcodeproj/project.pbxproj")).read() if modern else ""
for key in ["CURRENT_PROJECT_VERSION", "MARKETING_VERSION"] if modern else []:
    values = set(re.findall(rf"{key} = ([^;]+);", project))
    if len(values) > 1:
        problems.append(f"project.pbxproj: {key} differs between targets: {sorted(values)}")

# Never a half-finished merge, and never someone's match data.
for path in files:
    in_archive = re.search(r"(^|/)archives?/", path) and not path.endswith((".md", ".txt"))
    if path.endswith((".matchtrackerdiag", ".fit", ".gpx", ".tcx")) or in_archive:
        problems.append(f"{path}: match data or an archive is tracked; it may hold someone's locations and heart rate")
    if path.endswith((".swift", ".plist", ".json", ".yml", ".py", ".md", ".pbxproj")):
        try:
            text = open(os.path.join(ROOT, path), encoding="utf-8").read()
        except (UnicodeDecodeError, FileNotFoundError):
            continue
        if re.search(r"^(<{7}|>{7}) ", text, re.MULTILINE):
            problems.append(f"{path}: merge conflict markers")

# Test runs signed this way crash in CloudKit before any test starts.
for path in files:
    if path.endswith((".yml", ".sh")) or os.path.basename(path) == "Fastfile":
        # A command may run over several lines joined by backslashes; judge each whole command.
        commands = open(os.path.join(ROOT, path)).read().replace("\\\n", " ").splitlines()
        if any("CODE_SIGNING_ALLOWED=NO" in line and re.search(r"\btest(-without-building)?\b", line) for line in commands):
            problems.append(f"{path}: CODE_SIGNING_ALLOWED=NO on a test run")

# GitHub's macOS runners burn minutes; Mac work runs on the self-hosted runner on the mini.
for path in files:
    if path.startswith(".github/workflows/") and path.endswith((".yml", ".yaml")):
        # Any mention of a hosted macOS image, whatever the case or form (label, list, matrix value).
        if re.search(r"\bmacos-(latest|\d)", open(os.path.join(ROOT, path)).read(), re.IGNORECASE):
            problems.append(f"{path}: uses a GitHub-hosted macOS runner; use [self-hosted, macOS, mini]")

if problems:
    print("\n".join(problems))
    sys.exit(1)
print(f"{len(files)} files checked")
