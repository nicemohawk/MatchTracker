#!/usr/bin/env python3
"""Runs ci-local.sh against stand-ins for xcrun, xcodebuild and the rest, to see what it does when a simulator hangs."""
import os
import pathlib
import re
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

SCRIPTS = os.path.dirname(os.path.abspath(__file__))
PHONE = "00000000-0000-0000-0000-000000000001"
WATCH = "00000000-0000-0000-0000-000000000002"
# Writes down each call, then hangs or answers as simctl would.
XCRUN = f"""#!/bin/bash
echo "$*" >>"$CALLS"
if [ -n "${{HANG:-}}" ] && [[ "$*" == $HANG ]]; then
    [ -z "${{STUBBORN:-}}" ] || trap '' TERM # What it starts ignores it too.
    if [ -z "${{HANG_ONCE:-}}" ] || mkdir "$CALLS.hung" 2>/dev/null; then exec sleep "${{HANG_FOR:-300}}"; fi
fi
case "$*" in
    "simctl list devices"*) printf '    %s (%s) (Shutdown)\\n' MatchTracker-test {PHONE} MatchTracker-test-watch {WATCH} ;;
    "simctl list pairs") printf 'pair\\n    Watch: w (%s)\\n    Phone: p (%s)\\n' {WATCH} {PHONE} ;;
esac
"""
TESTS = """#!/bin/bash
echo "$*" >>"$CALLS"
if [ -n "${HANG_TESTS:-}" ] && [ "$1" = test ]; then
    for i in 1 2 3 4 5; do ( sleep 300 & sleep 300 ) & done
    wait
fi
echo 'Executed 1 test, with 0 failures'
"""


