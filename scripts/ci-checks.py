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

# MatchLog marks every line public and keeps it in an exportable journal, so nothing that says where
# someone was, how their heart was, who they or their team are, or what unlocks a team goes in one.
#
# This is a tripwire, not proof. It works from what is allowed rather than what is known to be bad:
# a message must be one plain string literal (or `String(format:)` with a literal format), and each
# value put into it must be a count, an id, a file name, an error's description, an accuracy, a
# number or something else on the allow-lists below. Anything else, including a variable whose name
# was never seen before, is refused until somebody has looked at it and either logged something
# safer or listed it in `ALLOWED_LOG_EXPRESSIONS`.

# What is safe to say about anything: how many, what kind (an enum's raw value), an id, an error's
# description, a file name, how accurate a fix was.
SAFE_CHAIN = re.compile(
    r"[\w.?\[\]]*(?:\.(?:count|rawValue|uuidString|localizedDescription|kind|horizontalAccuracy|lengthMeters|widthMeters|lastPathComponent)\b"
    r"|\.(?:id|ID|Id|uuid)\b|\b\w*(?:Count|ID|Id)\b)(?:\.prefix\(\d+\))?")
# Words that stand for a place, a body, a person, a team or a secret. Words are split at camelCase and `_`.
SENSITIVE_WORDS = {
    "coordinate", "coordinates", "latitude", "longitude", "lat", "lon", "lng", "location", "locations",
    "fix", "fixes", "point", "points", "track", "route", "path", "address", "region", "placemark", "position", "positions",
    "heart", "hr", "bpm", "reading", "readings", "sample", "samples", "pulse",
    "record", "records", "field", "fields", "outline", "url", "data", "payload", "body",
    "name", "names", "player", "captain", "guardian", "team", "invite", "join", "share", "email", "phone", "home",
    "code", "codes", "secret", "key", "token", "password", "error", "any", "dump"}
