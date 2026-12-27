"""system.py -- the few places PulpitCam has to talk to the operating system (port of src/Windows.psm1).

WHY A SEPARATE FILE: keep-awake, the "only one copy" lock, the warning sound, opening a
folder in the file manager and measuring disk space all depend on what this particular
Linux desktop has installed. Isolating them means the rest of the app has no
desktop-specific code, and every function here is written to be HARMLESS when its tool is
missing -- it returns a safe value instead of raising -- because none of these features is
worth losing a recording over.
"""

import ctypes
import fcntl
import os
import shutil
import signal
import subprocess
import sys

from .applog import write_log


# ------------------------------------------------------------------------------------------
# Keep the PC awake while recording
# ------------------------------------------------------------------------------------------
class KeepAwake:
    """Stops the PC suspending while recording, by holding a systemd-logind "inhibitor lock".

    WHY: without it an old laptop's power settings can suspend the PC 15 minutes into a
    sermon and silently end the recording (the Windows version uses SetThreadExecutionState
    for the same reason).

    HOW: `systemd-inhibit ... sleep infinity` asks logind (present on Ubuntu, Debian, Fedora,
    Mint, Arch, openSUSE...) to block suspend for as long as that child process lives; we
    kill the child to release it. In "block" mode logind refuses the suspend no matter who
    asked for it (the desktop's idle timer, the power button policy), which is what we want.
    The screen may still blank; only system sleep is blocked.

    handle-lid-switch is included so closing a laptop lid does not suspend it mid-service,
    but some polkit policies refuse that one to normal users. If the first attempt exits at
    once, we retry with only sleep+idle, which every desktop allows.
    """

    def __init__(self):
        self._proc = None

    def set(self, on):
        """Turns keep-awake on or off. Returns True when the request was accepted."""
        if not on:
            self._release()
            return True
        if self._proc and self._proc.poll() is None:
            return True  # already held
        exe = shutil.which("systemd-inhibit")
        if not exe:
            write_log("systemd-inhibit not found; cannot stop the PC sleeping while recording.", "Warn")
            return False
        for what in ("sleep:idle:handle-lid-switch", "sleep:idle"):
            try:
                proc = subprocess.Popen(
                    [exe, "--what=" + what, "--who=PulpitCam", "--why=Recording a sermon", "--mode=block",
                     "sleep", "infinity"],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    preexec_fn=die_with_parent)
            except OSError as e:
                write_log("Could not start systemd-inhibit: {}".format(e), "Warn")
                return False
            try:
                # A refused inhibitor makes systemd-inhibit exit almost immediately.
                proc.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                self._proc = proc
                write_log("Keep-awake on ({}).".format(what))
                return True
        write_log("systemd-inhibit refused to block sleep; the PC may suspend while recording.", "Warn")
        return False

    def _release(self):
        if self._proc:
            try:
                self._proc.terminate()
                self._proc.wait(timeout=3)
            except Exception:
                try:
                    self._proc.kill()
                except Exception:
                    pass
            self._proc = None


# ------------------------------------------------------------------------------------------
# Child processes must not outlive PulpitCam
# ------------------------------------------------------------------------------------------
_PR_SET_PDEATHSIG = 1  # from <linux/prctl.h>

# libc is loaded once here, in the parent, so the child (see die_with_parent) only has to make
# one function call between fork and exec. Doing as little as possible in that window is the
# documented way to keep preexec_fn safe in a program that also runs threads.
try:
    _libc = ctypes.CDLL(None, use_errno=True)
except Exception:
    _libc = None


def die_with_parent(sig=signal.SIGINT):
    """For use as Popen(preexec_fn=...): ask Linux to send `sig` to the child if we die.

    WHY: if PulpitCam itself crashed or was killed, an orphaned ffmpeg would keep writing to
    the staging folder with nobody supervising it -- for hours, until the disk filled. With
    PR_SET_PDEATHSIG the kernel sends ffmpeg SIGINT the moment we disappear, and ffmpeg
    treats SIGINT exactly like the "q" key: it finishes the current file properly and exits.
    The finished files are then offered for moving at the next start.

    CAVEAT for maintainers: the signal fires when the *thread* that started the child exits,
    not the whole process. All children are therefore started from the main (window) thread,
    which lives as long as the program. Never start ffmpeg from a worker thread.

    KNOWN LIMIT (measured, see tests/test_recording.py): when the dying PulpitCam has several
    threads, the kernel can hand ffmpeg to another, still-exiting thread first and then to init,
    delivering the signal TWICE. ffmpeg treats a second signal as "exit immediately" and skips
    writing the file's trailer. The MKV still plays: at a real camera's bitrate only the last
    fraction of a second (what ffmpeg had buffered) is missing, exactly as after a hard kill.
    That is why recordings are MKV, not MP4. It is still far better than the alternative, an
    unsupervised ffmpeg recording until the disk is full.

    Runs in the child between fork and exec, so it must stay tiny and must not raise.
    """
    try:
        if _libc is not None:
            _libc.prctl(_PR_SET_PDEATHSIG, int(sig), 0, 0, 0)
    except Exception:
        pass


