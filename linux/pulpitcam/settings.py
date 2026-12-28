"""settings.py -- remembers the camera address, save folder and split choice (port of src/Settings.psm1).

WHY IT EXISTS: the whole point of the design is that a normal Sunday is "open the app,
click Check camera, click Start". That only works if last time's answers are remembered
somewhere safe. This module owns that file (settings.json) and also builds the RTSP address
from the saved pieces, because the address is the one thing that must be exactly right for
the camera to answer.

DESIGN RULES (same as Windows): (1) a missing or damaged settings file must never stop the
app from starting -- it falls back to defaults; (2) saving must never leave a half-written
file, even if the PC loses power mid-save.

DIFFERENCE FROM WINDOWS: the camera password is NOT in settings.json. Windows encrypts it
with DPAPI inside the settings file; Linux has no equivalent that works without a desktop
keyring being unlocked (see secrets_store.py for why), so the password lives in its own
owner-only file and this module only builds the URL from whatever password it is handed.
"""

import json
import os
import re
from urllib.parse import quote


def get_default_settings():
    """Returns a fresh dict holding every setting at its default value.

    One place that lists every setting and its default. get_settings() starts from this, so
    a settings file saved by an older version (missing newer keys) still loads, and the rest
    of the app can rely on every key existing. Key names match the Windows settings.json so
    a tech person who knows one version can read the other's file.
    """
    return {
        "CameraHost": "",                  # camera Wi-Fi IP address, filled in during setup
        "CameraPort": 554,                 # standard RTSP port, per NearStream's documentation
        "CameraPath": "/live/mainstream",  # the VM33's main stream path, per NearStream
        "Username": "",                    # only needed if the camera has a login
        "SaveFolder": "",                  # where finished recordings are moved to
        "SplitMinutes": 30,                # 0 = do not split; otherwise start a new file this often
        "FfmpegPath": "",                  # filled in when the user picks their own ffmpeg
        "SetupDone": False,                # the first-run wizard sets this when finished
    }


def get_settings(path):
    """Loads settings.json, falling back to defaults when it is missing or damaged.

    Copies over only saved values whose key is known, so a stray key in the file cannot leak
    into the app. A corrupt file (a crash during an old save, someone editing it by hand) is
    renamed to settings.json.bad rather than deleted, so a tech person can look at it, and
    the app carries on with defaults instead of refusing to start.
    """
    settings = get_default_settings()
    if not os.path.exists(path):
        return settings
    try:
        with open(path, "r", encoding="utf-8-sig") as f:  # -sig: tolerate a BOM from a Windows editor
            loaded = json.load(f)
        if not isinstance(loaded, dict):
            raise ValueError("settings file does not contain an object")
        for key, value in loaded.items():
            if key in settings:
                settings[key] = value
    except (OSError, ValueError):
        # json.JSONDecodeError is a ValueError subclass, so damaged JSON lands here too.
        try:
            os.replace(path, path + ".bad")
        except OSError:
            pass
        settings = get_default_settings()
    return settings


def save_settings(path, settings):
    """Writes settings.json safely: temp file, flush to disk, then an atomic rename.

    os.replace() is atomic on the same filesystem on Linux, so at every instant either the
    old complete file or the new complete file exists. fsync before the rename makes sure
    the new content has actually reached the disk; without it, a power cut right after the
    rename can leave a zero-length settings.json on ext4, which would send the next launch
    down the "corrupt file" path and lose the remembered camera address.
    """
    directory = os.path.dirname(path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(settings, f, indent=2, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def to_camera_host(text):
    """Reduces whatever a person typed in the "camera address" box to just the host/IP.

    People paste all sorts of things: "192.168.1.50 " with a trailing space, a whole
    rtsp:// address copied from the camera app, or "ip:port". The rest of the app needs
    only the host, so this strips the scheme, any login, the port and the path. Without
    it, a pasted full address would become rtsp://rtsp://... and the check would fail with
    a confusing message.
    """
    t = str(text or "").strip()
    t = re.sub(r"^[A-Za-z][A-Za-z0-9+.-]*://", "", t)  # drop "rtsp://"
    t = re.sub(r"^[^/@]*@", "", t)                       # drop "user:pass@"
    t = re.split(r"[/:]", t)[0]                          # drop ":554" and "/live/mainstream"
    return t.strip()


def to_camera_port(text):
    """Turns what was typed in the "Port" box into a port number, or None if it is not one.

    A port must be a whole number from 1 to 65535. Returning None (instead of guessing) lets
    the window say what is wrong rather than quietly saving a port that could never connect.
    """
    t = str(text if text is not None else "").strip()
    if not re.fullmatch(r"\d{1,5}", t):
        return None
    n = int(t)
    if n < 1 or n > 65535:
        return None
    return n


def to_camera_path(text):
    """Cleans up what was typed in the "Path" box so it always starts with a single "/".

    Camera manuals show the stream address in different ways ("live/ch0", "/live/ch0", or a
    whole rtsp://192.168.1.50:554/live/ch0 copied from the manual). This keeps only the path
    part, so the built address is never rtsp://host:554live/ch0.
    """
    t = str(text or "").strip()
    t = re.sub(r"^[A-Za-z][A-Za-z0-9+.-]*://[^/]*", "", t)  # drop "rtsp://host:port" if pasted
    if not t.startswith("/"):
        t = "/" + t
    return t


def get_camera_url(settings, password=""):
    """Builds the rtsp:// address from the saved settings and the (separately stored) password.

    Username and password are percent-encoded because characters such as @ : / # % mean
    something inside a URL; an unencoded "p@ss" password would be read as a different host
    and the camera would never be reached. safe="" makes quote() encode "/" as well, which
    its default does not. The password is only used when there is a username, matching how
    RTSP cameras (and the Windows version) treat a password with no user.
    """
    login = ""
    if settings.get("Username"):
        login = quote(str(settings["Username"]), safe="")
        if password:
            login += ":" + quote(str(password), safe="")
        login += "@"
    path = str(settings.get("CameraPath") or "")
    if not path.startswith("/"):
        path = "/" + path
    return "rtsp://{}{}:{}{}".format(login, settings.get("CameraHost", ""), settings.get("CameraPort", 554), path)