# Values that are not what their words suggest: counts of things, named once.
ALLOWED_LOG_PHRASES = [
    r"\bfieldsCreated\b", r"\bfieldsRefined\b", r"\bfieldsImported\b",
    r"\bsampleCount\b", r"\bTrackPoint\.fieldTrainingHorizontalAccuracy\b", r"\brecordSaved\b", r"\bfinishedRecord == nil\b", r"\bfield\.map\b", r"\bfirst\.point\.timestamp\.timeIntervalSince\(recordingStart\)",
    r"\blocationManager\.(?:authorizationStatus|accuracyAuthorization)\b", r"\bmanager\.(?:authorizationStatus|accuracyAuthorization)\b",
    r"\brecord\.reportedPositions\?",
]
# Words that may stand alone in what is left of an expression once the safe parts are taken out:
# conversions and arithmetic on numbers, and literals.
ALLOWED_LOG_WORDS = {"Int", "Double", "Float", "Int64", "UInt", "max", "min", "abs", "round", "rounded", "nil", "true", "false"}
# (file, expression) pairs that were looked at and are fine where they are: durations, counts,
# phases and states of the recording, and the reason something was refused.
ALLOWED_LOG_EXPRESSIONS = {
    ("Watch App/ControlsView.swift", "name"),  # the label of the control that was tapped
    ("MatchTrackerKit/Sources/MatchTrackerKit/UploadQueue.swift", 'refusal.reason'),
    ("Watch App/AppGroupStorage.swift", 'identifier'),
    ("Watch App/ControlsView.swift", 'workoutManager.phase'),
    ("Watch App/FieldTrainer.swift", 'Int(distanceWalked)'),
    ("Watch App/FieldTrainer.swift", 'Int(gap)'),
    ("Watch App/FieldTrainer.swift", 'density'),
    ("Watch App/FieldTrainer.swift", 'distanceWalked'),
    ("Watch App/FieldTrainer.swift", 'duration'),
    ("Watch App/FieldTrainer.swift", 'gap ?? 0'),
    ("Watch App/FieldTrainer.swift", 'reason'),
    ("Watch App/FieldTrainer.swift", 'self.sampleCount'),
    ("Watch App/FieldTrainer.swift", 'walkLooksSparse'),
    ("Watch App/FieldTrainer.swift", '''walkLooksSparse ? "true" : "false"'''),
    ("Watch App/MainThreadWatchdog.swift", '''String(format: "%.1f", latency)'''),
    ("Watch App/MatchHeat.swift", 'Int(Date().timeIntervalSince(started) * 1000)'),
    ("Watch App/MatchTrackerWatchApp.swift", 'String(describing: phase)'),
    ("Watch App/MatchTrackerWatchApp.swift", 'manager.phase'),
    ("Watch App/MatchTrackerWatchApp.swift", 'phase'),
    ("Watch App/RouteRecorder.swift", 'Int(duration)'),
    ("Watch App/RouteRecorder.swift", 'Int(longestGap)'),
    ("Watch App/RouteRecorder.swift", 'Int(monitor.silence(at: now))'),
    ("Watch App/RouteRecorder.swift", 'current'),
    ("Watch App/RouteRecorder.swift", 'manager.accuracyAuthorization == .fullAccuracy'),
    ("Watch App/RouteRecorder.swift", '''offsets.first.map { "\(Int($0)) s" } ?? "never"'''),
    ("Watch App/RouteRecorder.swift", 'reason'),
    ("Watch App/RouteRecorder.swift", 'signal'),
    ("Watch App/RouteRecorder.swift", 'signal == .good'),
    ("Watch App/SessionView.swift", 'Int(away)'),
    ("Watch App/WatchSettings.swift", 'loaded.formatHistory.predicted(on: Date()).rawValue'),
    ("Watch App/WatchSettings.swift", 'loaded.refereeMode'),
    ("Watch App/WatchSettings.swift", 'newValue'),
    ("Watch App/WorkoutManager.swift", 'Int(Date().timeIntervalSince(matchStartDate))'),
    ("Watch App/WorkoutManager.swift", 'Int(Date().timeIntervalSince(start))'),
    ("Watch App/WorkoutManager.swift", 'Int(age)'),
    ("Watch App/WorkoutManager.swift", 'Int(level * 100)'),
    ("Watch App/WorkoutManager.swift", 'Int(now.timeIntervalSince(end) / 60)'),
    ("Watch App/WorkoutManager.swift", 'Int(question.end.timeIntervalSince(matchStartDate) / 60)'),
    ("Watch App/WorkoutManager.swift", 'Int(seconds)'),
    ("Watch App/WorkoutManager.swift", 'Int(workout.endDate.timeIntervalSince(workout.startDate))'),
    ("Watch App/WorkoutManager.swift", '''String(format: "%02d", elapsed % 60)'''),
    ("Watch App/WorkoutManager.swift", 'WatchSettings.refereeMode'),
    ("Watch App/WorkoutManager.swift", 'attempt'),
    ("Watch App/WorkoutManager.swift", '''boundaries.joined(separator: ", ")'''),
    ("Watch App/WorkoutManager.swift", 'collectionBegan'),
    ("Watch App/WorkoutManager.swift", 'detector.motion.canTell'),
    ("Watch App/WorkoutManager.swift", '''detector.motion.runningLevel.map { String(format: "%.2f", $0) } ?? "unknown"'''),
    ("Watch App/WorkoutManager.swift", 'elapsed / 60'),
    ("Watch App/WorkoutManager.swift", '''event.kind == .subOut ? "OUT" : "IN"'''),
    ("Watch App/WorkoutManager.swift", 'hadLeft'),
    ("Watch App/WorkoutManager.swift", '''haptic ? "user" : "system"'''),
    ("Watch App/WorkoutManager.swift", 'minute'),
    ("Watch App/WorkoutManager.swift", 'phase'),
    ("Watch App/WorkoutManager.swift", '''recovered == nil ? "gone" : "recovered"'''),
    ("Watch App/WorkoutManager.swift", '''session == nil ? "absent" : "live"'''),
    ("Watch App/WorkoutManager.swift", 'sessionAttempts'),
    ("Watch App/WorkoutManager.swift", 'trigger'),
    ("Watch App/WorkoutManager.swift", 'why'),
    ("Watch App/WorkoutManager.swift", 'workout != nil'),
    ("iOS App/AppGroup.swift", 'identifier'),
    ("iOS App/BacklogImporter.swift", '''isCancelled ? " (cancelled)" : ""'''),
    ("iOS App/BacklogImporter.swift", 'recoveredFromRuns'),
    ("iOS App/BacklogImporter.swift", 'routelessImported'),
    ("iOS App/BacklogImporter.swift", 'soccerImported'),
    ("iOS App/ConnectivityManager.swift", 'watchVersion'),
    ("iOS App/DiagnosticArchive.swift", 'Int(fraction * 100)'),
    ("iOS App/DiagnosticArchive.swift", 'size ?? -1'),
    ("iOS App/DiagnosticArchiveImport.swift", 'Int(fraction * 100)'),
    ("iOS App/DiagnosticArchiveImport.swift", 'summary.caption'),
    ("iOS App/DiagnosticArchiveImport.swift", 'summary.fieldsImported'),
    ("iOS App/DiagnosticArchiveImport.swift", 'summary.manifest'),
    ("iOS App/FieldsModel.swift", 'id'),
    ("iOS App/MatchDetailModel.swift", 'matchIdentifier'),
    ("iOS App/MatchStore.swift", '''String(format: "%.0f", Date().timeIntervalSince(since) * 1000)'''),
    ("iOS App/MatchStore.swift", 'phase'),
    ("iOS App/SatelliteFieldDetector.swift", 'best.score'),
    ("iOS App/SatelliteFieldDetector.swift", 'overlapFraction(between: snapped, and: rectangle) * 100'),
    ("iOS App/SatelliteFieldDetector.swift", 'spanMeters'),
    ("iOS App/UploadService.swift", 'AppGroup.identifier'),
}


