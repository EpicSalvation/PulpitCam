"""secrets_store.py -- keeps the camera password (Linux replacement for DPAPI in src/Settings.psm1).

THE PROBLEM: the Windows version encrypts the password with DPAPI, which ties it to the
Windows user account and needs no interaction. Linux has no exact equivalent:

  * The desktop keyring (GNOME Keyring / KWallet via the Secret Service, `secret-tool`) is
    the "proper" place, BUT it is only unlocked automatically when the user typed their
    password to log in. Church PCs are very often set to log in automatically, and then the
    keyring pops up its own "enter password to unlock" dialog at the worst possible moment
    -- in front of a volunteer, before a service. That breaks the one-click promise.
  * "Encrypting" the password with a key stored next to it would only LOOK secure.

THE CHOICE: store the password in its own file that only this Linux user can read (mode
0600, in a 0700 folder). That matches what DPAPI actually protects against on a shared PC
-- other accounts on the same machine -- while being honest that anyone logged in as this
user, root, or someone with the disk in hand can read it. It is a camera password on a
church LAN, so this is the right trade-off; the README says so plainly. The password is
kept out of settings.json so that settings file can be read, copied or shared for support
without leaking it.
"""

import os

from . import paths

_FILE_NAME = "camera-password"


def _password_path(directory=None):
    return os.path.join(directory or paths.config_dir(), _FILE_NAME)


def save_password(password, directory=None):
    """Stores the password in an owner-only file (or removes it when password is empty).

    The file is created with mode 0600 from the start (os.open with an explicit mode), never
    created world-readable and then tightened: otherwise there would be a moment in which
    another user could read it. The umask can only remove permission bits, never add them,
    so 0600 is the most the file can ever have. Writes go to a temp file and are renamed
    into place, so a crash cannot leave half a password behind.
    """
    directory = directory or paths.config_dir()
    path = _password_path(directory)
    if not password:
        clear_password(directory)
        return
    os.makedirs(directory, mode=0o700, exist_ok=True)
    try:
        os.chmod(directory, 0o700)  # tighten a folder that already existed with looser rights
    except OSError:
        pass
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(password)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def load_password(directory=None):
    """Returns the stored password, or "" when there is none or it cannot be read.

    "Cannot be read" deliberately becomes "no password" rather than an exception: the camera
    check will then fail with the normal, plain-language "username or password" message,
    which tells the tech person exactly what to fix.
    """
    try:
        with open(_password_path(directory), "r", encoding="utf-8") as f:
            return f.read()
    except OSError:
        return ""


def clear_password(directory=None):
    """Deletes the stored password, if any (used when the camera login is removed)."""
    try:
        os.remove(_password_path(directory))
    except OSError:
        pass


def has_password(directory=None):
    return os.path.exists(_password_path(directory))
