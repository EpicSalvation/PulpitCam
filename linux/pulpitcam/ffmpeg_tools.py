"""ffmpeg_tools.py -- finds ffmpeg and ffprobe on this PC (port of the finding half of src/Ffmpeg.psm1).

WHY IT EXISTS: ffmpeg is the program that actually records the camera; ffprobe (which ships
with it) reports what is inside the stream. The app checks for them at every start, and the
setup wizard needs to know whether to show "ffmpeg is missing" help.

WHY THERE IS NO DOWNLOAD BUTTON ON LINUX: on Windows nobody has ffmpeg, so the app downloads
a pinned, checksum-verified build. Every Linux distribution already packages ffmpeg, signed
by the distribution and kept up to date with security fixes, so the safest and simplest
path is one package-manager command, which the wizard shows (install_hint()). A tech person
who needs a specific build can still pick any ffmpeg with "Choose ffmpeg...".
"""

import os
import re
import shutil

from .proc import run_tool

# ffmpeg 4.0 (2018) is the oldest version this app has been reasoned about: segment muxer
# options, -progress with out_time_us/out_time_ms and image2 -update all exist there. Unlike
# the Windows build, the Linux recorder does not use -stats_period (added in 4.4), so the
# ffmpeg 4.2 shipped by Ubuntu 20.04 works.
MIN_VERSION = (4, 0)


def find_ffmpeg(app_dir, saved_path=""):
    """Returns the full path of the ffmpeg to use, or None if there is none.

    Order: (1) a path the tech person chose in setup, if it still exists and is executable;
    (2) <app folder>/ffmpeg/ffmpeg, for someone who unpacked a static build next to the app;
    (3) ffmpeg on the PATH (the distribution package). A saved path that has gone away falls
    back to the normal search instead of breaking the app.
    """
    for candidate in (saved_path, os.path.join(app_dir, "ffmpeg", "ffmpeg")):
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return shutil.which("ffmpeg")


def get_ffprobe_path(ffmpeg_path):
    """Returns the ffprobe that belongs with a given ffmpeg.

    Prefer the one in the same folder (a static build unpacked together, or /usr/bin for a
    package, where both always live side by side). If there is none there -- some systems
    put them in different folders -- fall back to the ffprobe on the PATH.
    """
    folder, leaf = os.path.split(ffmpeg_path)
    sibling = os.path.join(folder, re.sub(r"^ffmpeg", "ffprobe", leaf))
    if os.path.isfile(sibling):
        return sibling
    return shutil.which("ffprobe") or sibling


def get_ffmpeg_version(ffmpeg_path):
    """Returns (major, minor) from `ffmpeg -version`, or None if it cannot be read.

    Distribution builds print versions like "ffmpeg version 6.1.1-3ubuntu5" or
    "ffmpeg version n7.0.2"; git builds print "N-112345-g...", which carry no number and
    therefore return None. None means "unknown", which callers treat as "probably fine".
    """
    r = run_tool(ffmpeg_path, ["-hide_banner", "-version"], timeout_sec=10)
    m = re.search(r"ffmpeg version n?(\d+)\.(\d+)", r.stdout)
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)))


def is_version_too_old(version):
    return version is not None and tuple(version) < MIN_VERSION


def read_os_release(path="/etc/os-release"):
    """Returns /etc/os-release as a dict ({} if missing). It names the distribution family."""
    info = {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            for line in f:
                if "=" in line:
                    key, _, value = line.strip().partition("=")
                    info[key] = value.strip().strip('"')
    except OSError:
        pass
    return info


def install_hint(os_release=None):
    """Returns the exact command a tech person should run to install ffmpeg on this distribution.

    ID_LIKE lists the families a distribution is based on (Linux Mint and Pop!_OS say
    "ubuntu debian"), so checking it as well as ID covers derivatives without listing them all.
    Fedora's own repositories ship a reduced "ffmpeg-free" build, which still records H.264
    and H.265 by stream copy (no decoder licence is needed to copy), but the single still
    picture of the camera check needs a decoder, which the RPM Fusion "ffmpeg" package has.
    """
    info = read_os_release() if os_release is None else os_release
    family = " ".join([info.get("ID", ""), info.get("ID_LIKE", "")]).lower().split()
    if any(f in family for f in ("debian", "ubuntu")):
        return "sudo apt install ffmpeg"
    if any(f in family for f in ("fedora", "rhel", "centos")):
        return "sudo dnf install ffmpeg   (from RPM Fusion; see the README)"
    if "arch" in family:
        return "sudo pacman -S ffmpeg"
    if any(f in family for f in ("suse", "opensuse")):
        return "sudo zypper install ffmpeg"
    return "Install the 'ffmpeg' package with your distribution's software manager."