def blank_comments(text):
    """`text` with `//` and `/* */` comments replaced by spaces (same offsets), strings left alone."""
    out = list(text)
    index = 0
    while index < len(text):
        if text.startswith("//", index) or text.startswith("/*", index):
            end = text.find("\n", index) if text.startswith("//", index) else text.find("*/", index) + 2
            end = len(text) if end < index else end
            for position in range(index, end):
                if text[position] != "\n":
                    out[position] = " "
            index = end
        elif text[index] == '"':
            if text.startswith('"""', index):
                end = text.find('"""', index + 3)
                index = len(text) if end < 0 else end + 3
            else:
                index = swift_string(text, index + 1, [])
        else:
            index += 1
    return "".join(out)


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


def split_arguments(text, start):
    """The top-level arguments of the call whose arguments start at `start`, as text, and where it ends."""
    arguments, depth, index, begin = [], 1, start, start
    while index < len(text) and depth:
        character = text[index]
        if character == '"':
            index = swift_string(text, index + 1, [])
            continue
        if character in "([{":
            depth += 1
        elif character in ")]}":
            depth -= 1
            if depth == 0:
                break
        elif character == "," and depth == 1:
            arguments.append(text[begin:index])
            begin = index + 1
        index += 1
    arguments.append(text[begin:index])
    return arguments, index


# What an id is the id *of* matters: a team's or an invite's id is its code, which unlocks the team.
CODE_BEARING_WORDS = {"team", "teams", "membership", "memberships", "invite", "invites", "code", "codes", "secret", "token", "captain", "guardian"}
ID_TAIL = re.compile(r"(?:\.(?:id|ID|Id|uuid)|\b\w*(?:ID|Id))(?:\.prefix\(\d+\))?$")


def safe_chain_replacement(match):
    """A safe chain is dropped from the expression; an id of a team or an invite stays, to be refused."""
    text = match.group(0)
    if ID_TAIL.search(text):
        words = {part.lower() for part in re.findall(r"[A-Z]?[a-z]+|[A-Z]+(?![a-z])", text.replace("_", " "))}
        if words & CODE_BEARING_WORDS:
            return text
    return " "


