#!/usr/bin/env python3
"""Run a command on a terminal of its own and type whole lines when a prompt shows: pty_drive.py TEXT LINE [TEXT LINE...] -- CMD...

It prints what the terminal showed and exits with the command's status.
"""

import os
import pty
import select
import signal
import sys


def main() -> int:
    cut = sys.argv.index("--")
    steps = sys.argv[1:cut]
    command = sys.argv[cut + 1 :]
    pid, master = pty.fork()
    if pid == 0:
        os.execv(command[0], command)
    shown = b""
    seen = 0
    while True:
        ready, _, _ = select.select([master], [], [], 20)
        if not ready:  # an expected prompt never came: end the command, or waiting for it would hang the test
            os.kill(pid, signal.SIGTERM)
            break
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        shown += chunk
        if steps and steps[0].encode() in shown[seen:]:
            seen = len(shown)
            os.write(master, steps[1].encode() + b"\n")
            steps = steps[2:]
    _, status = os.waitpid(pid, 0)
    sys.stdout.write(shown.decode(errors="replace"))
    return os.waitstatus_to_exitcode(status)


if __name__ == "__main__":
    sys.exit(main())
