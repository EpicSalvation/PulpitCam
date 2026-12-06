# Windows checklist

The automatic tests run on Linux and cannot exercise the window, Windows PowerShell 5.1, DPAPI,
keep-awake, real cloud-folder detection or OneDrive. Run this list **once on a real Windows 10/11
PC with a VM33 camera** before relying on PulpitCam, and again after any change to `Gui.psm1`,
`Windows.psm1`, `Settings.psm1` or `CloudFolders.psm1`.

Use `PulpitCam.cmd` for everything below (that runs **Windows PowerShell 5.1**, not PowerShell 7).
Tick each line; note what you saw if it fails. Logs: `%LOCALAPPDATA%\PulpitCam\logs`.

## Setup
- [ ] First run with **no ffmpeg**: wizard step 1 shows only the *Set up ffmpeg* and *I already have ffmpeg.exe* buttons. (Requires the pin in `src\FfmpegPin.psd1` to be filled in.) The download completes, the bar/percent moves, the window does not freeze, ffmpeg is found afterwards.
- [ ] With a bad checksum in the pin, the download is refused with a plain message.
- [ ] Wrong camera IP: *Check camera* fails with a readable message and (on the main window) the address box appears; correcting it and clicking the same big button works.
- [ ] A camera password containing `@ : / # %` still connects (and is stored encrypted: open `settings.json`, the password is not readable).
- [ ] Every cloud provider installed on the test PC (OneDrive personal/business, Dropbox, Google Drive, iCloud, Box) appears in step 3. *Choose a folder...* works. A folder name with spaces and accents (for example `OneDrive - Primera Iglesia`) works.
- [ ] Finish creates the `Sermons` folder; reopening the wizard keeps the settings.

## Advanced camera settings (port and path)
- [ ] Setup wizard, camera step: port and path are hidden. **Advanced settings...** shows them (VM33 defaults 554 and /live/mainstream) and clicking again hides them; the check result text moves out of the way and back.
- [ ] Type `abc` as the port and click *Check camera*: the Advanced boxes show and a message asks for a port from 1 to 65535. Next with a bad port stays on the camera step.
- [ ] Type a path without a leading slash (e.g. `live/mainstream`): it is corrected to `/live/mainstream`. The summary page shows the port and path.
- [ ] Main window, wrong IP: the address box appears with an **Advanced...** button; it shows/hides Port and Path, and a corrected check saves them.

## Check camera
- [ ] A still frame appears, and the line under it shows codec, resolution and "with sound". Cover the microphone / use a camera with audio off: it says no sound.
- [ ] Camera switched off: the check fails with the "cannot reach the camera" style message within about 20 seconds.

## Recording
- [ ] **Split test:** set splitting to 1 minute (edit `SplitMinutes` in `settings.json` or use Setup), record 2 minutes, stop. Files `..._part01.mkv`, `..._part02.mkv`... all play in VLC, and arrive in the OneDrive `Sermons` folder with **no partial uploads** (no `.partial` files visible, OneDrive never shows an error).
- [ ] While recording, CPU use in Task Manager stays low (a few percent on the target PC).
- [ ] Unplug/disable the camera's Wi-Fi mid-recording: status changes to reconnecting, after ~30 s the **red banner and sound** appear. Restore Wi-Fi: recording resumes in a new numbered part and the banner clears.
- [ ] Pull the camera battery/power, wait for the red banner, then press **Stop recording**: Stop returns within about 15 seconds and the earlier parts are in the save folder.
- [ ] Close the window while recording: it asks, then stops cleanly; the last file plays. (Note how much of the final seconds is lost if you instead end `ffmpeg.exe` in Task Manager: MKV buffers a cluster in memory.)
- [ ] Close the laptop lid / leave the PC idle 20+ minutes with the power plan set to sleep: recording continues (keep-awake works).
- [ ] The window stays usable during a part boundary while a large part is copied to OneDrive; note any pause longer than a few seconds.
- [ ] Take the save folder away (sign out of OneDrive or disconnect the drive) and start recording: a warning appears, recording still starts, and files are moved once the folder is back (or offered at next start).
- [ ] After a crash (end `powershell.exe` in Task Manager mid-recording), the next start offers to move the leftover files; saying Yes moves them and nothing is lost.

## Other
- [ ] A second launch while it is open shows "PulpitCam is already open".
- [ ] Double-clicking `PulpitCam.cmd` shows no black console window.
- [ ] Fill the test PC's disk to under about 4 GB free: a low-disk warning appears; under about 1 GB the recording stops cleanly with "Disk full - recording stopped".
- [ ] Run the automatic tests on this PC too: `powershell.exe -File tests\Run-Tests.ps1` (and with Pester 5 installed if possible) and confirm they pass. The tests that need ffmpeg are skipped if ffmpeg is not on the PATH.
