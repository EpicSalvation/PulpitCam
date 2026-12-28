# PulpitCam

One-click sermon recording for a small church. PulpitCam records the video stream of a
NearStream VM33 camera to files, and puts them in a cloud folder (OneDrive, Dropbox, ...) so they
upload by themselves. It is meant to run on cheap, old PCs: it copies the camera's video as-is
(no re-encoding), so it uses almost no CPU.

**Volunteers:** open PulpitCam, click **Check camera**, click **Start recording**, click
**Stop recording** when the service is over. That is all.

**This document is for the person who sets it up (once).**

> **Linux:** there is a Linux version in the [`linux/`](linux/README.md) folder. It works the same way;
> its README covers installing and the few differences. The sections below on the camera and on
> how recordings are protected apply to both versions.

## Camera compatibility

PulpitCam is designed and tested with the **NearStream VM33**. In principle it works with **any
camera that provides an RTSP stream**, but other cameras are **not tested and not guaranteed to
work without modification**.

If you try another camera:

- PulpitCam builds the address `rtsp://[user:password@]<camera IP>:<port><path>`. The defaults
  (port `554`, path `/live/mainstream`) are the VM33's. Other cameras use other paths, so look
  up your camera's RTSP URL in its manual.
- The port and path are under **Advanced settings...** on the camera step of the setup wizard
  (and under **Advanced...** next to the address box when a camera check fails). They are
  hidden until you click, so volunteers never see them. Change them, then use **Check camera**.
- The video is copied as-is (no re-encoding), so the camera must send a video format that can be
  stored in the output file as it is. Cameras with unusual codecs or audio may need changes to
  the ffmpeg arguments in `src\Recorder.psm1`.
- Please report what you find by opening an issue.

## Requirements

- Windows 10 or 11 (the built-in Windows PowerShell 5.1 is enough; nothing to install).
  For Linux, see [`linux/README.md`](linux/README.md).
- The camera on the same network as the PC, with RTSP turned on (see below).
- Internet access during setup, to download ffmpeg (the free video tool PulpitCam uses).

## Install

1. Copy this whole folder somewhere that is writable for normal users, for example
   `C:\PulpitCam`. Do not put it in `Program Files`: ffmpeg is downloaded into this folder.
2. Right-click `PulpitCam.cmd` > **Send to > Desktop (create shortcut)**. Rename the shortcut.
3. Double-click it. The setup wizard opens the first time.

## Before you run setup: the camera

1. In the NearStream app, turn on the camera's **RTSP** stream.
2. Give the camera a fixed address: in the church router, **reserve** (DHCP reservation) an IP
   for the camera. If the address changes, PulpitCam will say it cannot find the camera and ask
   you for the new one.
3. Note the camera's IP address. If you set a camera username/password, have it ready.

## First-run setup (5 steps)

1. **ffmpeg**: if it is not found, click *Set up ffmpeg*; it is downloaded and checked
   automatically. (Or point to an `ffmpeg.exe` you already have.)
2. **Camera**: type the IP, add a login if the camera has one, click *Check camera*.
3. **Save location**: PulpitCam lists the cloud folders it finds (OneDrive, Dropbox, Google Drive,
   iCloud, Box) or lets you choose any folder. Recordings go in a `Sermons` subfolder.
4. **Splitting**: whether to cut long recordings into 15/30/60-minute files (30 is recommended).
5. **Finish**.

Settings can be changed later with the **Setup...** button.

## How it protects the recording

- It records to a local folder first, then moves each finished part to the save folder, so the
  cloud sync client never sees half-written files. Nothing is ever deleted.
- If the camera drops out, PulpitCam keeps trying to reconnect every few seconds and carries on
  in a new numbered file. After about 30 seconds without a camera it shows a red banner and
  plays a sound.
- It stops the PC from going to sleep while recording, warns when disk space is low, and stops
  cleanly (keeping everything) if the disk is almost full.
- Closing the window or pressing Stop always asks first, then finishes the file properly.

## Where things are

| What | Where |
|---|---|
| Settings | `%LOCALAPPDATA%\PulpitCam\settings.json` (the camera password is stored encrypted for that Windows user) |
| Logs (kept 30 days) | `%LOCALAPPDATA%\PulpitCam\logs` |
| Files waiting to be moved | `%LOCALAPPDATA%\PulpitCam\staging` (PulpitCam offers to move leftovers at startup) |
| ffmpeg | the `ffmpeg` folder inside the PulpitCam folder |

## For the maintainer / sharing with other churches

- `src\FfmpegPin.psd1` holds the ffmpeg download address and its SHA-256 checksum. **It must be
  filled in before the one-click ffmpeg download works** (instructions are in the file). Until
  then, setup offers *I already have ffmpeg.exe* instead. The pinned build must be ffmpeg 4.4 or
  newer.
- Tests: `pwsh -File tests\Run-Tests.ps1` (uses Pester 5 when installed). The window and the
  Windows-specific parts cannot be tested automatically; use `docs\windows-checklist.md`.
- Design and plan: `docs\superpowers\specs` and `docs\superpowers\plans`.

## License

[MIT](LICENSE)
