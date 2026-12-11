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
LOG_FLUSH_TIMEOUT = 5
DIAGNOSTIC_FLUSH_TIMEOUT = 0.25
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


class LogWriter:
    def __init__(self, fd):
        self.fd = fd
        self.pending = queue.Queue(maxsize=MAX_PENDING_CHUNKS + 1)  # Reserve a slot for EOF.
        self.writer = threading.Thread(target=self.write_pending, daemon=True)
        self.writer.start()

    def enqueue(self, data):
        self.pending.put_nowait(data)

    def write_pending(self):
        available = True
        while True:
            data = self.pending.get()
            if data is None:
                return
            if not available:
                continue  # Keep draining the queue after a reader closes its pipe.
            try:
                # Raw writes leave no Python buffer for interpreter shutdown to flush.
                remaining = memoryview(data)
                while remaining:
                    written = os.write(self.fd, remaining)
                    if not written:
                        break
                    remaining = remaining[written:]
            except OSError:
                available = False

    def backlogged(self):
        return self.pending.qsize() >= MAX_PENDING_CHUNKS

    def finish(self, deadline, interrupted=None):
        self.pending.put_nowait(None)
        while self.writer.is_alive() and (interrupted is None or not interrupted()):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            self.writer.join(min(POLL_INTERVAL, remaining))


class TestOutput:
    """Copy the test terminal to stdout without letting logging block cleanup."""

    def __init__(self, terminal):
        self.terminal = terminal
        self.open = True
        self.stdout = LogWriter(sys.stdout.fileno())
        self.diagnostics = None

    def report(self, message):
        stream = sys.stderr
        if self.diagnostics is None:
            self.diagnostics = LogWriter(stream.fileno())
        self.diagnostics.enqueue((message + "\n").encode(stream.encoding or "utf-8", errors="backslashreplace"))

    def finish_logs(self, interrupted):
        deadline = time.monotonic() + LOG_FLUSH_TIMEOUT
        while self.open and not interrupted():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            self.wait(min(POLL_INTERVAL, remaining))
        self.stdout.finish(deadline, interrupted)

    def finish_diagnostics(self):
        if self.diagnostics is not None:
            self.diagnostics.finish(time.monotonic() + DIAGNOSTIC_FLUSH_TIMEOUT)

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
            if self.stdout.backlogged():
                # Let the writer catch up without blocking the supervisor's timer.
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
        self.stdout.enqueue(output)


def stop_session(process, output, label):
    """Stop the session's processes.

    Return whether any were still running and whether we confirmed all were stopped.
    """
    term_deadline = time.monotonic() + TERMINATION_GRACE
    kill_deadline = None
    signaled = set()
    warned = False
    retried_empty_failure = False
    while True:
        scan_failed = False
        try:
            groups = process_groups(process.pid, SCAN_TIMEOUT)
        except (OSError, subprocess.SubprocessError):
            scan_failed = True
            if not warned:
                output.report(
                    f"{label}: could not list session processes. "
                    "Cleanup may miss undiscovered groups."
                )
                warned = True
            groups = known_groups(signaled, process.pid)
        if process.poll() is None:
            groups.add(process.pid)  # Unreaped, so its process group ID cannot have been reused.
        now = time.monotonic()
        if not groups:
            if scan_failed and not retried_empty_failure and now < (kill_deadline or term_deadline):
                retried_empty_failure = True
                output.wait(POLL_INTERVAL)
                continue
            break
        retried_empty_failure = False
        if now >= term_deadline:
            signal_groups(groups, signal.SIGKILL)
            if kill_deadline is None:
                # Time the confirmation from the first SIGKILL, which a slow scan can delay.
                kill_deadline = now + KILL_CONFIRM
            elif now >= kill_deadline:
                break  # Groups found by even this last scan got SIGKILL.
        else:
            signal_groups(groups - signaled, signal.SIGTERM)
        signaled.update(groups)
        output.wait(POLL_INTERVAL)
    if groups:
        output.report(f"{label}: could not confirm termination of process groups {', '.join(map(str, sorted(groups)))}")
    return bool(signaled), not groups and not scan_failed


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
        if interrupted is None:
            interrupted = signum

    for signum in STOP_SIGNALS:
        signal.signal(signum, record_signal)

    terminal, slave = pty.openpty()
    output = TestOutput(terminal)
    exit_status = None
    timed_out = False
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
                        timed_out = True
                    break
                if result is not None:
                    exit_status = result if result >= 0 else 128 - result
                    limit = now + EXIT_DRAIN * NANOSECONDS_PER_SECOND
                if exit_status is not None and not output.open:
                    break
                wait = min(limit - now, int(POLL_INTERVAL * NANOSECONDS_PER_SECOND))
                output.wait(wait / NANOSECONDS_PER_SECOND)
        finally:
            left_processes, cleanup_confirmed = stop_session(process, output, label)

        output.finish_logs(lambda: interrupted is not None)
        if not timed_out:
            if interrupted is not None:
                output.report(f"{label} interrupted by signal {interrupted}")
            elif left_processes:
                outcome = "stopped them" if cleanup_confirmed else "could not confirm they all stopped"
                output.report(f"{label} exited with status {exit_status} but left processes running; {outcome}")
    finally:
        os.close(terminal)
        output.finish_diagnostics()

    if timed_out:
        return 124
    if interrupted is not None:
        return 128 + interrupted
    return exit_status


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("label")
    parser.add_argument("seconds", type=int)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.seconds <= 0 or not args.command:
        parser.error("provide a positive deadline and a command")
    sys.exit(run(args.label, args.seconds, args.command))
