# Recorder.Tests.ps1 -- Tasks 6 and 7: the headless recorder.
# WHY a looping local video stands in for the camera: ffmpeg treats "-re -stream_loop -1 -i
# file" like a live source that never ends, so the real start, stop, split and recovery code
# runs here with no camera. These are the tests that protect the sermon recording itself.
$hasFfmpeg = [bool](Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue)

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    Import-Module (Join-Path $PSScriptRoot '../src/Recorder.psm1') -Force
    $root = Join-Path ([IO.Path]::GetTempPath()) ("pc-rec-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root | Out-Null
    if (Get-TestFfmpeg) {
        $source = Join-Path $root 'source.mp4'
        New-TestVideo -Path $source -Seconds 6
        $live = @('-re', '-stream_loop', '-1')        # makes a file behave like a never-ending live feed
    }
    # Builds a session config pointing at the fake "camera", with its own staging and destination folders.
    function New-TestConfig([string]$Case, [hashtable]$Extra = @{}) {
        $cfg = @{
            FfmpegPath = (Get-TestFfmpeg); Url = $source; InputArguments = $live
            StagingDir = (Join-Path $root "$Case/staging"); DestinationDir = (Join-Path $root "$Case/dest")
            SplitMinutes = 0
        }
        foreach ($k in $Extra.Keys) { $cfg[$k] = $Extra[$k] }
        return $cfg
    }
    function Get-Mkvs([string]$Dir) { @(Get-ChildItem -LiteralPath $Dir -Filter '*.mkv' -File -ErrorAction SilentlyContinue) }
}
AfterAll { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'New-FfmpegArguments' {
    It 'builds a stream-copy segment recording in the documented order' {
        $a = New-FfmpegArguments -Url 'rtsp://10.0.0.5:554/live/mainstream' -StagingDir (Join-Path $root 'st') -Prefix '2026-12-01_0930' -SplitMinutes 30 -StartPart 1 -InputArguments @('-re')
        $idx = { param($t) [array]::IndexOf($a, $t) }
        (& $idx '-rtsp_transport') | Should -BeGreaterThan -1
        $a[(& $idx '-rtsp_transport') + 1] | Should -Be 'tcp'
        # rtsp_transport < input args < -i < -map < -c < -f ... as the design requires
        ((& $idx '-rtsp_transport') -lt (& $idx '-re')) | Should -BeTrue
        ((& $idx '-re') -lt (& $idx '-i')) | Should -BeTrue
        $a[(& $idx '-i') + 1] | Should -Be 'rtsp://10.0.0.5:554/live/mainstream'
        ((& $idx '-i') -lt (& $idx '-map')) | Should -BeTrue
        $a[(& $idx '-map') + 1] | Should -Be '0'
        $a[(& $idx '-c') + 1] | Should -Be 'copy'
        $a[(& $idx '-f') + 1] | Should -Be 'segment'
        $a[(& $idx '-segment_format') + 1] | Should -Be 'matroska'
        $a[(& $idx '-reset_timestamps') + 1] | Should -Be '1'
        $a[(& $idx '-segment_start_number') + 1] | Should -Be '1'
        $a[(& $idx '-segment_time') + 1] | Should -Be '1800'
        $a[-1] | Should -Be (Join-Path (Join-Path $root 'st') '2026-12-01_0930_part%02d.mkv')
    }
    It 'does not ask for RTSP transport on a non-RTSP input' {
        $a = New-FfmpegArguments -Url 'C:\x\y.mp4' -StagingDir $root -Prefix 'p' -SplitMinutes 30 -StartPart 1
        $a | Should -Not -Contain '-rtsp_transport'
    }
    It 'uses a 12 hour segment time for "do not split" so one code path serves both' {
        $a = New-FfmpegArguments -Url 'x' -StagingDir $root -Prefix 'p' -SplitMinutes 0 -StartPart 3
        $a[[array]::IndexOf($a, '-segment_time') + 1] | Should -Be '43200'
        $a[[array]::IndexOf($a, '-segment_start_number') + 1] | Should -Be '3'
    }
}

Describe 'New-RecordingPrefix' {
    It 'is the date and time, and avoids a name already used in staging' {
        $dir = Join-Path $root 'prefix'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $now = [datetime]'2026-12-01 09:30:00'
        New-RecordingPrefix -StagingDir $dir -Now $now | Should -Be '2026-12-01_0930'
        Set-Content -LiteralPath (Join-Path $dir '2026-12-01_0930_part01.mkv') -Value 'x'
        New-RecordingPrefix -StagingDir $dir -Now $now | Should -Be '2026-12-01_0930b'
    }
}

Describe 'Recorder session start and stop' {
    It 'records, stops cleanly within 15 seconds, and delivers a playable file' -Skip:(-not $hasFfmpeg) {
        $s = New-RecorderSession -Config (New-TestConfig 'basic')
        Start-RecorderSession -Session $s
        $s.State | Should -Be 'Recording'
        Start-Sleep -Seconds 4
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Stop-RecorderSession -Session $s
        $sw.Stop()
        ($sw.Elapsed.TotalSeconds -lt 15) | Should -BeTrue
        $s.State | Should -Be 'Stopped'
        $files = Get-Mkvs (Join-Path $root 'basic/dest')
        $files.Count | Should -BeGreaterThan 0
        (Test-PlayableVideo -Path $files[0].FullName) | Should -BeTrue
        (Get-Mkvs (Join-Path $root 'basic/staging')).Count | Should -Be 0
    }
    It 'works when the folders have spaces and accents in their names (Review Focus 2)' -Skip:(-not $hasFfmpeg) {
        $cfg = New-TestConfig 'accents'
        $cfg.StagingDir = Join-Path $root 'José Núñez/OneDrive - First Church/staging'
        $cfg.DestinationDir = Join-Path $root 'José Núñez/OneDrive - First Church/Sermons'
        $s = New-RecorderSession -Config $cfg
        Start-RecorderSession -Session $s
        Start-Sleep -Seconds 3
        Stop-RecorderSession -Session $s
        $files = Get-Mkvs $cfg.DestinationDir
        $files.Count | Should -BeGreaterThan 0
        (Test-PlayableVideo -Path $files[0].FullName) | Should -BeTrue
    }
    It 'splits a long recording into several numbered parts' -Skip:(-not $hasFfmpeg) {
        $s = New-RecorderSession -Config (New-TestConfig 'split' @{ SegmentSecondsOverride = 2 })
        Start-RecorderSession -Session $s
        Start-Sleep -Seconds 6
        Stop-RecorderSession -Session $s
        $files = Get-Mkvs (Join-Path $root 'split/dest')
        $files.Count | Should -BeGreaterThan 1
        ($files | Where-Object { $_.Name -match '_part01\.mkv$' }) | Should -Not -BeNullOrEmpty
        ($files | Where-Object { $_.Name -match '_part02\.mkv$' }) | Should -Not -BeNullOrEmpty
    }
    It 'reports status with state, part count and a current file name' -Skip:(-not $hasFfmpeg) {
        $s = New-RecorderSession -Config (New-TestConfig 'status')
        Start-RecorderSession -Session $s
        Start-Sleep -Seconds 2
        $st = Get-SessionStatus -Session $s
        $st.State | Should -Be 'Recording'
        $st.Elapsed.TotalSeconds | Should -BeGreaterThan 1
        $st.CurrentFile | Should -Match '_part01\.mkv$'
        Stop-RecorderSession -Session $s
    }
}

# ---------------------------------------------------------------------------------------------
# Task 7: supervision. Each test drives the same Invoke-RecorderTick the window calls every second.
# ---------------------------------------------------------------------------------------------

# Calls the tick once a second until $Until returns true or $MaxSeconds pass; returns every
# distinct state seen, so a test can prove the session "passed through" Reconnecting.
function Invoke-TicksUntil($Session, [scriptblock]$Until, [int]$MaxSeconds = 30) {
    $seen = New-Object System.Collections.ArrayList
    $deadline = (Get-Date).AddSeconds($MaxSeconds)
    while ((Get-Date) -lt $deadline) {
        $st = Invoke-RecorderTick -Session $Session -Now (Get-Date)
        if ($seen -notcontains $st) { [void]$seen.Add($st) }
        if (& $Until) { break }
        Start-Sleep -Seconds 1
    }
    return @($seen)
}

Describe 'Test-PartStalled' {
    It 'is false while the file keeps growing' {
        $t0 = [datetime]'2026-12-01 09:30:00'
        $samples = 0..20 | ForEach-Object { [pscustomobject]@{ Time = $t0.AddSeconds($_); Length = 1000 * $_ } }
        (Test-PartStalled -Samples $samples -Now $t0.AddSeconds(20) -StallSeconds 15) | Should -BeFalse
    }
    It 'is true once the size has not changed for StallSeconds' {
        $t0 = [datetime]'2026-12-01 09:30:00'
        # The size last changed at t0+1 (5000 -> 9000) and then stayed at 9000.
        $samples = @([pscustomobject]@{ Time = $t0; Length = 5000 })
        $samples += 1..14 | ForEach-Object { [pscustomobject]@{ Time = $t0.AddSeconds($_); Length = 9000 } }
        (Test-PartStalled -Samples $samples -Now $t0.AddSeconds(14) -StallSeconds 15) | Should -BeFalse   # unchanged for only 13 s
        $samples += 15..16 | ForEach-Object { [pscustomobject]@{ Time = $t0.AddSeconds($_); Length = 9000 } }
        (Test-PartStalled -Samples $samples -Now $t0.AddSeconds(16) -StallSeconds 15) | Should -BeTrue    # unchanged for 15 s
    }
    It 'is false with no samples yet' {
        (Test-PartStalled -Samples @() -Now (Get-Date) -StallSeconds 15) | Should -BeFalse
    }
}

Describe 'Invoke-RecorderTick' {
    It 'does nothing and returns Idle for a session that was never started' {
        $s = New-RecorderSession -Config (New-TestConfig 'idle')
        (Invoke-RecorderTick -Session $s -Now (Get-Date)) | Should -Be 'Idle'
    }
    It 'never throws, even when the session is broken' {
        $s = New-RecorderSession -Config (New-TestConfig 'broken')
        $s.State = 'Recording'
        $s.Config.StagingDir = $null
        { Invoke-RecorderTick -Session $s -Now (Get-Date) } | Should -Not -Throw
    }
    It 'recovers when ffmpeg is killed: Reconnecting, then a NEW numbered part, then Recording' -Skip:(-not $hasFfmpeg) {
        $s = New-RecorderSession -Config (New-TestConfig 'recover' @{ RetrySeconds = 1 })
        Start-RecorderSession -Session $s
        [void](Invoke-TicksUntil $s { $s.Process -and (Get-Mkvs $s.Config.StagingDir).Count -gt 0 } 10)
        Start-Sleep -Seconds 2
        $s.Process.Kill()                                  # simulates ffmpeg dying / the stream breaking
        $seen = Invoke-TicksUntil $s { $s.State -eq 'Recording' -and (Get-Mkvs (Join-Path $root 'recover/staging') | Where-Object { $_.Name -match '_part02\.mkv$' }) } 25
        $seen | Should -Contain 'Reconnecting'
        $s.State | Should -Be 'Recording'
        (Get-ChildItem -LiteralPath $s.Config.StagingDir -Filter '*_part02.mkv' -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
        Stop-RecorderSession -Session $s
        (Get-Mkvs (Join-Path $root 'recover/dest')).Count | Should -BeGreaterThan 1
    }
    It 'goes Reconnecting, then CameraLost with the banner, when the input does not exist' -Skip:(-not $hasFfmpeg) {
        $cfg = New-TestConfig 'missing' @{ Url = (Join-Path $root 'no-such-camera.mp4'); InputArguments = @(); RetrySeconds = 1; LostBannerSeconds = 1 }
        $s = New-RecorderSession -Config $cfg
        Start-RecorderSession -Session $s
        $seen = Invoke-TicksUntil $s { $s.State -eq 'CameraLost' } 20
        $seen | Should -Contain 'Reconnecting'
        $s.State | Should -Be 'CameraLost'
        (Get-SessionStatus -Session $s).Banner | Should -Be 'CAMERA LOST - NOT RECORDING'
        Stop-RecorderSession -Session $s
    }
    It 'Stop works while the camera is lost, quickly, and keeps what was recorded (Review Focus 4)' -Skip:(-not $hasFfmpeg) {
        $own = Join-Path $root 'lost-source.mp4'
        Copy-Item -LiteralPath $source -Destination $own
        $s = New-RecorderSession -Config (New-TestConfig 'lost' @{ Url = $own; RetrySeconds = 1; LostBannerSeconds = 1 })
        Start-RecorderSession -Session $s
        [void](Invoke-TicksUntil $s { (Get-Mkvs $s.Config.StagingDir).Count -gt 0 } 10)
        Start-Sleep -Seconds 3
        Move-Item -LiteralPath $own -Destination "$own.gone"      # the "camera" disappears
        $s.Process.Kill()
        [void](Invoke-TicksUntil $s { $s.State -eq 'CameraLost' } 25)
        $s.State | Should -Be 'CameraLost'
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Stop-RecorderSession -Session $s
        $sw.Stop()
        ($sw.Elapsed.TotalSeconds -lt 15) | Should -BeTrue
        $s.State | Should -Be 'Stopped'
        # The part ffmpeg was killed in may be short or unplayable (MKV buffers a cluster in
        # memory); what matters here is that it was moved and not lost or left behind in staging.
        (Get-Mkvs (Join-Path $root 'lost/dest')).Count | Should -BeGreaterThan 0
        (Get-Mkvs (Join-Path $root 'lost/staging')).Count | Should -Be 0
    }
    It 'moves finished parts to the destination while recording continues, never the newest' -Skip:(-not $hasFfmpeg) {
        $s = New-RecorderSession -Config (New-TestConfig 'moving' @{ SegmentSecondsOverride = 2 })
        Start-RecorderSession -Session $s
        [void](Invoke-TicksUntil $s { @(Get-Mkvs (Join-Path $root 'moving/dest')).Count -ge 1 } 25)
        $s.State | Should -Be 'Recording'
        $dest = Get-Mkvs (Join-Path $root 'moving/dest')
        $stage = Get-Mkvs (Join-Path $root 'moving/staging')
        $dest.Count | Should -BeGreaterThan 0
        $stage.Count | Should -BeGreaterThan 0              # the part being written is still in staging
        ($dest.Name | Where-Object { $stage.Name -contains $_ }) | Should -BeNullOrEmpty
        Stop-RecorderSession -Session $s
    }
    It 'explains an ffmpeg that is too old instead of just reporting a lost camera' -Skip:([Environment]::OSVersion.Platform -ne 'Unix') {
        # A stand-in "ffmpeg" that rejects our options the way ffmpeg older than 4.4 rejects -stats_period.
        $fake = Join-Path $root 'old-ffmpeg.sh'
        $lines = @('#!/bin/sh', 'echo "Unrecognized option ''stats_period''." >&2', 'exit 1')
        Set-Content -LiteralPath $fake -Value ($lines -join "`n")
        & chmod +x $fake
        $s = New-RecorderSession -Config (New-TestConfig 'oldff' @{ FfmpegPath = $fake; Url = 'rtsp://10.255.255.1/x'; InputArguments = @(); RetrySeconds = 1 })
        Start-RecorderSession -Session $s
        [void](Invoke-TicksUntil $s { (Get-SessionStatus -Session $s).Banner -like '*too old*' } 15)
        (Get-SessionStatus -Session $s).Banner | Should -Match 'too old'
        Stop-RecorderSession -Session $s
    }
    It 'warns at low disk space and stops cleanly when the disk is nearly full' -Skip:(-not $hasFfmpeg) {
        $s = New-RecorderSession -Config (New-TestConfig 'disk' @{ GetFreeGb = { 3 } })
        Start-RecorderSession -Session $s
        Start-Sleep -Seconds 2
        [void](Invoke-RecorderTick -Session $s -Now (Get-Date))
        $s.State | Should -Be 'Recording'
        @($s.Warnings).Count | Should -Be 1
        $s.Warnings[0] | Should -Match 'Low disk space'
        $s.Config.GetFreeGb = { 0.5 }
        $s.LastDiskCheckAt = $null                          # force the next tick to re-check instead of waiting 10 s
        (Invoke-RecorderTick -Session $s -Now (Get-Date)) | Should -Be 'Stopped'
        (Get-SessionStatus -Session $s).Banner | Should -Be 'Disk full - recording stopped'
        (Get-Mkvs (Join-Path $root 'disk/dest')).Count | Should -BeGreaterThan 0
    }
}
