"""proc.py -- the one way this app runs a short-lived outside program (port of src/Proc.psm1).

WHY IT EXISTS: the camera check runs ffprobe and ffmpeg, and a camera that accepts a
connection and then says nothing would make them wait forever, freezing the check. Every
short run therefore goes through run_tool(), which has a hard time limit.

WHAT WINDOWS NEEDED THAT LINUX DOES NOT: Proc.psm1 is mostly about quoting, because Windows
starts a program from ONE command-line string. On Linux, subprocess passes a list of
arguments straight to the program (execve), so a folder called "OneDrive - First Church"
arrives as one argument with no quoting at all. Always pass a list, never shell=True.

The long-running recording process is NOT started here; recorder.py manages it itself.
"""

import subprocess
from collections import namedtuple

from .system import die_with_parent

# Same shape as the Windows result object, so camera.py reads the same in both versions.
ToolResult = namedtuple("ToolResult", "exit_code stdout stderr timed_out")


def run_tool(path, arguments, timeout_sec=30):
    """Runs a program, waits up to timeout_sec, and returns its exit code and output.

    subprocess.run(timeout=...) reads stdout and stderr together while waiting, so a program
    that prints a lot cannot fill a pipe and deadlock (the problem the Windows version solves
    with async readers), and it kills the program if the time limit passes. A program that
    cannot be started at all (missing or not executable) is reported as exit code 127, the
    shell's "command not found", rather than an exception, so callers have one path to handle.
    errors="replace" stops a stray non-UTF-8 byte in a camera's error text from crashing us.

    Safe to call from a worker thread (the window runs the camera check on one): the
    die_with_parent signal is tied to the calling thread, and that thread is blocked right
    here until the program has finished, so it can never fire early.
    """
    try:
        done = subprocess.run(
            [path] + list(arguments),
            stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=timeout_sec, preexec_fn=die_with_parent)
        return ToolResult(done.returncode, done.stdout or "", done.stderr or "", False)
    except subprocess.TimeoutExpired as e:
        # e.stdout/e.stderr hold whatever was printed before the kill; they may be bytes or None.
        def _text(v):
            if v is None:
                return ""
            return v.decode("utf-8", "replace") if isinstance(v, bytes) else v
        return ToolResult(-1, _text(e.stdout), _text(e.stderr), True)
    except OSError as e:
        return ToolResult(127, "", str(e), False)