class HangingSimulator(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        for folder in ("scripts", "bin", "MatchTrackerKit", "MatchTracker.xcodeproj"):
            os.mkdir(os.path.join(self.root, folder))
        # Its own simulators' name, so that its lock isn't a real run's.
        script = pathlib.Path(SCRIPTS, "ci-local.sh").read_text()
        script, named = re.subn(r'^SIMULATOR=.*$', 'SIMULATOR="MatchTracker-test"', script, flags=re.M)
        self.assertEqual(named, 1)
        self.write("scripts/ci-local.sh", script)
        self.write("MatchTrackerKit/Package.swift", "")
        self.write("MatchTracker.xcodeproj/project.pbxproj", "")
        self.write("bin/xcrun", XCRUN)
        for tool in ("xcodebuild", "swift", "python3", "git"):
            self.write("bin/" + tool, TESTS)
        self.calls = os.path.join(self.root, "calls")

    def write(self, name, text):
        path = os.path.join(self.root, name)
        with open(path, "w") as file:
            file.write(text)
        os.chmod(path, 0o755)

    def start(self, **settings):
        environment = dict(os.environ, PATH=os.path.join(self.root, "bin") + ":" + os.environ["PATH"],
                           DEVELOPER_DIR=self.root, CALLS=self.calls, **settings)
        run = subprocess.Popen(["/bin/bash", os.path.join(self.root, "scripts/ci-local.sh")], env=environment,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        self.addCleanup(self.stop, run)
        return run

    def stop(self, run):
        try:
            os.killpg(run.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        run.stdout.close()

    def called(self, start=""):
        calls = pathlib.Path(self.calls)
        return [call for call in calls.read_text().splitlines() if call.startswith(start)] if calls.exists() else []

    def wait_for(self, call):
        for _ in range(200):
            if self.called(call):
                return
            time.sleep(0.05)
        self.fail(f"never called: {call}")

    def cancel(self, run):
        """As the runner does: INT, TERM at 7.5 s, KILL at 10 s. Returns how long the script took to end."""
        started = time.monotonic()
        run.send_signal(signal.SIGINT)
        try:
            run.wait(7.5)
        except subprocess.TimeoutExpired:
            self.fail("still running when the runner would send TERM")
        return time.monotonic() - started

    def assert_nothing_left(self, run):
        time.sleep(0.2)
        left = subprocess.run(["pgrep", "-g", str(run.pid)], capture_output=True, text=True).stdout.split()
        self.assertEqual(left, [], "processes left behind")

    def test_a_run_without_trouble_passes_and_shuts_both_down(self):
        run = self.start()
        output, _ = run.communicate(timeout=30)
        self.assertEqual(run.returncode, 0, output)
        self.assertEqual(self.called()[-1].split()[:2], ["simctl", "shutdown"])
        for device in (PHONE, WATCH):
            self.assertIn(f"simctl uninstall {device} com.nicemohawk.MatchTracker", self.called())
            self.assertIn(f"simctl shutdown {device}", self.called())
        self.assert_nothing_left(run)

    def test_cancelling_while_a_simulator_hangs_shuts_both_down_in_time(self):
        run = self.start(HANG=f"simctl privacy {WATCH} *")
        self.wait_for(f"simctl privacy {WATCH} reset location com.nicemohawk.MatchTracker")
        self.assertLess(self.cancel(run), 7)
        self.assertEqual(run.returncode, 130)
        self.assertEqual([call for call in self.called() if "uninstall" in call], [])
        for device in (PHONE, WATCH):
            self.assertIn(f"simctl shutdown {device}", self.called())
        self.assert_nothing_left(run)

    def test_cancelling_during_a_boot_that_hangs_starts_nothing_more(self):
        boot = f"simctl bootstatus {WATCH} -b"
        for _ in range(5): # What it could start depends on the timing.
            run = self.start(HANG=boot)
            self.wait_for(boot)
            self.assertLess(self.cancel(run), 7)
            self.assert_nothing_left(run)
            self.assertEqual(self.called().count(boot), 1)
            for device in (PHONE, WATCH):
                self.assertEqual(self.called().count(f"simctl shutdown {device}"), 1)
            os.remove(self.calls)

    def test_cancelling_while_a_list_hangs_ends_in_time(self):
        for listing in ("simctl list devices available", "simctl list pairs"):
            run = self.start(HANG=listing)
            self.wait_for(listing)
            self.assertLess(self.cancel(run), 7)
            self.assert_nothing_left(run)
            os.remove(self.calls)

    def test_a_step_that_hangs_is_stopped_with_all_it_started(self):
        run = self.start(HANG_TESTS="1", CI_LOCAL_STEP_LIMIT="1")
        output, _ = run.communicate(timeout=30)
        self.assertEqual(run.returncode, 1, output)
        self.assertIn("FAIL  Kit tests", output)
        self.assert_nothing_left(run)

    def test_what_ignores_being_stopped_is_ended_by_force(self):
        for hanging in ("simctl bootstatus *", "simctl privacy *", "simctl uninstall *", "simctl shutdown *"):
            with self.subTest(hanging):
                run = self.start(HANG=hanging, STUBBORN="1")
                self.wait_for(hanging.split(" *")[0])
                self.assertLess(self.cancel(run), 7.5)
                for device in (PHONE, WATCH):
                    self.assertTrue(self.called(f"simctl shutdown {device}"))
                self.assert_nothing_left(run)
                os.remove(self.calls)

    def test_cancelling_during_the_cleanup_still_shuts_both_down(self):
        uninstall = f"simctl uninstall {PHONE} com.nicemohawk.MatchTracker"
        run = self.start(HANG=uninstall)
        self.wait_for(uninstall)
        self.assertLess(self.cancel(run), 7)
        for device in (PHONE, WATCH):
            self.assertIn(f"simctl shutdown {device}", self.called())
        self.assert_nothing_left(run)

    def test_cancelling_during_a_slow_shutdown_waits_for_it(self):
        run = self.start(HANG="simctl shutdown *", HANG_FOR="2")
        self.wait_for(f"simctl shutdown {WATCH}")
        elapsed = self.cancel(run)
        self.assertGreater(elapsed, 1)
        self.assertLess(elapsed, 4)
        self.assert_nothing_left(run)

    def test_cancelling_when_even_the_shutdown_hangs_ends_in_time(self):
        run = self.start(HANG="simctl [ps][rh][iu]*")
        self.wait_for(f"simctl privacy {PHONE} reset location com.nicemohawk.MatchTracker")
        self.assertLess(self.cancel(run), 7)
        self.assert_nothing_left(run)

    def test_a_question_that_hangs_is_given_up_on(self):
        run = self.start(HANG=f"simctl privacy {WATCH} *", CI_LOCAL_SIMULATOR_LIMIT="1")
        output, _ = run.communicate(timeout=30)
        self.assertEqual(run.returncode, 0, output)
        self.assertIn("ran past 1s: xcrun simctl privacy", output)
        self.assert_nothing_left(run)

    def test_a_boot_that_hangs_once_is_shut_down_and_tried_again(self):
        boot = f"simctl bootstatus {WATCH} -b"
        run = self.start(HANG=boot, HANG_ONCE="1", CI_LOCAL_BOOT_LIMIT="1")
        output, _ = run.communicate(timeout=30)
        self.assertEqual(run.returncode, 0, output)
        calls = self.called()
        self.assertEqual(calls.count(boot), 2)
        self.assertEqual(calls[calls.index(boot) + 1], f"simctl shutdown {WATCH}")
        self.assert_nothing_left(run)

    def test_a_boot_that_keeps_hanging_fails_with_no_app_built_or_tested(self):
        run = self.start(HANG=f"simctl bootstatus {WATCH} -b", CI_LOCAL_BOOT_LIMIT="1")
        output, _ = run.communicate(timeout=30)
        self.assertEqual(run.returncode, 1, output)
        self.assertIn("result  FAIL", output)
        self.assertEqual([call for call in self.called() if "-scheme" in call], [])
        self.assertIn(f"simctl shutdown {WATCH}", self.called())
        self.assert_nothing_left(run)

    def test_a_list_that_hangs_makes_no_new_simulator(self):
        run = self.start(HANG="simctl list devices*", CI_LOCAL_SIMULATOR_LIMIT="1")
        output, _ = run.communicate(timeout=30)
        self.assertEqual(run.returncode, 1, output)
        self.assertEqual([call for call in self.called() if "create" in call], [])
        self.assert_nothing_left(run)


if __name__ == "__main__":
    unittest.main()
