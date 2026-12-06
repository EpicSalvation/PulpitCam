# PulpitCam – Design

*Working name, easy to change. Status: approved by Troy on 2026-12-01. Exported from the design doc; if the two ever differ, this file is the one the build follows. Where section 7.1's file list differs from the plan's File Structure, the plan wins.*

## 1. Intent and why

A tiny Windows app that lets a non-technical volunteer record a sermon from a NearStream VM33 camera's RTSP feed: **click once to start, click again to stop**. Recordings land in the church's cloud-synced folder (OneDrive in Troy's case) so they upload on their own and can be processed later at home. Troy will share it with other churches, so it must work for people who have never seen a command line.

**Who uses it:** (a) a tech person who sets it up once; (b) volunteers who only press Start and Stop.

## 2. Goals

- One big Start/Stop button. Everything else stays out of the way.
- Guided first-run setup for the tech person: ffmpeg, camera, save location, splitting.
- Very light on CPU: no re-encoding, no live preview. Target hardware is an old laptop or mini PC, at best a Ryzen 5 3500U class machine.
- Detect common cloud-sync folders at their default locations and offer them. Always allow "choose a folder".
- Optional splitting of long recordings into numbered files.
- Essentially bulletproof: it recovers from a Wi-Fi drop, never silently stops recording, and never deletes a recording.
- Heavily commented code. Every section says why it exists and how it works, and every workaround says what problem it solves.

## 3. Non-goals (version 1)

- Scheduled or automatic recording (the headless recorder makes it possible later).
- Live preview, editing, transcoding, uploading by the app itself.
- Cameras other than the VM33 (a custom RTSP address will still work).
- Mac or Linux.

## 4. Anti-goals (a failure even if it technically works)

- A recording that ends without the volunteer knowing.
- An accidental Stop ending a sermon.
- Needing admin rights, a system-wide install, or typing commands.
- Any recording lost or deleted by the app.

## 5. Constraints and facts

- **Windows PowerShell 5.1** (ships with Windows 10/11). No PowerShell 7 or other install required, so no 7-only syntax (`?:`, `??`, `&&`).
- Camera RTSP address, per NearStream: `rtsp://<camera Wi-Fi IP>:554/live/mainstream`. Codec is H.264 or H.265. The camera is wireless and battery-powered, so the connection can drop and its IP can change.
- Recording uses ffmpeg stream copy (`-c copy`).
- Volunteers can't run a `.ps1` by double-click, and execution policy often blocks it, so a launcher shortcut is required.

## 6. Approaches considered

1. **One script mixing form and recording logic.** Simplest, but hard to test and impossible to run without a screen.
2. **Headless recorder module plus a thin form (chosen).** The recorder takes camera, folder and split length, and handles start, stop, retry and file moves. The form only calls it. It can be tested without clicking and reused later for scheduled recording.
3. **Python with tkinter.** Just as light, but Windows process handling is no easier, and Troy asked about PowerShell.

**Choice:** option 2. It matters especially because the build environment may be Linux. The recorder can be tested there. The form can't, so it must stay thin.

## 7. Design

### 7.1 Layout

- `PulpitCam.ps1` – entry point, loads the modules, single-instance guard.
- `Recorder.psm1` – headless logic, no GUI code.
- `CloudFolders.psm1` – detects sync folders.
- `Setup.psm1` – ffmpeg check and install.
- `PulpitCam.cmd` – launcher the shortcut points to. It runs PowerShell hidden, with `-ExecutionPolicy Bypass` for this script only.
- Settings at `%APPDATA%\PulpitCam\settings.json`, logs at `%APPDATA%\PulpitCam\logs\` (simple rotation).

### 7.2 Screens

**Main screen:** one big button that does three jobs in turn. It starts as "Check camera" (blue). When the camera passes the check it becomes "Start recording" (green). While recording it is "Stop recording" (red). The camera address is remembered from last time, so a typical Sunday is: open the app, click Check camera, click Start recording. The screen also shows elapsed time, current file, and a status line ("Recording", "Connection lost, reconnecting…", "Moving files to OneDrive…"). Stop asks "Stop recording?" first. A small Settings link is the only other control.

**First run / Settings (guided steps):**

1. ffmpeg check. If missing, only a "Set up ffmpeg" button shows (see 7.5). Recording stays disabled until it's present.
2. Camera. Enter the camera IP and press "Check camera", the same check the main screen uses (see 7.2a). Clear plain-language errors. Optional username and password, stored with Windows DPAPI.
3. Where to save. A list of detected cloud folders plus "Choose a folder…".
4. Split recordings: Don't split / every 15 / 30 / 60 minutes.
5. Done, then the main screen.

**7.2a The Check camera step (main button and setup both use it):**

1. Uses the remembered address from the settings file, so there is nothing to type on a normal Sunday.
2. Opens the stream for a few seconds and grabs one still frame (`-frames:v 1`). The frame is shown in the window so the volunteer can see it is the right camera and the framing is right.
3. Reports what it found: video codec and resolution, and whether an audio track is present.
4. On success, the button turns green and becomes "Start recording". The address is saved.
5. On failure, the window shows a plain message with the likely fixes: make sure the RTSP stream is enabled in the NearStream app, and confirm the camera's IP address. An address box appears right there so it can be corrected and checked again without opening Settings.

The check stops before recording starts, so a bad address never produces an empty file.

### 7.3 Recording

- ffmpeg: RTSP over TCP, `-map 0`, `-c copy`, segment muxer to **MKV** (survives crashes and cuts, unlike MP4). "Don't split" uses the same muxer with a very long segment time, so there is one code path.
- Names like `2026-12-01_0930_part01.mkv`, kept short because of Windows and OneDrive path limits.
- **Clean stop:** send `q` to ffmpeg's stdin so files finalize, then kill after about 10 seconds as a last resort.
- **Drop recovery:** if ffmpeg exits while the user hasn't pressed Stop, wait a few seconds and relaunch into a new part file. The gap is lost, so show it in the UI and log it. If the camera is switched off or its battery dies, the same path applies: the watchdog catches the hung stream within about 15 seconds, that part file is closed (an MKV cut off this way still plays), and the app keeps retrying every few seconds. After about 30 seconds without a camera it shows a red "CAMERA LOST - NOT RECORDING" banner and plays a warning sound, and it resumes into a new part file if the camera comes back. Stop still works in this state, and everything recorded so far is moved to the chosen folder. A **watchdog** also restarts ffmpeg if the file stops growing for about 15 seconds, because a hung stream doesn't always exit. The watchdog avoids relying on ffmpeg's RTSP timeout flag, whose name changed between versions.
- Keep Windows awake while recording (`SetThreadExecutionState`) so a laptop doesn't sleep mid-sermon.
- Check free disk space about once a minute: warn when low, stop cleanly before the disk fills.
- Closing the window while recording asks first and stops cleanly.
- Single-instance guard (named mutex) so two copies don't fight over the camera and folder.

### 7.4 Cloud folders and the upload flow

**Important design call: don't record directly into the synced folder.** OneDrive and similar tools would try to upload a file that is still growing, which wastes bandwidth and causes lock conflicts. Instead:

1. Record into a local staging folder (`%LOCALAPPDATA%\PulpitCam\staging`).
2. When a segment is finished (the next one has begun, or recording stopped), **move** it to the chosen folder, with retries if the file is briefly locked.
3. If a move fails, the file stays in staging and is retried later, never deleted. On the next launch, leftover staging files are offered for moving.

Detection (default locations only, verify each on a real Windows machine at build time):

- OneDrive: `%OneDrive%`, `%OneDriveConsumer%`, `%OneDriveCommercial%`, plus the registry accounts under `HKCU\Software\Microsoft\OneDrive\Accounts` for multiple business accounts.
- Dropbox: `info.json` under `%LOCALAPPDATA%\Dropbox` or `%APPDATA%\Dropbox`.
- Google Drive: the virtual drive letter labelled Google Drive (`My Drive`), or a legacy profile folder.
- iCloud Drive: `%USERPROFILE%\iCloudDrive`.
- Box: `%USERPROFILE%\Box`.
- Always also: "Choose a folder…" and a local default `Videos\Sermons`.

A subfolder (default `Sermons`) is created inside the chosen folder.

### 7.5 ffmpeg check and install

- On startup, look for `ffmpeg.exe` in the app's own folder (`%LOCALAPPDATA%\PulpitCam\ffmpeg`), then on PATH. Found means no setup button.
- If missing, download a **pinned** Windows build of ffmpeg and verify its **SHA-256** against a hash stored in the script. Unzip into the app folder. No admin, nothing system-wide.
- The builder must enable TLS 1.2 explicitly (needed on 5.1) and avoid slow `Invoke-WebRequest` progress rendering, using a streamed download with a simple progress bar.
- Honest limits: a pinned hash proves the file is the one we expected, not that the source is trustworthy, and the script must be updated when the pinned version changes. Fallback: "I already have ffmpeg, let me pick it". Bundling `ffmpeg.exe` with the script is the more bulletproof alternative (works offline) at about 80 MB extra.

### 7.6 Errors

Every failure gets a plain sentence plus one thing to try ("Can't reach the camera. Is it on and on the same Wi-Fi? Its address may have changed."). Technical detail goes to the log. Setup recommends reserving the camera's IP in the router so the address stops changing.

## 8. Testing

- **Linux sandbox (pwsh 7):** the recorder against a synthetic source, covering start and stop, splitting, kill-and-reconnect, file moves, low disk, and staging recovery.
- **Cannot be tested off Windows:** the WinForms screens, cloud detection, DPAPI, keep-awake, and Windows PowerShell 5.1 behavior (pwsh 7 passing doesn't prove 5.1). The deliverable includes a short Windows checklist Troy runs by hand, and the form stays thin so little can break there.

## 9. Calls I made (please check)

- Name **PulpitCam** is a placeholder.
- Default split is **every 30 minutes** (earlier uploads, less lost on a failure). Easy to change.
- Move finished files out of staging rather than keeping a local copy, to save disk on cheap hardware.
- Pinned ffmpeg download with checksum, instead of bundling.
- Auto-retry on connection loss, with a visible warning.
- No live preview.

## 10. Left to the builder

Exact ffmpeg flags and the pinned download URL and hash, exact window layout, wording of messages, log format, and thresholds (low-disk warning, watchdog timing).
