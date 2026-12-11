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
KILL_CONFIRM = 1
SCAN_TIMEOUT = 2
EXIT_DRAIN = 2
LOG_STALL_TIMEOUT = 2
LOG_WRITE_SIZE = 4096
MAX_PENDING_CHUNKS = 64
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


def known_groups(groups, session_id):
    """Return the groups already found in the session that still have members."""
    alive = set()
    for group in groups:
        try:
            os.killpg(group, 0)
        except (ProcessLookupError, PermissionError):
            continue
        try:
            if os.getsid(group) != session_id:
                continue  # The group's ID now belongs to a process outside the session.
        except ProcessLookupError:
            pass  # The leader exited, and a group ID that still has members is never reused.
        except PermissionError:
            continue
        alive.add(group)
    return alive


def signal_groups(groups, signum):
    for group in groups:
        try:
            os.killpg(group, signum)
        except (ProcessLookupError, PermissionError):
            continue


class TestOutput:
    """Copy the test terminal to stdout without letting a stalled log reader block cleanup."""

    def __init__(self, terminal):
        self.terminal = terminal
        self.open = True
        self.pending = queue.Queue()
        # Guards the counts and the time the writer last moved output.
        self.changed = threading.Condition()
        self.enqueued = 0
        self.written = 0
        self.progress = time.monotonic()
        self.writer = threading.Thread(target=self.write_pending, daemon=True)
        self.writer.start()

    def enqueue(self, fd, data):
        with self.changed:
            if self.written == self.enqueued:
                self.progress = time.monotonic()  # An idle writer has not stalled.
            self.enqueued += 1
        self.pending.put((fd, data))

    def write_pending(self):
        unavailable = set()
        while True:
            fd, data = self.pending.get()
            if fd not in unavailable:
                try:
                    # Raw writes leave no Python buffer for interpreter shutdown to flush.
                    remaining = memoryview(data)
                    while remaining:
                        # Small writes let a slow reader show progress before the stall timeout.
                        written = os.write(fd, remaining[:LOG_WRITE_SIZE])
                        if not written:
                            break
                        remaining = remaining[written:]
                        with self.changed:
                            self.progress = time.monotonic()
                            self.changed.notify_all()
                except OSError:
                    unavailable.add(fd)
            with self.changed:
                self.written += 1
                self.progress = time.monotonic()
                self.changed.notify_all()

    def backlogged(self):
        return self.pending.qsize() >= MAX_PENDING_CHUNKS

    def stalled(self):
        """Whether queued output has made no progress for too long. The caller holds `changed`."""
        return self.written < self.enqueued and time.monotonic() - self.progress > LOG_STALL_TIMEOUT

    def report(self, message):
        stream = sys.stderr
        data = (message + "\n").encode(stream.encoding or "utf-8", errors="backslashreplace")
        self.enqueue(stream.fileno(), data)

    def finish(self):
        """Wait for queued output while the log reader keeps accepting it."""
        with self.changed:
            while self.written < self.enqueued and not self.stalled():
                self.changed.wait(POLL_INTERVAL)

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
            with self.changed:
                if self.backlogged():
                    # Leave the test blocked on its terminal while the supervisor stays on its timer.
                    self.changed.wait(min(remaining, POLL_INTERVAL))
                    continue
            if not select.select([self.terminal], [], [], remaining)[0]:
                return
            self.copy()

    def drain(self):
        """Copy what is left on the terminal while the log reader keeps accepting output."""
        while self.open:
            with self.changed:
                if self.backlogged():
                    if self.stalled():
                        return
                    self.changed.wait(POLL_INTERVAL)
                    continue
            if not select.select([self.terminal], [], [], 0)[0]:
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
    """Stop the session's processes.

    Return whether any were still running and the process groups that outlived SIGKILL.
    """
    term_deadline = time.monotonic() + TERMINATION_GRACE
    kill_deadline = None
    signaled = set()
    warned = False
    while True:
        try:
            groups = process_groups(process.pid, SCAN_TIMEOUT)
        except (OSError, subprocess.SubprocessError):
            if not warned:
                output.report(
                    f"{label}: could not list session processes. "
                    "Cleanup is limited to process groups already found."
                )
                warned = True
            groups = known_groups(signaled, process.pid)
        if process.poll() is None:
            groups.add(process.pid)  # Unreaped, so its process group ID cannot have been reused.
        now = time.monotonic()
        if not groups or (kill_deadline is not None and now >= kill_deadline):
            break
        if now >= term_deadline:
            signal_groups(groups, signal.SIGKILL)
            if kill_deadline is None:
                # Time the confirmation from the first SIGKILL, which a slow scan can delay.
                kill_deadline = now + KILL_CONFIRM
        else:
            signal_groups(groups - signaled, signal.SIGTERM)
        signaled.update(groups)
        output.wait(POLL_INTERVAL)
    if groups:
        output.report(f"{label}: could not stop process groups {', '.join(map(str, sorted(groups)))}")
    output.drain()
    return bool(signaled), groups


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

    def report_interruption(signum):
        output.report(f"{label} interrupted by signal {signum}")
        return 128 + signum

    terminal, slave = pty.openpty()
    output = TestOutput(terminal)
    exit_status = None
    status = None
    try:
        process = start_command(command, slave)
        try:
            limit = time.monotonic_ns() + seconds * NANOSECONDS_PER_SECOND
            while interrupted is None:
                result = process.poll() if exit_status is None else None
                now = time.monotonic_ns()
                if now >= limit:
                    if exit_status is None:
                        # Settle the timeout before cleanup, so a later signal cannot replace it.
                        output.report(f"{label} exceeded its {seconds}-second deadline")
                        status = 124
                    break
                if result is not None:
                    exit_status = result if result >= 0 else 128 - result
                    limit = now + EXIT_DRAIN * NANOSECONDS_PER_SECOND
                if exit_status is not None and not output.open:
                    break
                wait = min(limit - now, int(POLL_INTERVAL * NANOSECONDS_PER_SECOND))
                output.wait(wait / NANOSECONDS_PER_SECOND)
            if status is None and interrupted is not None:
                status = report_interruption(interrupted)
        finally:
            left_processes, survivors = stop_session(process, output, label)

        if status is None and interrupted is not None:
            # A signal during cleanup replaces the command's own status, but never a timeout.
            status = report_interruption(interrupted)
        if status is None:
            status = exit_status
            if left_processes:
                outcome = "could not stop them all" if survivors else "stopped them"
                output.report(f"{label} exited with status {exit_status} but left processes running; {outcome}")
        return status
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
