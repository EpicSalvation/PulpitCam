"""paths.py -- where PulpitCam keeps its files on Linux.

WHY IT EXISTS: on Windows everything per-user lives under %LOCALAPPDATA%\\PulpitCam. Linux
desktops follow the XDG Base Directory convention instead: settings under ~/.config, data
(logs, the staging folder) under ~/.local/share. Every module that needs a location asks
this one, so the layout is defined in exactly one place and is easy to change.

All folders here are inside the user's home directory, so nothing needs root/sudo, and a
locked-down church account can still write them (the Windows design rule "no admin rights").

Environment variables are read on every call (not cached at import) so tests can point
XDG_CONFIG_HOME / XDG_DATA_HOME at a temporary folder.
"""

import os
import subprocess


def _xdg(var, fallback):
    """Returns $var if it is set to an absolute path, else ~/fallback (the XDG rule)."""
    value = os.environ.get(var, "")
    # The XDG spec says relative paths in these variables are invalid and must be ignored.
    if value and os.path.isabs(value):
        return value
    return os.path.join(os.path.expanduser("~"), fallback)


def config_dir():
    """~/.config/pulpitcam: settings.json and the camera password file."""
    return os.path.join(_xdg("XDG_CONFIG_HOME", ".config"), "pulpitcam")


def data_dir():
    """~/.local/share/pulpitcam: logs and the staging folder."""
    return os.path.join(_xdg("XDG_DATA_HOME", os.path.join(".local", "share")), "pulpitcam")


def settings_path():
    return os.path.join(config_dir(), "settings.json")


def log_dir():
    return os.path.join(data_dir(), "logs")


def staging_dir():
    """The local folder where ffmpeg writes while recording (never the cloud folder).

    Recording straight into a synced folder lets the sync client grab half-written files and
    upload them over and over. We record locally, then move each finished part (mover.py).
    """
    return os.path.join(data_dir(), "staging")


def runtime_dir():
    """A per-user folder for the single-instance lock file.

    $XDG_RUNTIME_DIR (/run/user/<uid>) is the right place: it is private to the user and is
    emptied at logout, so a stale lock can never survive a reboot. Some minimal sessions do
    not set it, so fall back to the data folder (the lock still works there, see system.py).
    """
    value = os.environ.get("XDG_RUNTIME_DIR", "")
    if value and os.path.isdir(value):
        return value
    return data_dir()


def videos_dir():
    """The user's Videos folder, for the "This PC only" save choice.

    `xdg-user-dir VIDEOS` knows about renamed and translated folders ("Vidéos", "Videos" on
    a Spanish desktop is "Vídeos"...). If the tool is missing or answers with the home
    folder itself (its way of saying "not configured"), use ~/Videos.
    """
    home = os.path.expanduser("~")
    try:
        out = subprocess.run(["xdg-user-dir", "VIDEOS"], capture_output=True, text=True, timeout=5).stdout.strip()
        if out and os.path.isabs(out) and os.path.normpath(out) != os.path.normpath(home):
            return out
    except (OSError, subprocess.SubprocessError):
        pass
    return os.path.join(home, "Videos")
