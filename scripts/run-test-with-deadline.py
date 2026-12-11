"""Run a test step with live output and a wall-clock deadline."""

import argparse
import errno
import os
import pty
import select
import signal
import subprocess
import sys
import termios
import time


POLL_INTERVAL = 0.1
TERMINATION_GRACE = 5
EXIT_DRAIN = 2
NANOSECONDS_PER_SECOND = 1_000_000_000
STOP_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)


def silence(stream):
    # Python exits with status 120 when it cannot flush a stream whose reader has gone.
    devnull = os.open(os.devnull, os.O_WRONLY)
    os.dup2(devnull, stream.fileno())
    os.close(devnull)


def report(message):
    try:
        print(message, file=sys.stderr, flush=True)
    except OSError:  # The log reader can already be gone, as after a terminal hangup.
        silence(sys.stderr)


def process_groups(session_id):
    # SwiftPM gives its testing helper its own process group within our session.
    processes = subprocess.check_output(
        ["ps", "-A", "-o", "pid=,pgid=,stat="], text=True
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
    """Copies the test's pseudo-terminal to stdout until every writer has closed it."""

    def __init__(self, terminal):
        self.terminal = terminal
        self.open = True

    def wait(self, seconds):
        """Copy output for up to the given time, returning early if the terminal closes."""
        if not self.open:
            time.sleep(seconds)
            return
        end = time.monotonic() + seconds
        while self.open:
            remaining = end - time.monotonic()
            if remaining <= 0 or not select.select([self.terminal], [], [], remaining)[0]:
                return
            self.copy()

    def drain(self):
        while self.open and select.select([self.terminal], [], [], 0)[0]:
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
        try:
            sys.stdout.buffer.write(output)
            sys.stdout.buffer.flush()
        except OSError:
            # Keep reading after the log reader goes, so the tests never block on a full terminal.
            silence(sys.stdout)


def stop_session(process, output):
    """Stop every process in the test's session and return whether any were still running."""
    deadline = time.monotonic() + TERMINATION_GRACE
    signaled = set()
    while True:
        groups = process_groups(process.pid)
        if process.poll() is None:
            groups.add(process.pid)  # Unreaped, so its process group ID cannot have been reused.
        if not groups:
            break
        if time.monotonic() >= deadline:
            signal_groups(groups, signal.SIGKILL)
            break
        signal_groups(groups - signaled, signal.SIGTERM)
        signaled.update(groups)
        output.wait(POLL_INTERVAL)
    process.wait()
    output.drain()
    return bool(signaled)


def run(label, seconds, command):
    interrupted = None

    def record_signal(signum, _frame):
        nonlocal interrupted
        interrupted = signum

    for signum in STOP_SIGNALS:
        signal.signal(signum, record_signal)

    terminal, slave = pty.openpty()
    output = TestOutput(terminal)
    process = None
    exit_status = None
    try:
        try:
            # Use a terminal for SwiftPM's live status while preserving ordinary log newlines.
            settings = termios.tcgetattr(slave)
            settings[1] &= ~termios.ONLCR
            termios.tcsetattr(slave, termios.TCSANOW, settings)
            process = subprocess.Popen(
                command, stdin=subprocess.DEVNULL, stdout=slave, stderr=slave,
                start_new_session=True,
            )
        finally:
            os.close(slave)

        deadline = time.monotonic_ns() + seconds * NANOSECONDS_PER_SECOND
        drain_deadline = None
        while True:
            if interrupted is not None:
                report(f"{label} interrupted by signal {interrupted}")
                return 128 + interrupted
            now = time.monotonic_ns()
            result = process.poll()
            if result is not None:
                # The command finished in time, so its status stands even if a child holds the terminal.
                if drain_deadline is None:
                    drain_deadline = now + EXIT_DRAIN * NANOSECONDS_PER_SECOND
                if not output.open or now >= drain_deadline:
                    exit_status = result if result >= 0 else 128 - result
                    return exit_status
                limit = drain_deadline
            elif now >= deadline:
                report(f"{label} exceeded its {seconds}-second deadline")
                return 124
            else:
                limit = deadline
            output.wait(min(limit - now, int(POLL_INTERVAL * NANOSECONDS_PER_SECOND)) / NANOSECONDS_PER_SECOND)
    finally:
        try:
            if process is not None and stop_session(process, output) and exit_status is not None:
                report(f"{label} exited with status {exit_status} but left processes running; stopped them")
        finally:
            os.close(terminal)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("label")
    parser.add_argument("seconds", type=int)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.seconds <= 0 or not args.command:
        parser.error("provide a positive deadline and a command")
    sys.exit(run(args.label, args.seconds, args.command))
