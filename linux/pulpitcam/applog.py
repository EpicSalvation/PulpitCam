"""applog.py -- the app's diary (Linux port of src/Logging.psm1).

WHY IT EXISTS: PulpitCam is started from a desktop icon, so there is no terminal for error
messages to appear in. Everything technical goes into a small daily log file instead, and
the windows show only plain-language sentences (design section 7.6). The log is what a tech
person reads when a Sunday goes wrong.

WHY NOT THE STANDARD `logging` MODULE: it would work, but it can raise on a full disk in
some handler configurations, its rotation classes rotate by size or by "midnight while
running" rather than "one file per calendar day", and its configuration is global state
that is easy to break by accident. This module is ~60 lines with one rule (below), which is
easier for a future maintainer to trust. It is also named `applog`, not `logging`, so it
can never shadow the standard library module.

THE ONE RULE: logging must NEVER be able to stop a recording. Every function here swallows
its own errors. A full disk or an unwritable log file costs us a log line, not a sermon.
"""

import os
import re
import sys
import threading
import time
from datetime import datetime, timedelta

# Path of today's log file, or None when logging could not be set up (then we use stderr).
_log_file = None

# The recorder's stderr reader runs on a background thread and can log at the same moment as
# the window thread. Appending from two threads at once can interleave half-lines, so writes
# are serialised with this lock.
_lock = threading.Lock()

# Turns  rtsp://user:password@host  into  rtsp://***@host  before anything is written.
# Same expression as the Windows version: everything after "://" up to the first "@", as
# long as it contains no "/", "@" or whitespace (so it cannot swallow a path by mistake).
_CREDENTIALS = re.compile(r"(?<=://)[^/@\s]+@")


def mask_credentials(text):
    """Returns text with any URL login (user:password@) replaced by ***@.

    The RTSP address contains the camera password when the camera needs one, and it is
    exactly the kind of text that gets logged by accident (ffmpeg error messages repeat it).
    The log folder is readable by anyone who can use this account, so it is masked here, in
    the one place every log line passes through.
    """
    return _CREDENTIALS.sub("***@", str(text))


def initialize_log(directory, keep_days=30):
    """Chooses the log folder, creates it, and deletes log files older than keep_days.

    Called once at startup. Each day gets its own file (pulpitcam-YYYY-MM-DD.log), so old
    days are easy to delete. Rotation only ever removes files whose name matches
    pulpitcam-*.log: the log folder is the one place this app deletes anything, and it
    must never be able to touch a recording. If the folder cannot be created, logging
    quietly falls back to stderr.
    """
    global _log_file
    try:
        os.makedirs(directory, exist_ok=True)
        _log_file = os.path.join(directory, "pulpitcam-{:%Y-%m-%d}.log".format(datetime.now()))

        cutoff = time.time() - timedelta(days=keep_days).total_seconds()
        for name in os.listdir(directory):
            # Deliberately narrow filter, see the docstring.
            if not (name.startswith("pulpitcam-") and name.endswith(".log")):
                continue
            path = os.path.join(directory, name)
            try:
                if os.path.isfile(path) and os.path.getmtime(path) < cutoff:
                    os.remove(path)
            except OSError:
                pass  # a log we cannot delete today will be tried again tomorrow
    except OSError:
        _log_file = None


def write_log(message, level="Info"):
    """Appends one timestamped line to today's log file. Never raises.

    level is one of Info, Warn, Error (same words as the Windows log, so the two versions'
    logs can be read the same way). Credentials are masked first (see mask_credentials).
    """
    try:
        line = "{:%Y-%m-%d %H:%M:%S} [{}] {}\n".format(datetime.now(), level, mask_credentials(message))
        with _lock:
            if _log_file:
                # Opening per line (instead of keeping the file open) means a log file that
                # was deleted or rotated by hand is simply recreated; it costs microseconds.
                with open(_log_file, "a", encoding="utf-8") as f:
                    f.write(line)
            else:
                sys.stderr.write(line)
    except Exception:
        # The log itself is broken (disk full, permissions). Try stderr; ignore if even that fails.
        try:
            sys.stderr.write("[log unavailable] {}\n".format(mask_credentials(message)))
        except Exception:
            pass


def get_log_file():
    """Returns the current log file path (or None), so error messages can say where to look."""
    return _log_file
