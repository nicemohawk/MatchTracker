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
for folder in ["iOS App", "iOS Widgets", "Watch App", "Watch Widgets"]:
    if f"{folder}/PrivacyInfo.xcprivacy" not in files:
        problems.append(f"{folder}: no PrivacyInfo.xcprivacy")

# One version and one build number for everything, or App Store Connect refuses the upload.
project = open(os.path.join(ROOT, "MatchTracker.xcodeproj/project.pbxproj")).read()
for key in ["CURRENT_PROJECT_VERSION", "MARKETING_VERSION"]:
    values = set(re.findall(rf"{key} = ([^;]+);", project))
    if len(values) > 1:
        problems.append(f"project.pbxproj: {key} differs between targets: {sorted(values)}")

# Never a half-finished merge, and never someone's match data.
for path in files:
    if path.endswith((".matchtrackerdiag", ".fit", ".gpx", ".tcx")) or "/archive" in path:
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
    if path.endswith((".yml", ".sh")):
        text = open(os.path.join(ROOT, path)).read()
        if "CODE_SIGNING_ALLOWED=NO" in text and " test" in text:
            problems.append(f"{path}: CODE_SIGNING_ALLOWED=NO on a test run")

# MatchLog marks every line public and keeps it in an exportable journal, so nothing that says where
# someone was, how their heart was, who they or their team are, or what unlocks a team goes in one.
# Only the values interpolated into a message are looked at, not the words round them, and counting
# such things (`heartRates.count`) is fine.
SENSITIVE_IN_LOG = re.compile(
    r"coordinate|latitude|longitude|(?<![A-Za-z])(lat|lon|lng)(?![A-Za-z])"
    r"|heartRate|heart_rate|bpm|(?<![A-Za-z])hr(?![A-Za-z])"
    r"|playerName|teamName|captain|guardian|fieldName|(?<![A-Za-z])field\??\.name"
    r"|(?<![\w.])code(?!\w)|(?:team|old|new|invite|join|share)Code"
    r"|secret|apiKey|api_key|token|password|(?<![A-Za-z])key(?![A-Za-z])",
    re.IGNORECASE)


def swift_interpolations(text, start):
    """The expressions interpolated into the string literals of the call whose arguments start at `start`, and where it ends."""
    found = []
    depth = 1
    index = start
    while index < len(text) and depth:
        character = text[index]
        if character == '"':
            index = swift_string(text, index + 1, found)
            continue
        depth += character == "(" and 1 or character == ")" and -1 or 0
        index += 1
    return found, index


def swift_string(text, index, found):
    """Reads one string literal from just past its opening quote, adding its interpolations to `found`."""
    while index < len(text) and text[index] != '"':
        if text[index] == "\\" and text[index + 1:index + 2] == "(":
            begin = index + 2
            depth = 1
            index = begin
            while index < len(text) and depth:
                if text[index] == '"':
                    index = swift_string(text, index + 1, found)
                    continue
                depth += text[index] == "(" and 1 or text[index] == ")" and -1 or 0
                index += 1
            found.append(text[begin:index - 1])
            continue
        index += 2 if text[index] == "\\" else 1
    return index + 1


for path in files:
    if not path.endswith(".swift"):
        continue
    try:
        text = open(os.path.join(ROOT, path), encoding="utf-8").read()
    except (UnicodeDecodeError, FileNotFoundError):
        continue
    for call in re.finditer(r"\bMatchLog\s*\.\s*(?:info|error)\s*\(", text):
        interpolations, _ = swift_interpolations(text, call.end())
        line = text.count("\n", 0, call.start()) + 1
        for expression in interpolations:
            checked = re.sub(r"[\w?.]+\.count\b", "", expression)
            if SENSITIVE_IN_LOG.search(checked):
                problems.append(f"{path}:{line}: MatchLog is public; don't interpolate `{' '.join(expression.split())}`")

if problems:
    print("\n".join(problems))
    sys.exit(1)
print(f"{len(files)} files checked")
