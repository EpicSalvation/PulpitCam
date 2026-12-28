"""cloud_folders.py -- finds the cloud-sync folders on this PC (Linux port of src/CloudFolders.psm1).

WHY IT EXISTS: the church wants recordings to upload without anyone doing anything. The
simplest way to get that is to save into a folder that a sync app already watches. A
non-technical person should not have to hunt for that folder, so the setup wizard asks this
module "which cloud folders does this PC have?" and offers them as a list. It only looks in
the DEFAULT places each service uses on Linux; anything unusual is covered by the wizard's
"Choose a folder..." button.

WHICH SERVICES: the Linux landscape differs from Windows. Dropbox, pCloud, MEGA, Nextcloud,
ownCloud, Synology Drive and Insync have real Linux clients; OneDrive and Google Drive have no
official Linux client, so we look for the folders the popular community clients use
(abraunegg "onedrive", Insync, rclone/google-drive-ocamlfuse users' usual folder names).
GNOME Online Accounts' Google Drive is deliberately NOT offered: it is a gvfs network view,
not a synced folder, and writing gigabyte files into it is slow and fragile.

HOW IT IS TESTED: real lookups depend on the user's home folder. get_cloud_folders() accepts a
`probe` dict of replaceable functions, so tests can describe a pretend PC.
"""

import json
import os
import re

from .applog import write_log


def get_default_probe():
    """The real lookups used when no test probe is supplied: home folder, exists, read text, list dir."""
    def read_text(path):
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                return f.read()
        except OSError:
            return None

    def list_dir(path):
        try:
            return sorted(os.listdir(path))
        except OSError:
            return []

    return {
        "home": lambda: os.path.expanduser("~"),
        "config_home": lambda: os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config"),
        "exists": lambda p: bool(p) and os.path.isdir(p),
        "read_text": read_text,
        "list_dir": list_dir,
    }


def _ini_local_paths(text):
    """Pulls every localPath=... value out of a Nextcloud/ownCloud client .cfg file.

    The files are Qt INI files with lines like `0\\Folders\\1\\localPath=/home/pat/Nextcloud/`.
    Several lines mean several synced folders (or accounts); all are returned.
    """
    return [m.group(1).strip() for m in re.finditer(r"(?m)^[^=\n]*localPath=(.+)$", text or "")]


def _onedrive_sync_dir(text, home):
    """Reads sync_dir from the abraunegg OneDrive client's config (default ~/OneDrive).

    The line looks like:  sync_dir = "~/OneDrive"   (commented out with # when it is the default).
    """
    m = re.search(r'(?m)^\s*sync_dir\s*=\s*"([^"]+)"', text or "")
    value = m.group(1) if m else "~/OneDrive"
    if value.startswith("~"):
        value = home + value[1:]
    return value


def get_cloud_folders(probe=None):
    """Returns the cloud-sync folders found on this PC, as a list of (name, path) tuples.

    Returns only folders that actually exist. Each provider is checked inside its own
    try/except: a malformed Dropbox file must not hide the Nextcloud folder the church actually
    uses. A folder reported by several sources is listed once, under the first, most specific
    name found.
    """
    p = get_default_probe()
    p.update(probe or {})
    home = p["home"]()
    cfg = p["config_home"]()
    found = []
    seen = set()

    def add(name, path):
        if not path:
            return
        key = os.path.normpath(path)
        if key in seen or not p["exists"](path):
            return
        seen.add(key)
        found.append((name, key))

    # --- Dropbox: ~/.dropbox/info.json names the real folder(s); ~/Dropbox is the default.
    try:
        text = p["read_text"](os.path.join(home, ".dropbox", "info.json"))
        if text:
            info = json.loads(text)
            add("Dropbox", (info.get("personal") or {}).get("path"))
            add("Dropbox (Business)", (info.get("business") or {}).get("path"))
        add("Dropbox", os.path.join(home, "Dropbox"))
    except Exception as e:
        write_log("Dropbox detection failed: {}".format(e), "Warn")

    # --- Nextcloud and ownCloud desktop clients: folders listed in their .cfg files.
    for name, folder, cfg_name in (("Nextcloud", "Nextcloud", "nextcloud.cfg"), ("ownCloud", "ownCloud", "owncloud.cfg")):
        try:
            for path in _ini_local_paths(p["read_text"](os.path.join(cfg, folder, cfg_name))):
                add(name, path)
            add(name, os.path.join(home, folder))
        except Exception as e:
            write_log("{} detection failed: {}".format(name, e), "Warn")

    # --- OneDrive via the community "onedrive" client (abraunegg).
    try:
        add("OneDrive", _onedrive_sync_dir(p["read_text"](os.path.join(cfg, "onedrive", "config")), home))
    except Exception as e:
        write_log("OneDrive detection failed: {}".format(e), "Warn")

    # --- Insync (Google Drive / OneDrive): ~/Insync/<account>/<Google Drive|OneDrive>.
    try:
        base = os.path.join(home, "Insync")
        for account in p["list_dir"](base):
            for service in p["list_dir"](os.path.join(base, account)):
                if service in ("Google Drive", "My Drive", "OneDrive"):
                    add("{} ({})".format(service, account), os.path.join(base, account, service))
    except Exception as e:
        write_log("Insync detection failed: {}".format(e), "Warn")

    # --- Plain folders in the home directory used by other clients.
    for name, folder in (("Google Drive", "Google Drive"), ("Google Drive", "GoogleDrive"),
                         ("pCloud", "pCloudDrive"), ("MEGA", "MEGA"), ("MEGA", "MEGAsync"),
                         ("Synology Drive", "SynologyDrive"), ("Box", "Box")):
        try:
            add(name, os.path.join(home, folder))
        except Exception as e:
            write_log("{} detection failed: {}".format(name, e), "Warn")

    return found
