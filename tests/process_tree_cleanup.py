#!/usr/bin/env python3
"""Integration test for repeated-interrupt process-tree cleanup.

Run after building perfkit:
    python3 tests/process_tree_cleanup.py zig-out/bin/perfkit
or register/run it with `zig build test-integration`.
"""

import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BINARY = ROOT / "zig-out" / "bin" / "perfkit"
BINARY = DEFAULT_BINARY


def read_identity(pid):
    """Return (state, starttime), or None when the PID is gone."""
    try:
        text = Path(f"/proc/{pid}/stat").read_text()
    except FileNotFoundError:
        return None
    closing_paren = text.rfind(")")
    if closing_paren < 0:
        return None
    fields = text[closing_paren + 2 :].split()
    if len(fields) <= 19:
        return None
    # After comm, field 3 is state and field 22 is starttime.
    return fields[0], fields[19]


def read_pid(directory, name):
    try:
        return int((Path(directory) / name).read_text().strip())
    except (FileNotFoundError, ValueError):
        return None


def wait_for_records(directory, records, timeout=5.0):
    deadline = time.monotonic() + timeout
    names = ("root", "child", "grandchild")
    while time.monotonic() < deadline:
        for name in names:
            if name in records:
                continue
            pid = read_pid(directory, name)
            if pid is None:
                continue
            identity = read_identity(pid)
            if identity is not None:
                records[name] = (pid, identity)
        if len(records) == len(names):
            return records
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for process tree; records={records}")


def wait_for_exit(records, timeout=5.0):
    pending = dict(records)
    deadline = time.monotonic() + timeout
    while pending and time.monotonic() < deadline:
        for name, (pid, (_, starttime)) in list(pending.items()):
            current = read_identity(pid)
            # A zombie has exited; a different starttime means the original
            # process is gone and the PID has been reused.
            if current is None or current[1] != starttime or current[0] == "Z":
                del pending[name]
        if pending:
            time.sleep(0.05)
    if pending:
        raise AssertionError(f"descendants still running: {pending}")


def cleanup(proc, directory, records):
    if proc.poll() is None:
        try:
            proc.kill()
            proc.wait(timeout=2)
        except (OSError, subprocess.TimeoutExpired):
            pass
    if proc.stderr is not None:
        proc.stderr.close()

    helper = str(Path(__file__).resolve()).encode()
    for name in ("root", "child", "grandchild"):
        pid = records.get(name, (None, None))[0] or read_pid(directory, name)
        if pid is None:
            continue
        current = read_identity(pid)
        if current is None or current[0] == "Z":
            continue
        expected = records.get(name)
        if expected is not None and current[1] != expected[1][1]:
            continue
        try:
            cmdline = Path(f"/proc/{pid}/cmdline").read_bytes()
            if helper not in cmdline:
                continue
            os.kill(pid, signal.SIGKILL)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            pass


def helper_main(directory):
    """Create root -> child -> grandchild; only the root accepts SIGTERM."""
    directory = Path(directory)
    (directory / "root").write_text(str(os.getpid()))

    child = os.fork()
    if child == 0:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        grandchild = os.fork()
        if grandchild == 0:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            (directory / "grandchild").write_text(str(os.getpid()))
            while True:
                time.sleep(1)
        (directory / "child").write_text(str(os.getpid()))
        while True:
            time.sleep(1)

    (directory / "child").write_text(str(child))
    while True:
        time.sleep(1)


def natural_helper_main(directory):
    """Create a nested tree whose members exit naturally in root-first order."""
    directory = Path(directory)
    (directory / "root").write_text(str(os.getpid()))
    child = os.fork()
    if child == 0:
        grandchild = os.fork()
        if grandchild == 0:
            (directory / "grandchild").write_text(str(os.getpid()))
            time.sleep(1.2)
            os._exit(0)
        (directory / "child").write_text(str(os.getpid()))
        time.sleep(0.8)
        os._exit(0)
    (directory / "child").write_text(str(child))
    time.sleep(0.4)
    os._exit(0)


class ProcessTreeCleanupTest(unittest.TestCase):
    def test_repeated_interrupts_kill_nested_descendants(self):
        with tempfile.TemporaryDirectory() as directory:
            helper = Path(__file__).resolve()
            proc = subprocess.Popen(
                [str(BINARY), "run", "--", sys.executable, str(helper), "--helper", directory],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            records = {}
            try:
                wait_for_records(directory, records)
                # The first interrupt enters graceful cleanup; subsequent
                # interrupts exercise the forced SIGKILL path.
                for _ in range(3):
                    if proc.poll() is not None:
                        break
                    try:
                        os.kill(proc.pid, signal.SIGINT)
                    except ProcessLookupError:
                        break
                    time.sleep(0.15)
                proc.wait(timeout=10)
                wait_for_exit(records)
            finally:
                cleanup(proc, directory, records)

    def test_nested_descendants_exit_without_leftovers(self):
        with tempfile.TemporaryDirectory() as directory:
            helper = Path(__file__).resolve()
            proc = subprocess.Popen(
                [str(BINARY), "run", "--", sys.executable, str(helper), "--helper-natural", directory],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            records = {}
            try:
                wait_for_records(directory, records)
                proc.wait(timeout=10)
                wait_for_exit(records)
            finally:
                cleanup(proc, directory, records)


def main():
    global BINARY
    if len(sys.argv) > 1 and sys.argv[1] == "--helper":
        helper_main(sys.argv[2])
        return
    if len(sys.argv) > 1 and sys.argv[1] == "--helper-natural":
        natural_helper_main(sys.argv[2])
        return
    if len(sys.argv) > 1:
        BINARY = Path(sys.argv[1]).resolve()
    if not BINARY.is_file():
        raise SystemExit(f"perfkit binary not found: {BINARY}; build it first")
    unittest.main(argv=[sys.argv[0]])


if __name__ == "__main__":
    main()
