#!/usr/bin/env python3
"""pulpitcam.py -- the Linux program's entry point (counterpart of ../PulpitCam.ps1).

Run it with `python3 pulpitcam.py`, or install the desktop icon with ./install.sh and double-click
that (volunteers should never need a terminal).

WHAT THIS FILE DOES, in order:
  1. makes any unexpected error visible (see _show_fatal and the try/except in main),
  2. starts the log file,
  3. refuses to run a second copy,
  4. checks that Tkinter is installed (it is a separate package on most distributions),
  5. hands over to gui.run(), which runs first-time setup if needed and shows the main window.
All real work lives in the pulpitcam/ package; this file only wires it together, so it stays short.

WHY SO MUCH CARE ABOUT ERRORS: started from a desktop icon there is no terminal, so a Python
traceback would go nowhere and it would look as though clicking the icon did nothing. Every
failure therefore becomes a log entry plus a desktop dialog.
"""

import os
import shutil
import subprocess
import sys

# The program folder holds this file and the pulpitcam/ package. Putting it first on sys.path
# makes `import pulpitcam` find our package wherever the folder was copied to, with nothing
# installed system-wide (the Windows rule "works from any folder, no installer").
APP_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, APP_DIR)

from pulpitcam import __version__, applog, paths, system  # noqa: E402  (must follow the sys.path line)


def _show_fatal(text):
    """Shows an error to the person even when Tkinter itself is missing or broken.

    Tries a Tk message box first; if Tk cannot be used, falls back to zenity (GNOME),
    kdialog (KDE), notify-send, xmessage, and finally stderr. One of these exists on
    practically every desktop.
    """
    try:
        import tkinter
        from tkinter import messagebox
        r = tkinter.Tk()
        r.withdraw()
        messagebox.showerror("PulpitCam", text, parent=r)
        r.destroy()
        return
    except Exception:
        pass
    for cmd in (["zenity", "--error", "--title=PulpitCam", "--no-markup", "--text=" + text],
                ["kdialog", "--title", "PulpitCam", "--error", text],
                ["notify-send", "--urgency=critical", "PulpitCam", text],
                ["xmessage", "-center", text]):
        if shutil.which(cmd[0]):
            try:
                subprocess.run(cmd, timeout=600)
                return
            except Exception:
                continue
    sys.stderr.write("PulpitCam: " + text + "\n")


def main():
    """Starts logging, enforces one copy, checks for Tkinter, then runs the windows. Returns the exit code."""
    applog.initialize_log(paths.log_dir())
    applog.write_log("PulpitCam {} starting (Python {}).".format(__version__, sys.version.split()[0]))

    # One copy at a time: two copies would fight over the camera and the staging folder.
    if not system.enter_single_instance(paths.runtime_dir()):
        _show_fatal("PulpitCam is already open. Look for its window on the taskbar.")
        return 0

    # Tkinter is part of Python, but distributions ship it as a separate package. Say exactly
    # which one to install instead of failing with "No module named tkinter".
    try:
        import tkinter  # noqa: F401
    except ImportError:
        applog.write_log("Tkinter is not installed.", "Error")
        _show_fatal("PulpitCam needs Python's Tkinter, which is not installed.\n\n"
                    "Ubuntu/Debian/Mint: sudo apt install python3-tk\n"
                    "Fedora: sudo dnf install python3-tkinter\n"
                    "Arch: sudo pacman -S tk\n"
                    "openSUSE: sudo zypper install python3-tk")
        return 1

    from pulpitcam import gui  # imported only now, because it needs tkinter
    return gui.run(APP_DIR)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except BaseException as e:
        # Last line of defence. Log the technical detail; show the person one plain sentence.
        import traceback
        applog.write_log("Unhandled error: {}".format(traceback.format_exc()), "Error")
        _show_fatal("PulpitCam hit a problem and could not continue.\n\nDetails are in:\n{}\n\n{}".format(
            paths.log_dir(), e))
        sys.exit(1)
