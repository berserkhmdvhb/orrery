#!/usr/bin/env python3
"""Runs a command on a terminal of its own: tty_run.py [--when TEXT (--type LINE | --signal NAME)]... -- COMMAND...

Each step waits until TEXT is in the output, then types the line or signals the command. Prints the output as it comes; exits as the command does.
PTY_SECONDS: how long it may run (default 30).
"""

import os
import pty
import select
import signal
import sys
import time

args = sys.argv[1:]
steps = []
while args[0] != "--":
    if args[0] != "--when" or args[2] not in ("--type", "--signal"):
        sys.exit("usage: tty_run.py [--when TEXT (--type LINE | --signal NAME)]... -- COMMAND...")
    steps.append((args[1].encode(), args[2], args[3]))
    args = args[4:]
pid, master = pty.fork()
if pid == 0:
    # a caller that ran in the background or in parallel passes INT on as ignored, and Python ignores PIPE
    for name in ("SIGINT", "SIGTERM", "SIGHUP", "SIGPIPE"):
        signal.signal(getattr(signal, name), signal.SIG_DFL)
    os.execvp(args[1], args[1:])  # noqa: S606 (the command under test, from the test's own arguments)
out = b""
end = time.monotonic() + float(os.environ.get("PTY_SECONDS", "30"))
while time.monotonic() < end:
    if steps and steps[0][0] in out:
        _, what, value = steps.pop(0)
        if what == "--type":
            os.write(master, value.encode() + b"\n")
        else:
            # the child alone, which this process started: never a group
            os.kill(pid, getattr(signal, "SIG" + value))
    if select.select([master], [], [], 0.05)[0]:
        try:
            data = os.read(master, 4096)
        except OSError:
            break
        if not data:
            break
        out += data
        # as it comes, so that a caller can act while the command still waits
        sys.stdout.buffer.write(data.replace(b"\r", b""))
        sys.stdout.flush()
else:
    os.kill(pid, signal.SIGKILL)
    print("\ntty_run.py: timed out", flush=True)
status = os.waitpid(pid, 0)[1]
sys.exit(os.waitstatus_to_exitcode(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
