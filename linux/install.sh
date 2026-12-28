#!/bin/sh
# install.sh -- adds PulpitCam to the applications menu and the desktop (Linux counterpart of
# the Windows "Send to > Desktop (create shortcut)" step). Run it once, as the user who will
# record, from wherever you put the PulpitCam folder:   ./install.sh
#
# WHY A SCRIPT: Linux desktops start programs from ".desktop" launcher files. Writing one by
# hand means getting absolute paths and a few desktop-specific details right; this does it.
#
# WHAT IT DOES NOT DO: it installs nothing system-wide and never uses sudo. It only CHECKS for
# the two system packages PulpitCam needs (Tkinter and ffmpeg) and prints the command to
# install any that are missing, because installing packages is the tech person's decision.
#
# Re-running it is safe: it simply rewrites the launcher (for example after moving the folder).
# To uninstall, delete ~/.local/share/applications/pulpitcam.desktop and the desktop icon.

set -eu

# The folder this script is in, as an absolute path, so the launcher works from anywhere.
APP_DIR=$(cd "$(dirname "$0")" && pwd)

# --- 1. Find a python3 that has Tkinter -------------------------------------------------------
# Some systems have several Pythons (a distribution one in /usr/bin and a newer one in
# /usr/local/bin that was built without Tk). The launcher must name one that can open a window,
# so try the plain names first and then the distribution's own path.
# Versioned names (python3.12, python3.11...) come last, newest first, for systems where plain
# "python3" is a build without Tk but the distribution's own versioned Python has it.
PYTHON=""
for candidate in python3 /usr/bin/python3 $(ls -1 /usr/bin/python3.[0-9]* 2>/dev/null | grep -E 'python3\.[0-9]+$' | sort -t. -k2 -n -r); do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c "import tkinter" >/dev/null 2>&1; then
        PYTHON=$(command -v "$candidate")
        break
    fi
done

missing=0
if [ -z "$PYTHON" ]; then
    echo "MISSING: Python's Tkinter. Install it with one of:"
    echo "    Ubuntu/Debian/Mint:  sudo apt install python3-tk"
    echo "    Fedora:              sudo dnf install python3-tkinter"
    echo "    Arch:                sudo pacman -S tk"
    echo "    openSUSE:            sudo zypper install python3-tk"
    missing=1
    PYTHON=$(command -v python3 || echo /usr/bin/python3)
fi

# --- 2. Check for ffmpeg (the setup wizard also explains this, so it is only a heads-up) ------
if ! command -v ffmpeg >/dev/null 2>&1 && [ ! -x "$APP_DIR/ffmpeg/ffmpeg" ]; then
    echo "MISSING: ffmpeg. Install it with one of:"
    echo "    Ubuntu/Debian/Mint:  sudo apt install ffmpeg"
    echo "    Fedora:              enable RPM Fusion, then: sudo dnf install ffmpeg"
    echo "    Arch:                sudo pacman -S ffmpeg"
    echo "    openSUSE:            sudo zypper install ffmpeg"
    missing=1
fi

# --- 3. Write the launcher --------------------------------------------------------------------
# Exec quotes both paths so a folder like "/home/pat/Church Tools/PulpitCam" works.
# Terminal=false: no terminal window; errors are shown as dialogs and written to the log.
APPS="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
mkdir -p "$APPS"
LAUNCHER="$APPS/pulpitcam.desktop"
cat > "$LAUNCHER" <<EOF
[Desktop Entry]
Type=Application
Version=1.0
Name=PulpitCam
GenericName=Sermon recorder
Comment=Record the sermon camera with one click
Exec="$PYTHON" "$APP_DIR/pulpitcam.py"
Path=$APP_DIR
Icon=camera-video
Terminal=false
Categories=AudioVideo;Video;Recorder;
StartupNotify=true
EOF
chmod +x "$LAUNCHER"
echo "Added PulpitCam to the applications menu."

# --- 4. Put a copy on the desktop, if there is one ---------------------------------------------
# xdg-user-dir knows translated desktop folder names ("Bureau", "Escritorio"...).
DESKTOP=$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")
if [ -d "$DESKTOP" ] && [ "$DESKTOP" != "$HOME" ]; then
    cp "$LAUNCHER" "$DESKTOP/pulpitcam.desktop"
    chmod +x "$DESKTOP/pulpitcam.desktop"
    # GNOME (and Ubuntu's desktop icons) refuse to run a desktop launcher until it is marked
    # trusted; without this the volunteer sees "Untrusted application launcher". Other desktops
    # ignore this attribute, and a failure here is harmless (right-click > Allow Launching).
    gio set "$DESKTOP/pulpitcam.desktop" metadata::trusted true 2>/dev/null || true
    echo "Added a PulpitCam icon to the desktop ($DESKTOP)."
    echo "If the icon says 'untrusted', right-click it and choose 'Allow Launching'."
fi

if [ "$missing" -ne 0 ]; then
    echo
    echo "Install the missing package(s) above, then double-click PulpitCam."
else
    echo
    echo "Done. Double-click PulpitCam to start the setup wizard."
fi
