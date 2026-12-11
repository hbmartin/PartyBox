"""Exercise the test watchdog on macOS and Linux."""

import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest


WATCHDOG = Path(__file__).resolve().parents[1] / "run-test-with-deadline.py"
SPAWN_CHILD = """
import subprocess
import sys
sys.exit(subprocess.call([sys.executable, "-c", *sys.argv[1:]]))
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
import os
from pathlib import Path
import subprocess
import sys
import time

helper = subprocess.Popen([sys.executable, "-c", sys.argv[1], *sys.argv[3:]])
print(f"command and helper {os.getpid()} {helper.pid}", flush=True)
if len(sys.argv) > 2 and sys.argv[2]:
    while not Path(sys.argv[2]).exists():
        time.sleep(0.01)
sys.exit(3)
"""
SLEEP = "import time; time.sleep(60)"
WAIT_DURING_TERMINATION = """
from pathlib import Path
import signal
import sys
import time

def stop(_signum, _frame):
    Path(sys.argv[1]).touch()
    while not Path(sys.argv[2]).exists():
        time.sleep(0.01)
    sys.exit(0)

signal.signal(signal.SIGTERM, stop)
time.sleep(60)
"""
REPORT_ON_TERMINATION = """
import os
from pathlib import Path
import signal
import sys
import time

def stop(_signum, _frame):
    for line in range(5000):
        print(f"shutdown line {line}")
    print("graceful shutdown summary", flush=True)
    if len(sys.argv) > 1:
        Path(sys.argv[1]).touch()
    sys.exit(0)

signal.signal(signal.SIGTERM, stop)
print(f"test started {os.getpid()}", flush=True)
time.sleep(60)
"""
FLOOD_DURING_TERMINATION = """
import os
import signal
import time

def stop(_signum, _frame):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    for _ in range(32):
        os.write(1, b"x" * 65536)
    time.sleep(60)

signal.signal(signal.SIGTERM, stop)
print(f"test started {os.getpid()}", flush=True)
time.sleep(60)
"""
PRINT_LONG_LOG = """
for line in range(3000):
    print(f"test output line {line:04d} " + "." * 40)
print("FINAL SUMMARY", flush=True)
"""
SCAN_WARNING = "could not list session processes"


def watchdog(seconds, *command):
    return [sys.executable, str(WATCHDOG), "probe", str(seconds), *command]


def ps_shim(directory, body):
    """Put a `ps` first on PATH that runs the shell body, where $PS names the real ps."""
    shim = Path(directory) / "ps"
    shim.write_text(f'#!/bin/sh\nPS="{shutil.which("ps")}"\n{body}\n')
    shim.chmod(0o755)
    return dict(os.environ, PATH=f"{directory}:{os.environ['PATH']}")


def is_running(pid):
    state = subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)], text=True, capture_output=True
    ).stdout.strip()
    return bool(state) and not state.startswith("Z")


