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
        self.check_hanging_command(interrupt=False)

    def test_interruption_kills_separate_process_group(self):
        self.check_hanging_command(interrupt=True)

    def check_hanging_command(self, interrupt):
        proc = subprocess.Popen(
            watchdog(
                30 if interrupt else 3, sys.executable, "-c", SPAWN_CHILD,
                HANG_IN_SEPARATE_GROUP, "default" if interrupt else "ignore",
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

            if interrupt:
                proc.send_signal(signal.SIGINT)
            _, stderr = proc.communicate(timeout=12)
            self.assertEqual(proc.returncode, 130 if interrupt else 124, stderr)
            expected = "probe interrupted by signal" if interrupt else "probe exceeded its 3-second deadline"
            self.assertIn(expected, stderr)

            check_deadline = time.monotonic() + 2
            while is_running(child_pid) and time.monotonic() < check_deadline:
                time.sleep(0.05)
            self.assertFalse(is_running(child_pid), "test child survived watchdog shutdown")
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.communicate(timeout=8)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            if child_pid is not None and is_running(child_pid):
                os.kill(child_pid, signal.SIGKILL)
            proc.stdout.close()
            proc.stderr.close()


if __name__ == "__main__":
    unittest.main()
