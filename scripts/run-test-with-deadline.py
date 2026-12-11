"""Run a test step with live output and a wall-clock deadline."""

import argparse
import errno
import os
import pty
import queue
import select
import signal
import subprocess
import sys
import termios
import threading
import time


POLL_INTERVAL = 0.1
TERMINATION_GRACE = 5
EXIT_DRAIN = 2
LOG_FLUSH_TIMEOUT = 0.25
NANOSECONDS_PER_SECOND = 1_000_000_000
STOP_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)


def process_groups(session_id, timeout):
    # SwiftPM gives its testing helper its own process group within our session.
    processes = subprocess.check_output(
        ["ps", "-A", "-o", "pid=,pgid=,stat="],
        text=True, stderr=subprocess.DEVNULL, timeout=timeout,
    )
    groups = set()
    for line in processes.splitlines():
        pid, group, status = line.split()
        if status.startswith("Z"):
            continue
        try:
            if os.getsid(int(pid)) == session_id:
                groups.add(int(group))
        except (ProcessLookupError, PermissionError):
            continue
    return groups


def signal_groups(groups, signum):
    for group in groups:
        try:
            os.killpg(group, signum)
        except ProcessLookupError:
            continue


class TestOutput:
    """Read the test terminal without letting a stalled log reader block cleanup."""

    def __init__(self, terminal):
        self.terminal = terminal
        self.open = True
        self.pending = queue.Queue(maxsize=64)
        self.writer = threading.Thread(target=self.write_pending, daemon=True)
        self.writer.start()

    def enqueue(self, fd, data):
        try:
            self.pending.put_nowait((fd, data))
        except queue.Full:
            pass  # A stalled reader can leave no room for a diagnostic.

    def write_pending(self):
        unavailable = set()
        while True:
            item = self.pending.get()
            if item is None:
                return
            fd, data = item
            if fd in unavailable:
                continue
            try:
                # Raw writes leave no Python buffer for interpreter shutdown to flush.
                remaining = memoryview(data)
                while remaining:
                    written = os.write(fd, remaining)
                    if not written:
                        break
                    remaining = remaining[written:]
            except OSError:
                unavailable.add(fd)

    def report(self, message):
        stream = sys.stderr
        data = (message + "\n").encode(stream.encoding or "utf-8", errors="backslashreplace")
        self.enqueue(stream.fileno(), data)

    def finish(self):
        deadline = time.monotonic() + LOG_FLUSH_TIMEOUT
        try:
            self.pending.put(None, timeout=LOG_FLUSH_TIMEOUT)
        except queue.Full:
            return
        self.writer.join(timeout=max(0, deadline - time.monotonic()))

    def wait(self, seconds):
        """Copy output for up to the given time, returning early if the terminal closes."""
        if not self.open:
            time.sleep(seconds)
            return
        end = time.monotonic() + seconds
        while self.open:
            remaining = end - time.monotonic()
            if remaining <= 0:
                return
            if self.pending.full():
                # Let a responsive writer catch up while keeping the supervisor on its timer.
                time.sleep(min(0.01, remaining))
                continue
            if not select.select([self.terminal], [], [], remaining)[0]:
                return
            self.copy()

    def copy(self):
        try:
            output = os.read(self.terminal, 65_536)
        except OSError as error:
            if error.errno != errno.EIO:  # A closed pseudo-terminal can report EIO instead of EOF.
                raise
            output = b""
        if not output:
            self.open = False
            return
        self.enqueue(sys.stdout.fileno(), output)


def stop_session(process, output, label):
    """Stop the session's processes and return whether any were still running."""
    deadline = time.monotonic() + TERMINATION_GRACE
    signaled = set()
    scan_failed = False
    while True:
        groups = set()
        if not scan_failed:
            # Allow a final scan at the end of the grace period without a long wait.
            scan_timeout = min(1, max(POLL_INTERVAL, deadline - time.monotonic()))
            try:
                groups = process_groups(process.pid, scan_timeout)
            except (OSError, subprocess.SubprocessError):
                output.report(
                    f"{label}: could not list session processes. "
                    "Cleanup is limited to the command's process group."
                )
                scan_failed = True
        if process.poll() is None:
            groups.add(process.pid)  # Unreaped, so its process group ID cannot have been reused.
        if not groups:
            break
        if time.monotonic() >= deadline:
            signal_groups(groups, signal.SIGKILL)
            break
        signal_groups(groups - signaled, signal.SIGTERM)
        signaled.update(groups)
        output.wait(min(POLL_INTERVAL, max(0, deadline - time.monotonic())))
    process.wait()
    if output.open:
        output.wait(POLL_INTERVAL)
    return bool(signaled)


def start_command(command, slave):
    try:
        # Use a terminal for SwiftPM's live status while preserving ordinary log newlines.
        settings = termios.tcgetattr(slave)
        settings[1] &= ~termios.ONLCR
        termios.tcsetattr(slave, termios.TCSANOW, settings)
        return subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=slave, stderr=slave,
            start_new_session=True,
        )
    finally:
        os.close(slave)


def run(label, seconds, command):
    interrupted = None

    def record_signal(signum, _frame):
        nonlocal interrupted
        interrupted = signum

    for signum in STOP_SIGNALS:
        signal.signal(signum, record_signal)

    terminal, slave = pty.openpty()
    output = TestOutput(terminal)
    exit_status = None
    try:
        process = start_command(command, slave)
        try:
            limit = time.monotonic_ns() + seconds * NANOSECONDS_PER_SECOND
            while interrupted is None:
                result = process.poll() if exit_status is None else None
                now = time.monotonic_ns()
                if now >= limit:
                    break
                if result is not None:
                    exit_status = result if result >= 0 else 128 - result
                    limit = now + EXIT_DRAIN * NANOSECONDS_PER_SECOND
                if exit_status is not None and not output.open:
                    break
                wait = min(limit - now, int(POLL_INTERVAL * NANOSECONDS_PER_SECOND))
                output.wait(wait / NANOSECONDS_PER_SECOND)
        finally:
            left_processes = stop_session(process, output, label)

        if interrupted is not None:
            output.report(f"{label} interrupted by signal {interrupted}")
            return 128 + interrupted
        if exit_status is None:
            output.report(f"{label} exceeded its {seconds}-second deadline")
            return 124
        if left_processes:
            output.report(f"{label} exited with status {exit_status} but left processes running; stopped them")
        return exit_status
    finally:
        os.close(terminal)
        output.finish()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("label")
    parser.add_argument("seconds", type=int)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.seconds <= 0 or not args.command:
        parser.error("provide a positive deadline and a command")
    sys.exit(run(args.label, args.seconds, args.command))