class WatchdogTests(unittest.TestCase):
    def start_watchdog(self, seconds, *command, env=None):
        proc = subprocess.Popen(
            watchdog(seconds, *command), env=env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        self.addCleanup(self.close_watchdog, proc)
        return proc

    @staticmethod
    def close_watchdog(proc):
        proc.stdout.close()
        proc.stderr.close()
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=8)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

    def read_line(self, proc, prefix, stream=None):
        stream = stream or proc.stdout
        self.assertTrue(select.select([stream], [], [], 3)[0], f"missing live output {prefix!r}")
        line = stream.readline()
        self.assertTrue(line.startswith(prefix), line)
        return line.split()

    def track_process(self, pid):
        def stop():
            if is_running(pid):
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass

        self.addCleanup(stop)
        return pid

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
        for close_stderr in (False, True):
            with self.subTest(close_stderr=close_stderr), tempfile.TemporaryDirectory() as directory:
                reported = Path(directory) / "reported"
                proc = self.start_watchdog(30, sys.executable, "-c", REPORT_ON_TERMINATION, str(reported))
                child = self.track_process(int(self.read_line(proc, "test started ")[-1]))
                proc.stdout.close()
                if close_stderr:
                    proc.stderr.close()
                proc.send_signal(signal.SIGHUP)
                self.assertEqual(proc.wait(timeout=8), 129)
                self.assertTrue(reported.exists(), "the child never finished writing its shutdown output")
                if not close_stderr:
                    self.assertIn("probe interrupted by signal 1", proc.stderr.read())
                self.assert_stopped(child)

    def test_stalled_log_reader_does_not_prevent_kill(self):
        proc = self.start_watchdog(2, sys.executable, "-c", FLOOD_DURING_TERMINATION)
        child = self.track_process(int(self.read_line(proc, "test started ")[-1]))
        # Leave stdout open and unread until both processes have stopped.
        self.assertEqual(proc.wait(timeout=10), 124)
        self.assert_stopped(child)
        self.assertIn("x", proc.stdout.read())

    def test_late_exit_cannot_start_the_drain_window(self):
        with tempfile.TemporaryDirectory() as directory:
            release = Path(directory) / "release"
            proc = self.start_watchdog(
                2, sys.executable, "-c", LEAVE_HELPER_ON_TERMINAL, SLEEP, str(release),
            )
            line = self.read_line(proc, "command and helper ")
            child, helper = (self.track_process(int(pid)) for pid in line[-2:])
            proc.send_signal(signal.SIGSTOP)
            try:
                _, status = os.waitpid(proc.pid, os.WUNTRACED)
                self.assertTrue(os.WIFSTOPPED(status))
                time.sleep(2)
                release.touch()
                self.assert_stopped(child)
            finally:
                proc.send_signal(signal.SIGCONT)
            _, stderr = proc.communicate(timeout=8)
            self.assertEqual(proc.returncode, 124, stderr)
            self.assert_stopped(helper)

    def test_signal_during_leftover_cleanup_overrides_command_status(self):
        with tempfile.TemporaryDirectory() as directory:
            stopping = Path(directory) / "stopping"
            release = Path(directory) / "release"
            proc = self.start_watchdog(
                10, sys.executable, "-c", LEAVE_HELPER_ON_TERMINAL, WAIT_DURING_TERMINATION,
                "", str(stopping), str(release),
            )
            helper = self.track_process(int(self.read_line(proc, "command and helper ")[-1]))
            check_deadline = time.monotonic() + 5
            while not stopping.exists() and time.monotonic() < check_deadline:
                time.sleep(0.05)
            self.assertTrue(stopping.exists(), "the helper never received SIGTERM")
            proc.send_signal(signal.SIGHUP)
            release.touch()
            _, stderr = proc.communicate(timeout=8)
            self.assertEqual(proc.returncode, 129, stderr)
            self.assertIn("probe interrupted by signal", stderr)
            self.assert_stopped(helper)

    def test_failed_process_scan_preserves_status_and_stops_known_group(self):
        with tempfile.TemporaryDirectory() as directory:
            env = ps_shim(directory, "exit 1")
            warning = SCAN_WARNING

            result = subprocess.run(
                watchdog(10, sys.executable, "-c", "raise SystemExit(7)"),
                env=env, capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(result.returncode, 7, result.stderr)
            self.assertEqual(result.stderr.count(warning), 1, result.stderr)

            proc = self.start_watchdog(
                30, sys.executable, "-c", SPAWN_CHILD, REPORT_ON_TERMINATION, env=env,
            )
            child = self.track_process(int(self.read_line(proc, "test started ")[-1]))
            proc.send_signal(signal.SIGTERM)
            _, stderr = proc.communicate(timeout=8)
            self.assertEqual(proc.returncode, 143, stderr)
            self.assertEqual(stderr.count(warning), 1, stderr)
            self.assert_stopped(child)

    def test_slow_process_scan_still_kills_separate_group(self):
        with tempfile.TemporaryDirectory() as directory:
            env = ps_shim(directory, 'sleep 0.3\nexec "$PS" "$@"')
            proc = self.start_watchdog(
                1, sys.executable, "-c", SPAWN_CHILD, HANG_IN_SEPARATE_GROUP, "ignore", env=env,
            )
            child = self.track_process(int(self.read_line(proc, "test started ")[-1]))
            _, stderr = proc.communicate(timeout=15)
            self.assertEqual(proc.returncode, 124, stderr)
            self.assertIn("probe exceeded its 1-second deadline", stderr)
            self.assertNotIn(SCAN_WARNING, stderr)
            self.assert_stopped(child)

    def test_scan_failure_keeps_stopping_groups_already_found(self):
        with tempfile.TemporaryDirectory() as directory:
            listed = Path(directory) / "listed"
            # Only the first scan succeeds, after the helper has its own process group.
            env = ps_shim(directory, f'[ -e "{listed}" ] && exit 1\n: > "{listed}"\nexec "$PS" "$@"')
            proc = self.start_watchdog(
                10, sys.executable, "-c", LEAVE_HELPER_ON_TERMINAL, HANG_IN_SEPARATE_GROUP, "", "ignore",
                env=env,
            )
            stdout, stderr = proc.communicate(timeout=20)
            helper = next(
                int(line.split()[-1]) for line in stdout.splitlines()
                if line.startswith("command and helper ")
            )
            self.track_process(helper)
            self.assertEqual(proc.returncode, 3, stderr)
            self.assertEqual(stderr.count(SCAN_WARNING), 1, stderr)
            self.assertIn("probe exited with status 3 but left processes running; stopped them", stderr)
            self.assert_stopped(helper)

    def test_signal_during_cleanup_keeps_timeout(self):
        proc = self.start_watchdog(
            1, sys.executable, "-c", SPAWN_CHILD, HANG_IN_SEPARATE_GROUP, "ignore",
        )
        child = self.track_process(int(self.read_line(proc, "test started ")[-1]))
        # The timeout is reported before cleanup starts, so the signal lands during cleanup.
        self.read_line(proc, "probe exceeded its 1-second deadline", stream=proc.stderr)
        proc.send_signal(signal.SIGINT)
        _, stderr = proc.communicate(timeout=12)
        self.assertEqual(proc.returncode, 124, stderr)
        self.assert_stopped(child)

    def test_slow_log_reader_keeps_entire_log(self):
        proc = self.start_watchdog(30, sys.executable, "-c", PRINT_LONG_LOG)
        stdout = proc.stdout.fileno()
        chunks = []
        while chunk := os.read(stdout, 1024):
            chunks.append(chunk)
            time.sleep(0.02)
        self.assertEqual(proc.wait(timeout=10), 0, proc.stderr.read())
        lines = b"".join(chunks).decode().splitlines()
        self.assertEqual(lines[-1], "FINAL SUMMARY")
        self.assertEqual(len(lines), 3001)

    def test_command_status_survives_child_holding_terminal(self):
        helper_pid = None
        started = time.monotonic()
        try:
            result = subprocess.run(
                watchdog(10, sys.executable, "-c", LEAVE_HELPER_ON_TERMINAL, SLEEP),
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
        self.assertEqual(lines[-2:], ["shutdown line 4999", "graceful shutdown summary"])
        self.assertEqual(len(lines), 5002)
        self.assertLess(elapsed, 6, "the test blocked on its output until it was killed")

    def assert_stopped(self, pid):
        check_deadline = time.monotonic() + 2
        while is_running(pid) and time.monotonic() < check_deadline:
            time.sleep(0.05)
        self.assertFalse(is_running(pid), "test child survived watchdog shutdown")

    def check_hanging_command(self, signum):
        proc = self.start_watchdog(
            3 if signum is None else 30, sys.executable, "-c", SPAWN_CHILD,
            HANG_IN_SEPARATE_GROUP, "ignore" if signum is None else "default",
        )
        child = self.track_process(int(self.read_line(proc, "test started ")[-1]))
        if signum is not None:
            proc.send_signal(signum)
        _, stderr = proc.communicate(timeout=12)
        self.assertEqual(proc.returncode, 124 if signum is None else 128 + signum, stderr)
        expected = (
            "probe exceeded its 3-second deadline" if signum is None
            else f"probe interrupted by signal {int(signum)}"
        )
        self.assertIn(expected, stderr)
        self.assert_stopped(child)


if __name__ == "__main__":
    unittest.main()
