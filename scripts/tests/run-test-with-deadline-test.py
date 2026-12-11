"""Exercise the test watchdog on macOS and Linux."""

import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time
import unittest


WATCHDOG = Path(__file__).resolve().parents[1] / "run-test-with-deadline.py"
SPAWN_CHILD = """
import subprocess
import sys
sys.exit(subprocess.call([sys.executable, "-c", sys.argv[1], sys.argv[2]]))
"""
HANG_IN_SEPARATE_GROUP = """
import os
import signal
import sys
import time

os.setpgrp()
if sys.argv[1] == "ignore":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
print(f"test started {os.getpid()}", flush=True)
time.sleep(120)
"""
LEAVE_HELPER_ON_TERMINAL = """
import subprocess
import sys

helper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
print(f"helper {helper.pid}", flush=True)
sys.exit(3)
"""
REPORT_ON_TERMINATION = """
import signal
import sys
import time

def stop(_signum, _frame):
    for line in range(5000):
        print(f"shutdown line {line}")
    print("graceful shutdown summary", flush=True)
    sys.exit(0)

signal.signal(signal.SIGTERM, stop)
print("test started", flush=True)
time.sleep(60)
"""


def watchdog(seconds, *command):
    return [sys.executable, str(WATCHDOG), "probe", str(seconds), *command]


def is_running(pid):
    state = subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)], text=True, capture_output=True
    ).stdout.strip()
    return bool(state) and not state.startswith("Z")


class WatchdogTests(unittest.TestCase):
    def test_preserves_exit_status_and_output(self):
        for status in (0, 7):
            with self.subTest(status=status):
                result = subprocess.run(
                    watchdog(
                        10, sys.executable, "-c",
                        'import sys\nprint("out")\nprint("err", file=sys.stderr)\n'
                        f'sys.exit({status})',
                    ),
                    capture_output=True, text=True, timeout=12,
                )
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(set(result.stdout.splitlines()), {"out", "err"})

    def test_timeout_kills_separate_process_group_after_term_is_ignored(self):
        self.check_hanging_command(signum=None)

    def test_interruption_kills_separate_process_group(self):
        for signum in (signal.SIGINT, signal.SIGHUP, signal.SIGQUIT):
            with self.subTest(signal=signum.name):
                self.check_hanging_command(signum=signum)

    def test_hangup_stops_tests_after_log_reader_is_gone(self):
        self.check_hanging_command(signum=signal.SIGHUP, close_log=True)

    def test_command_status_survives_child_holding_terminal(self):
        helper_pid = None
        started = time.monotonic()
        try:
            result = subprocess.run(
                watchdog(10, sys.executable, "-c", LEAVE_HELPER_ON_TERMINAL),
                capture_output=True, text=True, timeout=12,
            )
            elapsed = time.monotonic() - started
            helper_pid = int(result.stdout.split()[-1])
            self.assertEqual(result.returncode, 3, result.stderr)
            self.assertLess(elapsed, 6, "the watchdog waited for the child instead of the command")
            self.assertIn("probe exited with status 3 but left processes running; stopped them", result.stderr)
            self.assert_stopped(helper_pid)
        finally:
            if helper_pid is not None and is_running(helper_pid):
                os.kill(helper_pid, signal.SIGKILL)

    def test_keeps_output_printed_during_shutdown(self):
        started = time.monotonic()
        result = subprocess.run(
            watchdog(2, sys.executable, "-c", REPORT_ON_TERMINATION),
            capture_output=True, text=True, timeout=12,
        )
        elapsed = time.monotonic() - started
        self.assertEqual(result.returncode, 124, result.stderr)
        lines = result.stdout.splitlines()
        self.assertIn("shutdown line 4999", lines)
        self.assertIn("graceful shutdown summary", lines)
        self.assertLess(elapsed, 6, "the test blocked on its output until it was killed")

    def assert_stopped(self, pid):
        check_deadline = time.monotonic() + 2
        while is_running(pid) and time.monotonic() < check_deadline:
            time.sleep(0.05)
        self.assertFalse(is_running(pid), "test child survived watchdog shutdown")

    def check_hanging_command(self, signum, close_log=False):
        proc = subprocess.Popen(
            watchdog(
                3 if signum is None else 30, sys.executable, "-c", SPAWN_CHILD,
                HANG_IN_SEPARATE_GROUP, "ignore" if signum is None else "default",
            ),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        child_pid = None
        try:
            self.assertTrue(select.select([proc.stdout], [], [], 3)[0], "missing live test output")
            line = proc.stdout.readline()
            self.assertTrue(line.startswith("test started "), line)
            child_pid = int(line.split()[-1])
            self.assertTrue(is_running(child_pid))

            if close_log:
                # A closed terminal takes the log reader with it before the watchdog cleans up.
                proc.stdout.close()
                proc.stderr.close()
            if signum is not None:
                proc.send_signal(signum)
            if close_log:
                proc.wait(timeout=12)
                stderr = ""
            else:
                _, stderr = proc.communicate(timeout=12)
            self.assertEqual(proc.returncode, 124 if signum is None else 128 + signum, stderr)
            if not close_log:
                expected = (
                    "probe exceeded its 3-second deadline" if signum is None
                    else f"probe interrupted by signal {int(signum)}"
                )
                self.assertIn(expected, stderr)
            self.assert_stopped(child_pid)
        finally:
            proc.stdout.close()
            proc.stderr.close()
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            if child_pid is not None and is_running(child_pid):
                os.kill(child_pid, signal.SIGKILL)


if __name__ == "__main__":
    unittest.main()
