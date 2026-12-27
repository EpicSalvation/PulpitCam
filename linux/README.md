# PulpitCam for Linux

The Linux version of PulpitCam: one-click sermon recording from a NearStream VM33 (or other
RTSP) camera into a cloud-synced folder. It works the same way as the Windows version and looks
much the same. It is a separate program, written in Python with the Tkinter toolkit, because
the Windows version depends on Windows Forms and other Windows-only parts.

**Volunteers:** open PulpitCam, click **Check camera**, click **Start recording**, click
**Stop recording** when the service is over. That is all.

**This document is for the person who sets it up (once).** For anything not covered here
(camera preparation, how recordings are protected), the [main README](../README.md) applies
to both versions.

## Requirements

- A desktop Linux with systemd: Ubuntu 20.04 or newer, Linux Mint 20+, Debian 11+,
  Fedora 36+, Pop!_OS, Arch, openSUSE. Python 3.8 or newer (preinstalled on all of these).
- Two packages from the distribution:

  | Distribution | Command |
  |---|---|
  | Ubuntu, Mint, Debian, Pop!_OS | `sudo apt install python3-tk ffmpeg` |
  | Fedora | `sudo dnf install python3-tkinter`, then enable [RPM Fusion](https://rpmfusion.org/Configuration) and `sudo dnf install ffmpeg` |
  | Arch, Manjaro | `sudo pacman -S tk ffmpeg` |
  | openSUSE | `sudo zypper install python3-tk ffmpeg` (ffmpeg from Packman) |

  On Fedora, the full `ffmpeg` from RPM Fusion is recommended over Fedora's own `ffmpeg-free`.
  Recording would work with either, because recording only copies the video. The camera
  check, though, decodes one picture, and `ffmpeg-free` cannot decode H.264/H.265.
- The camera on the same network as the PC, with RTSP turned on.

Nothing is installed system-wide by PulpitCam itself, and it never needs `sudo`.

## Install

1. Copy the whole PulpitCam folder somewhere in your home folder, for example `~/PulpitCam`.
2. In a terminal, run: `~/PulpitCam/linux/install.sh`
   It checks for the two packages above (and says what to install if they are missing), and adds
   PulpitCam to the applications menu and to the desktop.
3. Double-click **PulpitCam** on the desktop. On GNOME/Ubuntu, if the icon says "untrusted",
   right-click it and choose **Allow Launching** (once).

You can also start it from a terminal with `python3 ~/PulpitCam/linux/pulpitcam.py`.

## First-run setup (5 steps)

1. **ffmpeg**: if it is missing, the wizard shows the exact install command for your
   distribution. Run it, then click **Check again**. (Or click **Choose ffmpeg program...**
   to use a specific build.)
2. **Camera**: type the IP, add a login if the camera has one, click **Check camera**.
   The stream port and path are under **Advanced settings...** for cameras other than the VM33.
3. **Save location**: PulpitCam lists the sync folders it finds (see below) and lets you
   choose any folder. Recordings go into a `Sermons` subfolder.
4. **Splitting**: whether to cut long recordings into 15/30/60-minute files (30 is recommended).
5. **Finish**.

Settings can be changed later with the **Setup...** button.

### Cloud folders on Linux

Microsoft and Google publish no official Linux sync apps, so the folders offered are those of the
clients people actually use on Linux:

| Service | Detected at |
|---|---|
| Dropbox | `~/.dropbox/info.json`, `~/Dropbox` |
| Nextcloud / ownCloud | folders listed in the desktop client's config, `~/Nextcloud`, `~/ownCloud` |
| OneDrive | the community [`onedrive`](https://github.com/abraunegg/onedrive) client's `sync_dir` (default `~/OneDrive`) |
| Google Drive / OneDrive via Insync | `~/Insync/<account>/Google Drive` |
| Google Drive (rclone, google-drive-ocamlfuse...) | `~/Google Drive`, `~/GoogleDrive` |
| pCloud, MEGA, Synology Drive, Box | `~/pCloudDrive`, `~/MEGA`, `~/SynologyDrive`, `~/Box` |

GNOME's built-in Google Drive (in the Files sidebar) is deliberately **not** offered: it is a
network view, not a synced folder, and copying gigabyte files into it is slow and unreliable.
Use a real sync client, or choose **This PC only** and copy the files yourself.

## Where things are

| What | Where |
|---|---|
| Settings | `~/.config/pulpitcam/settings.json` |
| Camera password | `~/.config/pulpitcam/camera-password` (see below) |
| Logs (kept 30 days) | `~/.local/share/pulpitcam/logs` |
| Files waiting to be moved | `~/.local/share/pulpitcam/staging` (PulpitCam offers to move leftovers at startup) |

## Differences from the Windows version

Behaviour is the same; these are the deliberate differences, and why:

- **No ffmpeg download button.** Every distribution packages ffmpeg, signed by the distribution
  and kept up to date with security fixes, so the wizard shows the one install command instead
  of downloading a build. ffmpeg 4.0 or newer works, so the ffmpeg 4.2 in Ubuntu 20.04 is fine.
  The Windows build needs 4.4 or newer.
- **The camera password is stored in its own file, readable only by your Linux user** (mode
  0600), not encrypted. Windows uses DPAPI; the Linux equivalent (the desktop keyring) shows an
  "unlock your keyring" password prompt on PCs that log in automatically, which is common for
  church PCs and would appear in front of volunteers. The file protects against other accounts
  on the PC, which is also what DPAPI protects against, but anyone logged in as this user (or
  root, or with the disk in hand) can read it. Use a camera password that is not used anywhere
  else.
- **Keep-awake uses `systemd-inhibit`** to block suspend (and the laptop lid switch, where the
  system allows it) while recording. The screen may still turn off; recording does not need it.
- **Moving finished files is instant** when the save folder is on the same disk as your home
  folder (the usual case): the file is hard-linked into place rather than copied.
- **If PulpitCam itself crashes or is killed, ffmpeg stops too** and finishes its file, instead of
  recording unsupervised until the disk is full. (Rarely the file's index is not written; MKV
  files still play without it, missing at most the last second.)
- **Logging out or shutting down while recording** stops the recording cleanly and keeps it.
- The camera check runs in the background, so the window stays responsive while it waits.

## Camera compatibility

Same as Windows: designed and tested with the NearStream VM33; any RTSP camera should work, but
other cameras are not tested. Port and path are under **Advanced settings...**. The ffmpeg
recording arguments are in `pulpitcam/recorder.py` (`new_ffmpeg_arguments`).

## For the maintainer

- Code layout: `pulpitcam.py` is the entry point; `pulpitcam/` holds one module per Windows
  `.psm1` (the mapping is in `pulpitcam/__init__.py`). Decisions live in modules without window
  code; `gui.py` only draws.
- Tests: `python3 -m unittest discover -s linux/tests` (from the repository root). They use only
  the standard library. The recording tests need `ffmpeg` and are skipped without it; on the PC
  that will record, run them with ffmpeg installed. `test_style.py` checks Python 3.8 syntax and
  that every module and public function is documented.
- The window, real cameras, keep-awake, sync clients and desktop launchers cannot be tested
  automatically; use [`docs/linux-checklist.md`](../docs/linux-checklist.md).
