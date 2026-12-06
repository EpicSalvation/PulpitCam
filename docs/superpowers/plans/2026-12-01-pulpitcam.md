# PulpitCam Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Windows PowerShell app where a volunteer clicks one button to check the NearStream VM33 camera, start recording its RTSP stream with ffmpeg, and stop it, saving into a cloud-synced folder.

**Architecture:** A headless, timer-driven recorder (`Recorder.psm1`) supervises one ffmpeg process (stream copy, MKV segments, reconnect, watchdog) and records into a local staging folder. A mover copies finished parts to the chosen folder. A thin WinForms layer (`Gui.psm1`) only calls module functions on a 1-second timer. All logic that can be tested without Windows is separated from Windows-only code.

**Tech Stack:** Windows PowerShell 5.1 (no PowerShell 7 syntax), WinForms, ffmpeg/ffprobe (stream copy), Pester 5 for tests.

**Spec:** `docs/superpowers/specs/2026-12-01-pulpitcam-design.md` (approved design, exported from the "PulpitCam – Design" doc). Section numbers below (e.g. 7.4) refer to it. Keep it at that path, next to this plan.

## Global Constraints

- Code runs on **Windows PowerShell 5.1**: no `?:`, `??`, `?.`, `&&`, `||`, `ForEach-Object -Parallel`, no `$IsWindows` (undefined in 5.1; use `[Environment]::OSVersion.Platform -eq 'Win32NT'`). Test files may use Pester 5 syntax.
- No admin rights, no system-wide install. App data lives under `%LOCALAPPDATA%\PulpitCam` (ffmpeg, staging) and `%APPDATA%\PulpitCam` (`settings.json`, `logs\`).
- Recording: ffmpeg `-c copy`, `-map 0`, RTSP over TCP, segment muxer to **MKV**, names like `2026-12-01_0930_part01.mkv`. "Don't split" uses the same muxer with a very long segment time (one code path).
- Camera URL form: `rtsp://<ip>:554/live/mainstream`. Optional username/password; the password is stored with DPAPI.
- Clean stop = send `q` to ffmpeg's stdin, kill after about 10 s. Never delete a recording; a move only removes the staging copy after the copy is verified.
- Watchdog restarts ffmpeg when the newest part has not grown for about 15 s. Retry about every 5 s. After about 30 s without a camera: red "CAMERA LOST - NOT RECORDING" banner plus a warning sound. Low-disk: warn under 5 GB free, stop cleanly under 1 GB.
- Defaults: split every 30 minutes, choices Don't split/15/30/60; save subfolder `Sermons`; local default `Videos\Sermons`.
- Heavy commenting is a requirement: every file opens with a header comment (purpose and why it exists), every function has comment-based help (`.SYNOPSIS` plus a `.DESCRIPTION` that explains *why*), and every workaround or non-obvious line says what problem it solves.
- Every error shown to a person is one plain sentence plus one thing to try. Technical detail goes to the log only.
- Single instance (named mutex). Keep Windows awake while recording. No live preview.

## Review Focus

Spec-implied failure modes no task's required tests would otherwise exercise, most likely first. Each is pinned by a test in the named task.

1. Camera password containing `@ : / # %` breaks the RTSP URL (Task 1: `Get-CameraUrl` URL-encodes it).
2. Folder or user names with spaces or non-ASCII characters (`OneDrive - First Church`, `José`) break ffmpeg argument quoting (Task 6).
3. Chosen save folder is missing or offline (OneDrive signed out, USB removed) when files must move: recording must continue into staging, nothing lost or thrown (Task 5).
4. Stop pressed while the camera is lost or ffmpeg is hung must return promptly, not hang the window (Task 7).
5. The camera address typed in odd forms (`  192.168.1.50 `, `rtsp://192.168.1.50:554/live/mainstream`, `192.168.1.50:554`) must normalise to a host, not a broken URL (Task 1).

---

## File Structure

```
pulpitcam/
  PulpitCam.cmd            launcher (hidden PowerShell, per-process execution policy bypass)
  PulpitCam.ps1            entry: single-instance guard, global error handler, loads modules, shows GUI
  README.md                tech-person setup guide
  src/Logging.psm1         Initialize-Log, Write-Log
  src/Settings.psm1        settings.json load/save, DPAPI secret, camera URL building
  src/CloudFolders.psm1    detect OneDrive/Dropbox/Google Drive/iCloud/Box default folders
  src/FfmpegPin.psd1       pinned ffmpeg download URL + SHA-256 (data only)
  src/Ffmpeg.psm1          Find-Ffmpeg, Install-Ffmpeg, hash check
  src/Camera.psm1          Test-CameraStream (probe + one still frame)
  src/Mover.psm1           Move-FinishedParts, Get-LeftoverParts
  src/Recorder.psm1        timer-driven recording session (start, tick, stop)
  src/Windows.psm1         keep-awake, mutex, free space, alert sound (guarded for non-Windows)
  src/Gui.psm1             WinForms: main window, setup wizard, Get-ButtonState
  tests/Helpers.ps1        New-TestVideo (ffmpeg lavfi), fake probes
  tests/*.Tests.ps1        Pester tests per module, plus Style/Compat tests
  tests/Run-Tests.ps1      runs everything
  docs/windows-checklist.md  manual checks for what cannot be tested off Windows
```

---

### Task 1: Scaffold, Logging, Settings, Style/Compat tests

**Files:**
- Create: `src/Logging.psm1`, `src/Settings.psm1`, `tests/Helpers.ps1`, `tests/Run-Tests.ps1`, `tests/Logging.Tests.ps1`, `tests/Settings.Tests.ps1`, `tests/Style.Tests.ps1`

**Interfaces:**
- Produces:
  - `Initialize-Log -Directory <string> -KeepDays <int> = 30` / `Write-Log -Level <Info|Warn|Error> -Message <string>` (never throws; falls back to console)
  - `Get-DefaultSettings : hashtable` with keys `CameraHost`, `CameraPort`(554), `CameraPath`('/live/mainstream'), `Username`, `PasswordProtected`, `SaveFolder`, `SplitMinutes`(30), `FfmpegPath`, `SetupDone`(false)
  - `Get-Settings -Path <string> : hashtable` (missing or corrupt file returns defaults; a corrupt file is renamed `settings.json.bad`)
  - `Save-Settings -Path <string> -Settings <hashtable>` (writes a temp file, then renames, so a crash never leaves half a file)
  - `ConvertTo-CameraHost -Text <string> : string` (trim; strip `rtsp://`, port and path)
  - `Protect-Secret -Plain <string> : string` / `Unprotect-Secret -Protected <string> : string` (DPAPI on Windows; on other platforms throws `NotSupported`)
  - `Get-CameraUrl -Settings <hashtable> : string`

- [ ] **Step 1: Environment check.** Run `which pwsh ffmpeg ffprobe`. If `pwsh` is missing, try to install PowerShell 7 (apt or the GitHub release tarball), then `Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser`. If either cannot be installed (this sandbox blocks PowerShell Gallery), continue anyway: write tests first as specified, state in the final report that they were **not run**, and make `tests/Run-Tests.ps1` runnable on Windows (`Invoke-Pester -Path $PSScriptRoot`). Do not claim any test passes that was not run.
- [ ] **Step 2: `git init` in `pulpitcam/`, set a local git identity, commit this plan and a `.gitignore`.**
- [ ] **Step 3: Write failing tests.** `Logging.Tests.ps1`: `Write-Log` appends a line containing level and message to a file in the directory; an unwritable directory does not throw. `Settings.Tests.ps1`: defaults match Global Constraints; save then load round-trips; corrupt JSON returns defaults and leaves `settings.json.bad`; `ConvertTo-CameraHost` maps `'  192.168.1.50 '`, `'rtsp://192.168.1.50:554/live/mainstream'`, `'192.168.1.50:554'` all to `'192.168.1.50'`; `Get-CameraUrl` gives `rtsp://192.168.1.50:554/live/mainstream` with no credentials and `rtsp://church:p%40ss%3A%2Fw%23rd@192.168.1.50:554/live/mainstream` for user `church` and password `p@ss:/w#rd` (stub `Unprotect-Secret` with a Pester mock). `Style.Tests.ps1`: for every `src/*.psm1`, (a) the first non-blank line is a comment, (b) every `function` has `.SYNOPSIS` and `.DESCRIPTION`, (c) comment lines are at least 30% of non-blank lines (a rough proxy; reviewers still read the comments), (d) the PowerShell AST contains none of `TernaryExpressionAst`, `PipelineChainAst`, `NullConditionalMemberAccessAst` (look them up by type name so the test also loads in 5.1).
- [ ] **Step 4: Run tests, expect FAIL** (`Invoke-Pester tests/ -Output Detailed`).
- [ ] **Step 5: Implement the modules with the signatures above.** Use `ConvertTo-Json -Depth 5`, `[Uri]::EscapeDataString` for credentials, `ConvertTo-SecureString`/`ConvertFrom-SecureString` for DPAPI.
- [ ] **Step 6: Run tests, expect PASS** (the DPAPI round-trip test is Windows-only: `-Skip` elsewhere).
- [ ] **Step 7: Commit** `feat: logging, settings, camera url`.

---

### Task 2: Cloud folder detection (spec 7.4)

**Files:**
- Create: `src/CloudFolders.psm1`, `tests/CloudFolders.Tests.ps1`

**Interfaces:**
- Produces: `Get-CloudFolders -Probe <hashtable> : pscustomobject[]` (`Name`, `Path`; only folders that exist, OneDrive first). `-Probe` is optional and exists for tests; its keys are scriptblocks: `Env {param($name) ...}`, `RegistryValues {param($keyPath) ...}` (returns string[] of `UserFolder` values), `Drives {...}` (objects with `Letter`, `Label`), `ReadText {param($path)}`, `Exists {param($path)}`. Without it, real Windows lookups are used.

- [ ] **Step 1: Write failing tests with fake probes.** Cases: `OneDriveCommercial` set gives `Name='OneDrive - Contoso'`-style entry using the folder's leaf name; two business accounts in the registry both listed; `OneDriveConsumer` listed as `OneDrive (Personal)`; Dropbox `info.json` text `{"personal":{"path":"C:\\Users\\a\\Dropbox"}}` listed; a drive with label `Google Drive` yields `G:\My Drive` when it exists; `%USERPROFILE%\iCloudDrive` and `%USERPROFILE%\Box` listed when they exist; nothing exists gives an empty array (no throw); a path listed by two sources appears once.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement `Get-CloudFolders`.** One private helper per provider so a failure in one provider (a bad registry key, malformed JSON) is caught and logged and never hides the others.
- [ ] **Step 4: Run, expect PASS. Commit** `feat: cloud folder detection`.

---

### Task 3: ffmpeg locate and install (spec 7.5)

**Files:**
- Create: `src/FfmpegPin.psd1`, `src/Ffmpeg.psm1`, `tests/Ffmpeg.Tests.ps1`

**Interfaces:**
- Produces:
  - `Find-Ffmpeg -AppDir <string> : string|$null` (checks `<AppDir>\ffmpeg\ffmpeg.exe`, then PATH; returns the full path or `$null`)
  - `Get-FfprobePath -FfmpegPath <string> : string` (sibling `ffprobe`/`ffprobe.exe`)
  - `Test-FileSha256 -Path <string> -Expected <string> : bool` (case-insensitive)
  - `Install-Ffmpeg -AppDir <string> -Url <string> -Sha256 <string> -OnProgress <scriptblock> : string` (returns the installed ffmpeg path)

- [ ] **Step 1: Obtain the pin.** Choose a specific release "essentials" Windows build from gyan.dev (or its GitHub mirror) and record its URL and SHA-256 in `FfmpegPin.psd1` (`@{ Url = ...; Sha256 = ...; Version = ... }`). If the build sandbox cannot reach the host, **stop and ask Troy for the URL and hash**; do not invent them.
- [ ] **Step 2: Write failing tests.** `Test-FileSha256` true/false on a temp file; `Find-Ffmpeg` returns the app-dir copy before PATH, returns `$null` when neither exists; `Install-Ffmpeg` against a local zip (built in the test, containing `ffmpeg-x/bin/ffmpeg.exe` and `ffprobe.exe` stubs) served by `file://` URL: installs both files flat into `<AppDir>\ffmpeg`, calls `-OnProgress` at least once; a wrong hash throws, leaves **no** partial `ffmpeg` folder and no temp zip.
- [ ] **Step 3: Run, expect FAIL.**
- [ ] **Step 4: Implement.** Force TLS 1.2 (`[Net.ServicePointManager]::SecurityProtocol`) because 5.1 defaults are too old; download with `System.Net.WebClient.DownloadFileAsync`-style progress, not `Invoke-WebRequest` (its progress bar makes 5.1 downloads very slow); extract with `System.IO.Compression.ZipFile` (faster than `Expand-Archive`); install via a temp folder then rename so a failure never leaves a half-installed ffmpeg.
- [ ] **Step 5: Run, expect PASS. Commit** `feat: ffmpeg locate and install`.

---

### Task 4: Camera check (spec 7.2a)

**Files:**
- Create: `src/Camera.psm1`, `tests/Camera.Tests.ps1`

**Interfaces:**
- Consumes: `Get-FfprobePath` (Task 3).
- Produces: `Test-CameraStream -FfmpegPath <string> -Url <string> -StillPath <string> -TimeoutSec <int> = 10 : pscustomobject` with `Ok`, `Reason` (`''`, `Unreachable`, `AuthFailed`, `NoVideo`, `Timeout`), `Message` (plain-language, includes the likely fix), `Codec`, `Width`, `Height`, `HasAudio`, `StillPath`; and `ConvertTo-CameraReason -StderrText <string> : string` (maps ffprobe/ffmpeg error text to a `Reason`).

- [ ] **Step 1: Write failing tests** using `New-TestVideo` (a 3-second lavfi video with audio, one without audio, a text file renamed `.mp4`, a missing path) as the `-Url`: video+audio gives `Ok`, `Codec='h264'`, a PNG/JPG still exists and is non-empty, `HasAudio=$true`; video only gives `Ok` with `HasAudio=$false`; garbage file gives `NoVideo`; missing path gives `Unreachable` with a `Message` containing the words "RTSP" and "IP address"; `ConvertTo-CameraReason` maps `'401 Unauthorized'` to `AuthFailed` and `'Connection timed out'` to `Timeout`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement.** ffprobe `-show_streams -of json` for codec, size and audio; then ffmpeg `-frames:v 1` for the still. Add `-rtsp_transport tcp` only when the URL starts with `rtsp://`. Always bound by `-TimeoutSec` (kill the process on timeout; a stuck check must never freeze the window). Never put the password into `Message` or the log (mask `user:pass@`).
- [ ] **Step 4: Run, expect PASS. Commit** `feat: camera check with still frame`.

---

### Task 5: Staging mover (spec 7.4)

**Files:**
- Create: `src/Mover.psm1`, `tests/Mover.Tests.ps1`

**Interfaces:**
- Produces:
  - `Move-FinishedParts -StagingDir <string> -DestinationDir <string> -ExcludeNames <string[]> = @() -RetryCount <int> = 3 -RetryDelayMs <int> = 500 : pscustomobject[]` (`Name`, `Moved`, `Error`)
  - `Get-LeftoverParts -StagingDir <string> : System.IO.FileInfo[]`

- [ ] **Step 1: Write failing tests.** Files are copied to the destination (created if missing) under a temp name `<name>.partial`, size-verified, renamed, and only then removed from staging; names in `-ExcludeNames` are untouched; a destination that does not exist and cannot be created gives results with `Moved=$false`, **no throw**, and the staging file still present (Review Focus 3); a file locked by another handle is retried then reported, staging copy intact; a second call after the destination becomes available moves the earlier leftovers; `Get-LeftoverParts` lists `.mkv` files in staging.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement.** Never call `Remove-Item` on a staging file unless the verified destination file exists with the same length.
- [ ] **Step 4: Run, expect PASS. Commit** `feat: staging mover`.

---

### Task 6: Recorder core: arguments and session start/stop (spec 7.3)

**Files:**
- Create: `src/Recorder.psm1` (core part), `tests/Recorder.Tests.ps1`

**Interfaces:**
- Consumes: `Write-Log` (Task 1).
- Produces:
  - `New-FfmpegArguments -Url <string> -StagingDir <string> -Prefix <string> -SplitMinutes <int> -StartPart <int> -InputArguments <string[]> = @() : string[]` (argument array; `SplitMinutes = 0` means 12 hours)
  - `New-RecordingPrefix -StagingDir <string> -Now <datetime> : string` (`yyyy-MM-dd_HHmm`; if a file with that prefix already exists in staging, appends `b`, `c`, …)
  - `New-RecorderSession -Config <hashtable> : hashtable`. Config keys: `FfmpegPath`, `Url`, `StagingDir`, `DestinationDir`, `SplitMinutes`, `InputArguments`, `StallSeconds`(15), `RetrySeconds`(5), `LostBannerSeconds`(30), `GetFreeGb` (scriptblock, default real), `WarnGb`(5), `StopGb`(1). Session keys include `State` (`Idle|Recording|Reconnecting|CameraLost|Stopped`), `Events`, `Parts`.
  - `Start-RecorderSession -Session <hashtable>`; `Stop-RecorderSession -Session <hashtable>`; `Get-SessionStatus -Session <hashtable> : pscustomobject` (`State`, `Elapsed`, `CurrentFile`, `PartCount`, `Banner`, `Warnings`)

- [ ] **Step 1: Write failing tests.** (a) `New-FfmpegArguments` contains, in order: `-rtsp_transport tcp` only for `rtsp://` URLs, the `InputArguments`, `-i <url>`, `-map 0`, `-c copy`, `-f segment`, `-segment_format matroska`, `-reset_timestamps 1`, `-segment_start_number <StartPart>`, `-segment_time <minutes*60>`, and an output pattern `<StagingDir>/<Prefix>_part%02d.mkv`; (b) a staging directory containing spaces and `é` is passed as **one** argument element, and an end-to-end `Start`→`Stop` run with such a directory produces a playable `.mkv` (check with ffprobe); (c) `New-RecordingPrefix` avoids a collision with an existing file; (d) integration with a generated test video as input (`-re -stream_loop -1`): Start, wait 4 s, Stop produces at least one `.mkv` that ffprobe can read, and Stop returns in under 15 s; (e) splitting: `SplitMinutes` mapped to a 2-second segment time (test-only override key `SegmentSecondsOverride`) produces at least 2 part files over 5 s.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement `Start-RecorderSession` and `Stop-RecorderSession`** with `System.Diagnostics.Process` (`RedirectStandardInput` and `RedirectStandardError`, `UseShellExecute=$false`, `CreateNoWindow`). Build the argument string with explicit quoting of every element. **Drain stderr with a small C# helper** compiled by `Add-Type` (`StderrPump`, enqueues lines into a `ConcurrentQueue[string]`): PowerShell scriptblocks cannot be used as `ErrorDataReceived` handlers because the event fires on a thread with no runspace, and an undrained stderr pipe eventually blocks ffmpeg. Write queued lines to the log. `Stop-RecorderSession` writes `q` to stdin, waits up to 10 s, then kills.
- [ ] **Step 4: Run, expect PASS. Commit** `feat: recorder core`.

---

### Task 7: Recorder supervision: tick loop (spec 7.3, camera-off behaviour)

**Files:**
- Modify: `src/Recorder.psm1`, `tests/Recorder.Tests.ps1`

**Interfaces:**
- Consumes: everything from Task 6; `Move-FinishedParts` (Task 5).
- Produces: `Invoke-RecorderTick -Session <hashtable> -Now <datetime> = (Get-Date) : string` (returns the new `State`; called about once per second by the GUI); `Test-PartStalled -Samples <object[]> -Now <datetime> -StallSeconds <int> : bool` (`Samples` = `{Time; Length}` history of the newest part's size).

- [ ] **Step 1: Write failing tests.** (a) `Test-PartStalled` is false while length grows, true when the length is unchanged for `StallSeconds`; (b) kill the ffmpeg process externally: after ticks, `State` passes through `Reconnecting`, a **new** part file is started with the next part number, and `State` returns to `Recording`; (c) input that does not exist: ffmpeg exits immediately, `State` becomes `Reconnecting`, and once `LostBannerSeconds` pass (use a 1-second value) `State='CameraLost'` and `Get-SessionStatus` banner is `CAMERA LOST - NOT RECORDING`; (d) Stop while in `CameraLost` returns in under 15 s and moves everything recorded so far (Review Focus 4); (e) completed parts are moved to `DestinationDir` while recording continues, and the newest part is excluded until it is finished; (f) `GetFreeGb` returning 3 adds a low-disk warning, returning 0.5 stops cleanly with `State='Stopped'` and a banner "Disk full - recording stopped".
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement `Invoke-RecorderTick`.** Each tick: detect exit of ffmpeg, run the stall check on the newest part (kill if stalled), schedule a retry every `RetrySeconds`, update `State` and events, move finished parts, check free space. A tick must never throw: catch, log, continue. A restart continues part numbering from the highest existing part for this prefix.
- [ ] **Step 4: Run, expect PASS. Commit** `feat: recorder supervision`.

---

### Task 8: Windows helpers and GUI (spec 7.2, 7.3)

**Files:**
- Create: `src/Windows.psm1`, `src/Gui.psm1`, `tests/Gui.Tests.ps1`

**Interfaces:**
- Consumes: modules from Tasks 1 to 7.
- Produces:
  - `Windows.psm1`: `Set-KeepAwake -On <bool>` (`SetThreadExecutionState` with `ES_CONTINUOUS -bor ES_SYSTEM_REQUIRED`), `Enter-SingleInstance -Name <string> : bool` (named mutex), `Get-FreeSpaceGb -Path <string> : double`, `Show-AlertSound`. Each returns a harmless result off Windows.
  - `Get-ButtonState -AppState <hashtable> : pscustomobject` (`Text`, `Color`, `Action` in `Setup|Check|Start|Stop|Busy`, `Enabled`). `AppState` keys: `FfmpegPresent`, `SetupDone`, `CameraChecked`, `RecorderState`.
  - `Show-MainWindow -AppDir <string> -SettingsPath <string>` and `Show-SetupWizard -AppDir <string> -SettingsPath <string> : bool`.

- [ ] **Step 1: Write failing tests for `Get-ButtonState` only** (the rest is Windows UI): no ffmpeg gives `Action='Setup'`; ffmpeg present and not yet checked gives `Check` ("Check camera", blue); checked gives `Start` ("Start recording", green); `Recording`, `Reconnecting` and `CameraLost` all give `Stop` ("Stop recording", red); `Stopped` returns to `Check`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement `Windows.psm1` and `Get-ButtonState`.** Guard every Windows API call so the modules still import under pwsh on Linux.
- [ ] **Step 4: Implement `Gui.psm1`**, keeping it thin (no logic that is not a call into another module). Main window: the one big button (state from `Get-ButtonState`), the remembered address used by Check camera, the still frame and detected codec/resolution/audio after a check, an address box that appears only after a failed check, elapsed time, current file, a status line, a red banner area, "Stop recording?" confirmation, and a close-while-recording confirmation that stops cleanly. Setup wizard (5 steps from spec 7.2): ffmpeg (shows only an "Set up ffmpeg" button when missing, with progress), camera + the same Check, save location (detected cloud folders, "Choose a folder…", local default; creates the `Sermons` subfolder), split choice, finish. On startup, if `Get-LeftoverParts` finds files, offer to move them. A `System.Windows.Forms.Timer` (1000 ms) calls `Invoke-RecorderTick`, `Set-KeepAwake` follows the recording state, and the alert sound plays once when `CameraLost` begins.
- [ ] **Step 5: Run tests, expect PASS.** Parse-check `Gui.psm1` and `Windows.psm1` with `[System.Management.Automation.Language.Parser]::ParseFile` (no errors).
- [ ] **Step 6: Commit** `feat: windows helpers and gui`.

---

### Task 9: Entry point, launcher, docs, final verification

**Files:**
- Create: `PulpitCam.ps1`, `PulpitCam.cmd`, `README.md`, `docs/windows-checklist.md`

- [ ] **Step 1: `PulpitCam.ps1`:** set `$ErrorActionPreference='Stop'`; wrap everything so any unhandled error shows a plain `MessageBox` ("PulpitCam hit a problem. Details are in <log path>") and logs the detail, because the window is hidden and a silent crash would look like nothing happened; initialise logging; single-instance check with a friendly message; import modules from `src/`; run the wizard if `SetupDone` is false; show the main window.
- [ ] **Step 2: `PulpitCam.cmd`:** `powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "%~dp0PulpitCam.ps1"` (comment explaining each flag).
- [ ] **Step 3: `README.md`** for the tech person: copy the folder, make a desktop shortcut to `PulpitCam.cmd`, first-run setup, reserve the camera's IP in the router, turn on RTSP in the NearStream app, where logs live.
- [ ] **Step 4: `docs/windows-checklist.md`:** manual checks on a real Windows 10/11 machine with a VM33: first run with no ffmpeg; wrong IP then corrected; Check camera shows the still frame and audio; record 2 minutes with split 1 minute and confirm files land in OneDrive without partial uploads; unplug the camera Wi-Fi mid-record (banner and sound, resumes); pull the camera battery then press Stop; close the window while recording; laptop lid close does not stop recording; second launch shows the friendly message; every cloud provider the tester has installed appears in the list; run under `powershell.exe` 5.1, not just PowerShell 7.
- [ ] **Step 5: Full verification.** Run all tests (`tests/Run-Tests.ps1`); parse every `.ps1` and `.psm1` with the PowerShell parser; run `Style.Tests.ps1`. Report exactly which tests ran, which were Windows-only or could not run here, and that the GUI and Windows-specific behaviour are untested until Troy runs the checklist.
- [ ] **Step 6: Commit** `docs: launcher, readme, windows checklist`.

---

## Self-Review

- **Spec coverage:** 7.1 layout (File Structure, Task 9); 7.2 screens and 7.2a check (Tasks 4, 8); 7.3 recording, drop recovery, camera-off, sleep, disk, single instance, close-while-recording (Tasks 6, 7, 8, 9); 7.4 staging, mover, cloud detection (Tasks 2, 5); 7.5 ffmpeg (Task 3); 7.6 errors (Global Constraints, Tasks 4, 8, 9); 8 testing and Windows checklist (Tasks 1, 9); 9 calls (Global Constraints). No gaps found.
- **Types:** `Get-CameraUrl` (Task 1) feeds `Url` in the recorder `Config` (Task 6); `Get-FfprobePath` (Task 3) is used by `Test-CameraStream` (Task 4); `Move-FinishedParts` (Task 5) is called by `Invoke-RecorderTick` (Task 7); `Get-ButtonState` keys match `Get-SessionStatus.State` values.
- **Proportion:** the plan fixes signatures, values and test assertions and leaves bodies to the implementer.
