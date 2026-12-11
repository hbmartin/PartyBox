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
NANOSECONDS_PER_SECOND = 1_000_000_000


def process_groups(session_id):
    # SwiftPM gives its testing helper its own process group within our session.
    processes = subprocess.check_output(
        ["ps", "-axo", "pid=,pgid=,stat="], text=True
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


def stop_session(process):
    deadline = time.monotonic() + TERMINATION_GRACE
    signaled = set()
    while True:
        groups = process_groups(process.pid)
        if not groups:
            break
        if time.monotonic() >= deadline:
            signal_groups(groups, signal.SIGKILL)
            break
        signal_groups(groups - signaled, signal.SIGTERM)
        signaled.update(groups)
        time.sleep(POLL_INTERVAL)
    process.wait()


def copy_output(terminal):
    try:
        output = os.read(terminal, 65_536)
    except OSError as error:
        if error.errno != errno.EIO:  # A closed pseudo-terminal can report EIO instead of EOF.
            raise
        return False
    if not output:
        return False
    sys.stdout.buffer.write(output)
    sys.stdout.buffer.flush()
    return True


def run(label, seconds, command):
    interrupted = None

    def record_signal(signum, _frame):
        nonlocal interrupted
        interrupted = signum

    signal.signal(signal.SIGINT, record_signal)
    signal.signal(signal.SIGTERM, record_signal)

    terminal, slave = pty.openpty()
    process = None
    completed = False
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
        output_open = True
        while True:
            if interrupted is not None:
                print(f"{label} interrupted by signal {interrupted}", file=sys.stderr, flush=True)
                status = 128 + interrupted
                break
            result = process.poll()
            if result is not None and not output_open:
                completed = True
                return result if result >= 0 else 128 - result
            remaining = deadline - time.monotonic_ns()
            if remaining <= 0:
                print(f"{label} exceeded its {seconds}-second deadline", file=sys.stderr, flush=True)
                status = 124
                break
            wait = min(remaining, int(POLL_INTERVAL * NANOSECONDS_PER_SECOND)) / NANOSECONDS_PER_SECOND
            if not output_open:
                time.sleep(wait)
            elif select.select([terminal], [], [], wait)[0]:
                output_open = copy_output(terminal)

        stop_session(process)
        completed = True
        while output_open and select.select([terminal], [], [], 0)[0]:
            output_open = copy_output(terminal)
        return status
    finally:
        try:
            if process is not None and not completed:
                stop_session(process)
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