def expression_problem(expression):
    """Why `expression`, interpolated into a log message, can't be told apart from something sensitive; else None."""
    reduced = re.sub(r'"(?:[^"\\]|\\.)*"', " ", expression)
    for phrase in ALLOWED_LOG_PHRASES:
        reduced = re.sub(phrase, " ", reduced)
    reduced = SAFE_CHAIN.sub(safe_chain_replacement, reduced)
    for word in re.findall(r"[A-Za-z_]\w*", reduced):
        parts = [part.lower() for part in re.findall(r"[A-Z]?[a-z]+|[A-Z]+(?![a-z])|\d+", word.replace("_", " "))]
        sensitive = [part for part in parts if part in SENSITIVE_WORDS]
        if sensitive:
            return f"`{word}` may say where someone was, who they are or what unlocks a team"
    for word in re.findall(r"[A-Za-z_]\w*", reduced):
        if word not in ALLOWED_LOG_WORDS:
            return f"`{word}` isn't on the allow-list: log a count, an id or a number, or add the expression to ALLOWED_LOG_EXPRESSIONS"
    return None


def log_call_problems(path, text, call_start, call_end):
    """Everything wrong with the MatchLog call whose arguments run from `call_start`."""
    arguments, _ = split_arguments(text, call_start)
    message = arguments[0].strip() if arguments else ""
    problems = []
    format_arguments = []
    literal = message
    if message.startswith("String(format:"):
        inner, _ = split_arguments(message, len("String("))
        literal = inner[0].split(":", 1)[1].strip()
        format_arguments = [argument.strip() for argument in inner[1:]]
    if message.startswith(('#', '"""')) or not literal.startswith('"'):
        problems.append("the message must be a plain string literal, or String(format:) with one")
        return problems
    found = []
    end = swift_string(literal, 1, found)
    if literal[end:].strip():
        problems.append("the message is built with more than one piece (`+` or similar); use one literal")
    for expression in found + format_arguments:
        if (path, " ".join(expression.split())) in ALLOWED_LOG_EXPRESSIONS:
            continue
        reason = expression_problem(expression)
        if reason:
            problems.append(f"don't log `{' '.join(expression.split())}`: {reason}")
    return problems


def check_log_calls(path, text):
    cleaned = blank_comments(text)
    found = []
    for call in re.finditer(r"\bMatchLog\s*\.\s*(?:info|error)\s*\(", cleaned):
        line = cleaned.count("\n", 0, call.start()) + 1
        for problem in log_call_problems(path, cleaned, call.end(), None):
            found.append(f"{path}:{line}: MatchLog is public; {problem}")
    return found


# The app authenticates with the device's own id and secret only. No shared key, and no Authorization
# header, is held or sent by app code; the one line allowed deletes the key an earlier build left in the Keychain.
# Inside longer names too (`deviceAPIKey`, `X-API-Key`, `X-Authorization`); a property such as `authorizationStatus` is no header.
OLD_HEADER_PATTERN = re.compile(r'api[-_]?key|shared[-_]?key|"[A-Za-z-]*Authorization[A-Za-z-]*"', re.IGNORECASE)
# Property lists, build settings and entitlements hold no header or key of this kind at all.
OLD_HEADER_DATA_PATTERN = re.compile(r'api[-_]?key|shared[-_]?key|\bauthorization\b', re.IGNORECASE)
OLD_HEADER_ALLOWED = re.compile(r'^\s*KeychainHelper\.remove\(forKey: "apiKey"\)\s*$')


def old_header_problems(path, text):
    found = []
    is_swift = path.endswith(".swift")
    pattern = OLD_HEADER_PATTERN if is_swift else OLD_HEADER_DATA_PATTERN
    for number, line in enumerate(text.splitlines(), 1):
        code = re.sub(r'(?<!:)//.*', '', line) if is_swift else line
        if pattern.search(code) and not OLD_HEADER_ALLOWED.match(code):
            found.append(f"{path}:{number}: a shared key or an Authorization header: the app sends only the device's id and secret ({line.strip()[:80]})")
    return found