# ------------------------------------------------------------------------------------------
# Only one copy at a time
# ------------------------------------------------------------------------------------------
_instance_lock_file = None  # kept open for the life of the process; closing it releases the lock


def enter_single_instance(lock_dir, name="pulpitcam"):
    """Claims the "only one PulpitCam at a time" lock; returns False if another copy has it.

    Two copies would fight over the same camera and staging folder, and double-clicking an
    icon twice is very easy. The lock is an flock() on a file: the kernel releases it
    automatically when the process ends for ANY reason (crash, kill -9, power cut), so
    unlike a "pid file" it can never be left stale. If anything unexpected goes wrong we
    return True: failing to ENFORCE the rule must never stop the sermon being recorded.
    """
    global _instance_lock_file
    try:
        os.makedirs(lock_dir, exist_ok=True)
        f = open(os.path.join(lock_dir, name + ".lock"), "a+")
        try:
            fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            f.close()
            return False
        _instance_lock_file = f
        return True
    except Exception as e:
        write_log("Single-instance check failed ({}); continuing.".format(e), "Warn")
        return True


# ------------------------------------------------------------------------------------------
# Disk space
# ------------------------------------------------------------------------------------------
def get_free_gb(path):
    """Free space, in gigabytes, on the filesystem that holds path.

    The path may not exist yet (the staging folder before the first recording), so we walk up
    to the nearest folder that does. If space cannot be measured the answer is "a huge
    number", never zero: a failure to MEASURE must not be mistaken for a full disk and make
    the app stop a recording.
    """
    try:
        p = os.path.abspath(path or "/")
        while not os.path.exists(p):
            parent = os.path.dirname(p)
            if parent == p:
                break
            p = parent
        return shutil.disk_usage(p).free / (1024 ** 3)
    except Exception:
        return float(sys.float_info.max)


# ------------------------------------------------------------------------------------------
# Warning sound
# ------------------------------------------------------------------------------------------
# Freedesktop sound theme files, present on most desktops (package sound-theme-freedesktop).
_SOUND_FILES = (
    "/usr/share/sounds/freedesktop/stereo/alarm-clock-elapsed.oga",
    "/usr/share/sounds/freedesktop/stereo/complete.oga",
    "/usr/share/sounds/freedesktop/stereo/bell.oga",
)


def play_alert_sound(fallback_bell=None):
    """Plays an attention-getting sound (used once when the camera is lost).

    Linux has no single "play the system alarm" call, so we try, in order: the desktop's
    event-sound player (canberra-gtk-play), then the PulseAudio/PipeWire file players with a
    freedesktop sound file. Each is started in the background so the window never freezes.
    If none exists, fallback_bell (the Tk bell) is called. A missing sound must never cause
    an error box, so everything is caught.
    """
    try:
        if shutil.which("canberra-gtk-play"):
            subprocess.Popen(["canberra-gtk-play", "--id=alarm-clock-elapsed", "--description=PulpitCam"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return
        sound = next((s for s in _SOUND_FILES if os.path.exists(s)), None)
        if sound:
            for player in ("paplay", "pw-play", "ogg123"):
                if shutil.which(player):
                    subprocess.Popen([player, sound], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    return
    except Exception:
        pass
    try:
        if fallback_bell:
            fallback_bell()
    except Exception:
        pass


# ------------------------------------------------------------------------------------------
# Open a folder in the file manager
# ------------------------------------------------------------------------------------------
def open_folder(path):
    """Opens path in the desktop's file manager (Files, Dolphin, Thunar, Nemo...).

    xdg-open is the desktop-neutral way to do that. Returns False if it is not installed, so
    the window can say where the folder is instead.
    """
    exe = shutil.which("xdg-open")
    if not exe:
        return False
    subprocess.Popen([exe, path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    return True