if "--self-test" in sys.argv:
    header_refused = ['request.setValue(key, forHTTPHeaderField: "Authorization")', 'let apiKey = fetch()', 'var sharedKey: String?',
                      'KeychainHelper.set(apiKey, forKey: "x")', 'let deviceAPIKey = "k"', 'request.setValue(k, forHTTPHeaderField: "X-API-Key")',
                      'request.setValue(k, forHTTPHeaderField: "Proxy-Authorization")', 'let sharedAPIKeyValue = 1', 'static let API_KEY = "x"']
    header_accepted = ['KeychainHelper.remove(forKey: "apiKey")', '// the old apiKey is gone', 'let x = 1',
                       'if manager.authorizationStatus == .authorized {}', 'let status = locationManager.authorizationStatus']
    header_failures = [f"should refuse: {line!r}" for line in header_refused if not old_header_problems("p.swift", line)]
    header_failures += [f"should accept: {line!r}" for line in header_accepted if old_header_problems("p.swift", line)]
    header_data_refused = ['<key>X-API-Key</key>', 'API_KEY = abc', '<string>Authorization</string>', 'SHARED_KEY = 1']
    header_data_accepted = ['<key>NSHealthShareUsageDescription</key>', 'PRODUCT_NAME = Match Tracks']
    for name in ("Info.plist", "Debug.xcconfig", "App.entitlements"):
        header_failures += [f"should refuse in {name}: {line!r}" for line in header_data_refused if not old_header_problems(name, line)]
        header_failures += [f"should accept in {name}: {line!r}" for line in header_data_accepted if old_header_problems(name, line)]
    if header_failures:
        print("\n".join(header_failures))
        sys.exit(1)
    refused = {
        'MatchLog.info("at \\(team.code)")': "member access to a code",
        'MatchLog.info("\\(invite.code)")': "invite code",
        'MatchLog.info("\\(location)")': "a location",
        'MatchLog.info("\\(track.last as Any)")': "a track point",
        'MatchLog.info("\\(record)")': "a whole record",
        'MatchLog.info("\\(field)")': "a whole field",
        'MatchLog.error("failed \\(error)")': "an error holds a URL",
        'MatchLog.error("failed \\(String(describing: error))")': "an error described",
        'MatchLog.info(String(format: "%f", fix.latitude), category: "x")': "String(format:)",
        'MatchLog.info(String(format: "at %f", fix.lat), category: "x")': "String(format:)",
        'MatchLog.info("at " + String(fix.latitude), category: "x")': "concatenation",
        'MatchLog.info(message, category: "x")': "a variable message",
        'MatchLog.info(#"\\#(fix.latitude)"#, category: "x")': "a raw string",
        'MatchLog.info("""\n\\(fix.latitude)\n""", category: "x")': "a multi-line string",
        'MatchLog.info("\\(samples.map(\\.bpm))")': "heart rate samples",
        'MatchLog.info("\\(player.name)")': "a name",
        'MatchLog.info("\\(url)")': "a url",
        'MatchLog.info("\\(update)")': "a variable never seen before",
        'MatchLog.info("\\(summary)")': "a variable never seen before",
        'MatchLog.info("\\(self)")': "self",
        'MatchLog.info("\\(x)")': "a bare name",
        'MatchLog.info("took \\(Int(elapsed)) s")': "a number of unknown origin",
        'MatchLog.info("\\(invite.id)")': "an invite's id is its code",
        'MatchLog.info("\\(membership.id)")': "a membership's id is its team's code",
        'MatchLog.info("\\(team.id)")': "a team's id is its code",
        'MatchLog.info("\\(teamID)")': "a team id",
        'MatchLog.info("\\(settings.teamCode.id)")': "a team code's id",
    }
    accepted = {
        'MatchLog.info("saved \\(samples.count) samples")': "a count",
        'MatchLog.info("saved \\(record.events.count)")': "a count of something in a record",
        'MatchLog.info("deleting \\(summary.id)")': "an id",
        'MatchLog.info("deleting \\(workout.uuid.uuidString.prefix(8))")': "a short id",
        'MatchLog.error("failed: \\(error.localizedDescription)", category: "x")': "an error description",
        'MatchLog.info("state \\(state.rawValue)")': "an enum",
        'MatchLog.info(String(format: "fit %.0f", samples.count), category: "x")': "a formatted count",
        'MatchLog.info("took \\(Int(max(1, items.count))) s")': "arithmetic on a count",
        '// MatchLog.info("\\(location)")\nlet x = 1': "a comment",
    }
    failures = []
    for source, why in refused.items():
        if not check_log_calls("probe.swift", source):
            failures.append(f"should refuse ({why}): {source!r}")
    for source, why in accepted.items():
        if check_log_calls("probe.swift", source):
            failures.append(f"should accept ({why}): {source!r}: {check_log_calls('probe.swift', source)}")
    print("\n".join(failures) or f"{len(refused) + len(accepted)} log probes behave")
    sys.exit(1 if failures else 0)

for path in files:
    if not path.endswith(".swift"):
        continue
    try:
        text = open(os.path.join(ROOT, path), encoding="utf-8").read()
    except (UnicodeDecodeError, FileNotFoundError):
        continue
    problems.extend(check_log_calls(path, text))

# GitHub's macOS runners burn minutes; Mac work runs on the self-hosted runner on the mini.
for path in files:
    if path.startswith(".github/workflows/") and path.endswith((".yml", ".yaml")):
        # Any mention of a hosted macOS image, whatever the case or form (label, list, matrix value).
        if re.search(r"\bmacos-(latest|\d)", open(os.path.join(ROOT, path)).read(), re.IGNORECASE):
            problems.append(f"{path}: uses a GitHub-hosted macOS runner; use [self-hosted, macOS, mini]")

for path in files:
    if path.endswith((".swift", ".plist", ".xcconfig", ".entitlements")) and "Tests/" not in path:
        try:
            problems.extend(old_header_problems(path, open(os.path.join(ROOT, path), encoding="utf-8").read()))
        except (UnicodeDecodeError, FileNotFoundError):
            continue

# Until the player has said they are 13 or over, the app makes no request that carries personal data.
# The app layer has no unit tests, so this is a tripwire: a file under `iOS App/` that reaches Apple
# Maps, the network or analytics has to be listed here, saying what stops it, and a new one fails
# until it is gated on `DeviceRegistration.isSendingPermitted` (or is a screen that is only reachable
# after the question) and listed.
NETWORK_APIS = re.compile(r"\b(CLGeocoder|MKLocalSearch|MKMapSnapshotter|URLSession|CloudKit|TelemetryDeck)\b")
GATED_NETWORK_FILES = {
    "iOS App/FieldNamer.swift": "checks isSendingPermitted itself; its caller FieldsModel.swift does too",
    "iOS App/SatelliteFieldDetector.swift": "detectFields and snap check isSendingPermitted",
    "iOS App/NearbyFieldSeeder.swift": "seedAroundCurrentLocation checks isSendingPermitted",
    "iOS App/FieldsMapChrome.swift": "a map screen of the Fields tab, snapshot of a field the player already has",
    "iOS App/TelemetryDeckAnalytics.swift": "only configured once isThirteenOrOver == true (MatchTrackerApp, SettingsStore)",
    "iOS App/UploadService.swift": "every request goes through DeviceRegistration.registrar, which asks isPermitted",
}
# Callers of the gated helpers must mention the gate too, so removing the one inside doesn't open a hole unseen.
GATED_CALLERS = {
    "iOS App/FieldsModel.swift": "FieldNamer",
    "iOS App/ConnectivityManager.swift": "SatelliteFieldDetector",
}
for path in files:
    if not (path.startswith("iOS App/") and path.endswith(".swift")):
        continue
    try:
        text = open(os.path.join(ROOT, path), encoding="utf-8").read()
    except (UnicodeDecodeError, FileNotFoundError):
        continue
    if NETWORK_APIS.search(blank_comments(text)) and path not in GATED_NETWORK_FILES:
        problems.append(f"{path}: uses Apple Maps, the network or analytics; gate it on DeviceRegistration.isSendingPermitted and list it in GATED_NETWORK_FILES in scripts/ci-checks.py")
    if path in GATED_CALLERS and "isSendingPermitted" not in text:
        problems.append(f"{path}: calls {GATED_CALLERS[path]}, which asks Apple Maps; check DeviceRegistration.isSendingPermitted first")

if problems:
    print("\n".join(problems))
    sys.exit(1)
print(f"{len(files)} files checked")
