# Recorder.psm1 -- the headless recorder: starts, supervises and stops one ffmpeg recording.
#
# WHY IT EXISTS: this is the part that must not fail on a Sunday morning. It has NO window
# code on purpose: the form (Gui.psm1) only calls the functions here. That keeps the
# important logic testable without clicking anything, and lets a future version run
# scheduled recordings with no window at all (design section 6, "Choice").
#
# HOW IT IS SHAPED: a "session" is a plain hashtable (State, Events, the ffmpeg process...).
# There are NO background threads. The window calls Invoke-RecorderTick about once a second
# and everything -- noticing a dropped camera, restarting, moving finished files, checking
# disk space -- happens in that call. One thread means no race conditions, and a bug can
# never leave a half-running background job behind.
#
# WHAT ffmpeg DOES: it copies the camera's already-compressed video and audio straight into
# MKV files ("-c copy"), so there is no re-encoding and almost no CPU use. Files are cut
# into numbered parts by ffmpeg's "segment" muxer.

# Helpers this module relies on. PulpitCam.ps1 normally imports them first; this keeps the
# module usable (and testable) on its own.
foreach ($dep in 'Proc', 'Mover') {
    $cmd = @{ Proc = 'ConvertTo-ArgumentString'; Mover = 'Move-FinishedParts' }[$dep]
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $PSScriptRoot "$dep.psm1") }
}

# ffmpeg writes its warnings and errors to stderr. If nobody reads that pipe it eventually
# fills up and ffmpeg freezes mid-sermon. PowerShell script blocks cannot be used as the
# "line received" handler: it fires on a thread that has no PowerShell runspace, which
# crashes. This tiny compiled class does the reading safely and keeps the most recent lines.
if (-not ('PulpitStderrPump' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Threading;
using System.Collections.Concurrent;

public class PulpitStderrPump
{
    public ConcurrentQueue<string> Lines = new ConcurrentQueue<string>();
    private long outTimeUs = -1;

    // How much video ffmpeg has written so far, in microseconds (-1 = nothing yet).
    // WHY this and not the file size: the MKV muxer holds a whole cluster in memory before
    // writing it, so the file on disk can sit at 0 bytes for many seconds while recording is
    // perfectly healthy. This counter only advances when packets really arrive from the camera.
    public long GetOutTimeUs() { return Interlocked.Read(ref outTimeUs); }

    private static bool IsProgressLine(string line)
    {
        // The "-progress" output is a block of key=value lines once a second. They are not
        // messages for a human, so they are consumed here and kept out of the error history.
        string[] keys = { "frame=", "fps=", "stream_", "bitrate=", "total_size=", "out_time_us=",
                          "out_time_ms=", "out_time=", "dup_frames=", "drop_frames=", "speed=", "progress=" };
        foreach (string k in keys) { if (line.StartsWith(k, StringComparison.Ordinal)) { return true; } }
        return false;
    }

    public PulpitStderrPump(Process p)
    {
        p.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e)
        {
            if (e.Data == null) { return; }
            if (IsProgressLine(e.Data))
            {
                if (e.Data.StartsWith("out_time_us=", StringComparison.Ordinal))
                {
                    long v;
                    if (long.TryParse(e.Data.Substring(12), out v) && v > 0) { Interlocked.Exchange(ref outTimeUs, v); }
                }
                return;
            }
            Lines.Enqueue(e.Data);
            string discard;
            // Keep memory bounded: a camera that fails in a loop could print forever.
            while (Lines.Count > 500) { Lines.TryDequeue(out discard); }
        };
    }
}
"@
}

function Get-FreeGbForPath {
    <#
    .SYNOPSIS
        Returns the free space, in gigabytes, of the drive that holds a path.
    .DESCRIPTION
        Used for the low-disk warning. Returns a very large number if the drive cannot be
        read: a failure to MEASURE space must never be mistaken for "the disk is full" and
        stop a recording.
    #>
    param([string]$Path)
    try {
        $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Path))
        return ([System.IO.DriveInfo]::new($root).AvailableFreeSpace / 1GB)
    }
    catch { return [double]::MaxValue }
}

function Add-SessionEvent {
    <#
    .SYNOPSIS
        Records something that happened in a session, and writes it to the log.
    .DESCRIPTION
        Events are how the window learns what to show ("Connection lost, reconnecting...")
        and how tests check what the recorder did, without having to read the log file.
    #>
    param($Session, [ValidateSet('Info', 'Warn', 'Error')][string]$Kind, [string]$Text)
    [void]$Session.Events.Add([pscustomobject]@{ Time = Get-Date; Kind = $Kind; Text = $Text })
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log -Level $Kind -Message $Text }
}

function New-FfmpegArguments {
    <#
    .SYNOPSIS
        Builds the ffmpeg argument list for one recording run.
    .DESCRIPTION
        Returns an ARRAY (one element per argument), never a single string, so that quoting
        is handled in exactly one place (ConvertTo-ArgumentString) when the process starts.
        "Do not split" (SplitMinutes = 0) uses a 12-hour segment time, so there is only one
        code path whether or not the user wants splitting. -segment_start_number lets a
        restart after a dropped connection carry on numbering (part03, part04...) instead
        of overwriting part01.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$StagingDir,
        [Parameter(Mandatory = $true)][string]$Prefix,
        [int]$SplitMinutes = 30,
        [int]$StartPart = 1,
        [string[]]$InputArguments = @(),
        [int]$SegmentSecondsOverride = 0      # tests only: lets a test split every 2 seconds
    )
    $seconds = if ($SegmentSecondsOverride -gt 0) { $SegmentSecondsOverride } elseif ($SplitMinutes -gt 0) { $SplitMinutes * 60 } else { 43200 }

    # "-progress pipe:2 -stats_period 1" makes ffmpeg print how much it has recorded once a
    # second (read by PulpitStderrPump); the stall watchdog and "is it recording?" use it.
    $a = @('-hide_banner', '-nostats', '-loglevel', 'warning', '-progress', 'pipe:2', '-stats_period', '1')
    # TCP is far more dependable than UDP on a busy church Wi-Fi; the option only applies to rtsp:// inputs.
    if ($Url -match '^rtsp://') { $a += @('-rtsp_transport', 'tcp') }
    $a += $InputArguments
    $a += @('-i', $Url,
            '-map', '0',                       # keep every stream (video and audio)
            '-c', 'copy',                      # no re-encoding: this is what keeps CPU use tiny
            '-f', 'segment',
            '-segment_format', 'matroska',     # MKV survives a crash or a cut-off stream; MP4 does not
            '-reset_timestamps', '1',          # every part starts at time zero, so each plays on its own
            '-segment_start_number', "$StartPart",
            '-segment_time', "$seconds",
            (Join-Path $StagingDir "${Prefix}_part%02d.mkv"))
    return $a
}

function New-RecordingPrefix {
    <#
    .SYNOPSIS
        Returns the date-and-time file name prefix for a new recording, e.g. 2026-12-01_0930.
    .DESCRIPTION
        If a file with that prefix is already in staging (someone pressed Start twice in the
        same minute, or a crash left files behind) a letter is added -- 2026-12-01_0930b --
        so a new recording can never overwrite an older one.
    #>
    param([Parameter(Mandatory = $true)][string]$StagingDir, [datetime]$Now = (Get-Date))

    $base = $Now.ToString('yyyy-MM-dd_HHmm')
    $candidate = $base
    $letters = [char[]]'bcdefghijklmnopqrstuvwxyz'
    $i = 0
    while ((Test-Path -LiteralPath $StagingDir) -and @(Get-ChildItem -LiteralPath $StagingDir -Filter "${candidate}_part*" -ErrorAction SilentlyContinue).Count -gt 0) {
        if ($i -ge $letters.Count) { break }
        $candidate = $base + $letters[$i]
        $i++
    }
    return $candidate
}

function New-RecorderSession {
    <#
    .SYNOPSIS
        Creates a recording session from a configuration hashtable (does not start it).
    .DESCRIPTION
        Config keys: FfmpegPath, Url, StagingDir, DestinationDir, SplitMinutes, InputArguments,
        and optional tuning (StallSeconds, RetrySeconds, LostBannerSeconds, StopWaitSeconds,
        WarnGb, StopGb, GetFreeGb, SegmentSecondsOverride). Missing tuning values get the
        defaults from the design: 15 s stall watchdog, retry every 5 s, banner after 30 s,
        10 s clean-stop wait, warn under 5 GB free and stop under 1 GB.
    #>
    param([Parameter(Mandatory = $true)][hashtable]$Config)

    $cfg = @{
        SplitMinutes = 30; InputArguments = @(); SegmentSecondsOverride = 0
        StallSeconds = 15; RetrySeconds = 5; LostBannerSeconds = 30; StopWaitSeconds = 10
        WarnGb = 5; StopGb = 1; GetFreeGb = { param($path) Get-FreeGbForPath -Path $path }
    }
    foreach ($k in $Config.Keys) { $cfg[$k] = $Config[$k] }

    return @{
        Config = $cfg
        State = 'Idle'                              # Idle | Recording | Reconnecting | CameraLost | Stopping | Stopped
        Events = (New-Object System.Collections.ArrayList)
        Process = $null; Pump = $null
        Prefix = ''; NextPart = 1; MovedCount = 0
        StartedAt = $null; StoppedAt = $null
        StopRequested = $false
        Banner = ''
        Warnings = (New-Object System.Collections.ArrayList)
        Samples = (New-Object System.Collections.ArrayList)   # size history used by the stall watchdog
        LostSince = $null; LastLaunchAt = $null; LastDiskCheckAt = $null
        LastGrowthAt = $null                         # when the newest part last got bigger (start of the "camera lost" clock)
        LaunchPart = 1; MaxPartSeen = 0              # part numbering must survive moves and restarts
        NextMoveAt = $null; WarnedLowDisk = $false
    }
}

function Start-FfmpegProcess {
    <#
    .SYNOPSIS
        Launches ffmpeg for the session (used for the first start and for every restart).
    .DESCRIPTION
        stdin is redirected so we can send "q" for a clean stop; stderr is redirected and
        drained by PulpitStderrPump so ffmpeg can never block on a full pipe. The window is
        hidden so a black console box never flashes in front of the volunteer.
    #>
    param($Session)

    $c = $Session.Config
    $args = New-FfmpegArguments -Url $c.Url -StagingDir $c.StagingDir -Prefix $Session.Prefix `
        -SplitMinutes $c.SplitMinutes -StartPart $Session.NextPart -InputArguments $c.InputArguments `
        -SegmentSecondsOverride $c.SegmentSecondsOverride

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $c.FfmpegPath
    $psi.Arguments = ConvertTo-ArgumentString -Arguments $args
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $Session.Pump = New-Object PulpitStderrPump -ArgumentList $proc
    $proc.BeginErrorReadLine()
    $Session.Process = $proc
    $Session.LastLaunchAt = Get-Date
    $Session.LaunchPart = $Session.NextPart       # parts numbered below this belong to an earlier run
    $Session.Samples.Clear()
}

function Start-RecorderSession {
    <#
    .SYNOPSIS
        Starts recording.
    .DESCRIPTION
        Creates the staging folder, picks a file name prefix, and launches ffmpeg. If ffmpeg
        cannot even be launched the session goes to Reconnecting rather than throwing, so the
        normal retry logic (Invoke-RecorderTick) keeps trying and the volunteer sees a status
        instead of an error box.
    #>
    param([Parameter(Mandatory = $true)]$Session)

    $c = $Session.Config
    New-Item -ItemType Directory -Path $c.StagingDir -Force | Out-Null
    $Session.Prefix = New-RecordingPrefix -StagingDir $c.StagingDir -Now (Get-Date)
    $Session.StartedAt = Get-Date
    $Session.StopRequested = $false
    try {
        Start-FfmpegProcess -Session $Session
        $Session.State = 'Recording'
        Add-SessionEvent $Session 'Info' "Recording started ($($Session.Prefix))"
    }
    catch {
        $Session.State = 'Reconnecting'
        $Session.LostSince = Get-Date
        Add-SessionEvent $Session 'Error' "Could not start ffmpeg: $($_.Exception.Message)"
    }
}

function Stop-RecorderSession {
    <#
    .SYNOPSIS
        Stops recording cleanly and moves every recorded part to the destination folder.
    .DESCRIPTION
        Sends "q" to ffmpeg so it finishes the current file properly, waits up to
        StopWaitSeconds, and only then kills it as a last resort (an MKV cut off that way
        still plays). Works in any state, including CameraLost, and returns promptly: a
        hung camera must not be able to hang the Stop button.
    #>
    param([Parameter(Mandatory = $true)]$Session, [string]$Banner = '')

    $c = $Session.Config
    $Session.StopRequested = $true
    $Session.State = 'Stopping'
    $p = $Session.Process
    if ($p) {
        try {
            if (-not $p.HasExited) {
                # Write the single byte 'q' directly (not through a text writer, which could prepend a byte-order mark).
                $p.StandardInput.BaseStream.Write([byte[]]@(113), 0, 1)
                $p.StandardInput.BaseStream.Flush()
                if (-not $p.WaitForExit($c.StopWaitSeconds * 1000)) {
                    Add-SessionEvent $Session 'Warn' 'ffmpeg did not stop in time; ending it.'
                    try { $p.Kill() } catch { }
                    [void]$p.WaitForExit(5000)
                }
            }
        }
        catch {
            # Writing to a process that has just exited throws; the process is gone, which is what we wanted.
            try { if (-not $p.HasExited) { $p.Kill() } } catch { }
        }
        try { $p.Dispose() } catch { }
        $Session.Process = $null
    }
    # Everything is finished now, so nothing is excluded from the final move.
    $moved = @(Move-FinishedParts -StagingDir $c.StagingDir -DestinationDir $c.DestinationDir)
    $Session.MovedCount += @($moved | Where-Object { $_.Moved }).Count
    $failed = @($moved | Where-Object { -not $_.Moved })
    if ($failed.Count -gt 0) {
        Add-SessionEvent $Session 'Warn' "$($failed.Count) file(s) could not be moved and were kept in $($c.StagingDir)."
    }
    $Session.StoppedAt = Get-Date
    $Session.State = 'Stopped'
    # A normal stop clears the banner; an automatic stop (disk full) passes its message so the
    # volunteer still sees WHY recording ended after the window refreshes.
    $Session.Banner = $Banner
    Add-SessionEvent $Session 'Info' 'Recording stopped.'
}

function Get-SessionStatus {
    <#
    .SYNOPSIS
        Summarises a session for the window: State, Elapsed, CurrentFile, PartCount, Banner, Warnings.
    .DESCRIPTION
        A read-only snapshot so the window never has to look inside the session hashtable.
    #>
    param([Parameter(Mandatory = $true)]$Session)

    $c = $Session.Config
    $parts = @()
    if ($Session.Prefix -and (Test-Path -LiteralPath $c.StagingDir)) {
        $parts = @(Get-ChildItem -LiteralPath $c.StagingDir -Filter "$($Session.Prefix)_part*.mkv" -File -ErrorAction SilentlyContinue | Sort-Object Name)
    }
    $end = if ($Session.StoppedAt) { $Session.StoppedAt } else { Get-Date }
    $elapsed = if ($Session.StartedAt) { $end - $Session.StartedAt } else { [TimeSpan]::Zero }
    $banner = $Session.Banner
    if (-not $banner -and $Session.State -eq 'CameraLost') { $banner = 'CAMERA LOST - NOT RECORDING' }

    return [pscustomobject]@{
        State = $Session.State
        Elapsed = $elapsed
        CurrentFile = if ($parts.Count -gt 0) { $parts[-1].Name } else { '' }
        PartCount = $parts.Count + $Session.MovedCount
        Banner = $banner
        Warnings = @($Session.Warnings)
    }
}

function Get-SessionPartFiles {
    <#
    .SYNOPSIS
        Lists this session's part files still in staging as objects with Number and File, sorted by Number.
    .DESCRIPTION
        Part numbers come from the file names (<prefix>_partNN.mkv). Files already moved to the
        destination are not listed, which is why the session also remembers MaxPartSeen.
    #>
    param($Session)
    $c = $Session.Config
    if (-not $Session.Prefix -or -not $c.StagingDir -or -not (Test-Path -LiteralPath $c.StagingDir)) { return @() }
    $out = foreach ($f in Get-ChildItem -LiteralPath $c.StagingDir -Filter "$($Session.Prefix)_part*.mkv" -File -ErrorAction SilentlyContinue) {
        if ($f.Name -match '_part(\d+)\.mkv$') { [pscustomobject]@{ Number = [int]$Matches[1]; File = $f } }
    }
    return @($out | Sort-Object Number)
}

function Test-PartStalled {
    <#
    .SYNOPSIS
        True when the newest part has not grown for StallSeconds.
    .DESCRIPTION
        Samples is the history of {Time; Length} for the newest part. A camera that is still
        "connected" but sends nothing (Wi-Fi dropped without closing the socket) leaves ffmpeg
        waiting forever; this is how the recorder notices and restarts it. We look at the run
        of identical sizes at the END of the history, so one burst of growth resets the clock.
    #>
    param([object[]]$Samples = @(), [datetime]$Now = (Get-Date), [int]$StallSeconds = 15)
    if (@($Samples).Count -eq 0) { return $false }
    $last = $Samples[-1]
    $since = $last.Time
    for ($i = @($Samples).Count - 2; $i -ge 0; $i--) {
        if ($Samples[$i].Length -ne $last.Length) { break }
        $since = $Samples[$i].Time
    }
    return (($Now - $since).TotalSeconds -ge $StallSeconds)
}

function Set-SessionState {
    <#
    .SYNOPSIS
        Changes a session's State and records an event only when it really changed.
    .DESCRIPTION
        The tick runs every second; without this check the event list (and the log file)
        would fill with one identical "Reconnecting" line per second during an outage.
    #>
    param($Session, [string]$State, [string]$Text)
    if ($Session.State -ne $State) {
        $Session.State = $State
        if ($Text) { Add-SessionEvent $Session 'Info' $Text }
    }
}

function Invoke-RecorderTick {
    <#
    .SYNOPSIS
        One supervision step; the window calls this about once a second. Returns the new State.
    .DESCRIPTION
        Each tick: (1) notice that ffmpeg exited or stalled, (2) restart it every RetrySeconds
        (continuing part numbers), (3) decide Recording / Reconnecting / CameraLost, (4) move
        finished parts to the cloud folder, (5) check free disk space.
        It NEVER throws: an exception inside a timer callback would pop up an error box in
        front of a volunteer mid-service, so everything is caught, logged, and the next
        tick simply tries again.
        Known cost: moving a finished part is a file copy done inside the tick, so the window
        can pause for a few seconds while a part uploads to the local cloud folder. ffmpeg is a
        separate process and keeps recording during that pause.
    #>
    param([Parameter(Mandatory = $true)]$Session, [datetime]$Now = (Get-Date))

    try {
        if ($Session.State -notin 'Recording', 'Reconnecting', 'CameraLost') { return $Session.State }
        $c = $Session.Config

        # Remember the highest part number ever seen so restarts never reuse a number, even
        # after earlier parts were moved out of staging.
        $parts = @(Get-SessionPartFiles -Session $Session)
        if ($parts.Count -gt 0) { $Session.MaxPartSeen = [Math]::Max($Session.MaxPartSeen, $parts[-1].Number) }

        # --- (1) is ffmpeg alive, and is its file growing? -----------------------------------
        $p = $Session.Process
        if ($p -and -not $p.HasExited) {
            # "Length" is how much video ffmpeg reports having written (see PulpitStderrPump), not
            # the file size, which lags behind because the muxer buffers whole clusters.
            $len = if ($Session.Pump) { $Session.Pump.GetOutTimeUs() } else { -1 }
            $prev = if ($Session.Samples.Count -gt 0) { $Session.Samples[$Session.Samples.Count - 1].Length } else { $null }
            if ($len -gt 0 -and $prev -ne $len) { $Session.LastGrowthAt = $Now }
            [void]$Session.Samples.Add([pscustomobject]@{ Time = $Now; Length = $len })
            while ($Session.Samples.Count -gt 120) { $Session.Samples.RemoveAt(0) }

            if (Test-PartStalled -Samples @($Session.Samples) -Now $Now -StallSeconds $c.StallSeconds) {
                Add-SessionEvent $Session 'Warn' "No new video for $($c.StallSeconds) seconds; restarting the recorder."
                try { $p.Kill() } catch { }
                [void]$p.WaitForExit(3000)
            }
        }
        $p = $Session.Process
        if ($p -and $p.HasExited) {
            # WaitForExit() with no timeout also waits until the redirected stderr has been fully
            # delivered to the pump, so the last error lines are certain to be there to read.
            try { [void]$p.WaitForExit() } catch { }
            $tail = ''
            if ($Session.Pump) { $tail = (@($Session.Pump.Lines.ToArray()) | Select-Object -Last 2) -join ' | ' }
            Add-SessionEvent $Session 'Warn' "ffmpeg stopped (code $($p.ExitCode)). $tail"
            # An ffmpeg older than 4.4 does not know the -stats_period option we pass, so it quits
            # instantly every time. Left alone that would look exactly like a lost camera, and a
            # volunteer could never work out why. Say what is really wrong.
            if ($tail -match 'Unrecognized option|Option not found') {
                $Session.Banner = 'This ffmpeg is too old - open Setup and install a newer ffmpeg'
                Add-SessionEvent $Session 'Error' 'ffmpeg rejected our options; it is older than 4.4.'
            }
            try { $p.Dispose() } catch { }
            $Session.Process = $null
            if (-not $Session.LostSince) { $Session.LostSince = if ($Session.LastGrowthAt) { $Session.LastGrowthAt } else { $Now } }
        }

        # --- (2) restart, retrying every RetrySeconds ----------------------------------------
        if (-not $Session.Process) {
            $due = (-not $Session.LastLaunchAt) -or (($Now - $Session.LastLaunchAt).TotalSeconds -ge $c.RetrySeconds)
            if ($due) {
                $Session.NextPart = [Math]::Max($Session.MaxPartSeen, 0) + 1
                try { Start-FfmpegProcess -Session $Session }
                catch {
                    $Session.LastLaunchAt = $Now
                    Add-SessionEvent $Session 'Error' "Could not start ffmpeg: $($_.Exception.Message)"
                }
            }
        }

        # --- (3) decide the state -------------------------------------------------------------
        $alive = $Session.Process -and -not $Session.Process.HasExited
        # Flowing = ffmpeg is running AND has written some video since this launch.
        $flowing = $alive -and $Session.Pump -and ($Session.Pump.GetOutTimeUs() -gt 0)
        if ($flowing) {
            if ($Session.State -ne 'Recording') { Add-SessionEvent $Session 'Info' 'Camera is back; recording.' }
            $Session.State = 'Recording'
            $Session.LostSince = $null
        }
        elseif ($Session.State -eq 'Recording' -and $alive -and -not $Session.LostSince -and $Session.LastLaunchAt -and ($Now - $Session.LastLaunchAt).TotalSeconds -lt 10) {
            # Startup grace: ffmpeg needs a few seconds to connect before the first byte is
            # written, and showing "Reconnecting" for a healthy start would alarm the volunteer.
            # It applies only to a FIRST launch: any exit or stall sets LostSince above, so a
            # restart is always reported honestly as Reconnecting.
        }
        else {
            if (-not $Session.LostSince) { $Session.LostSince = if ($Session.LastGrowthAt) { $Session.LastGrowthAt } else { $Now } }
            if (($Now - $Session.LostSince).TotalSeconds -ge $c.LostBannerSeconds) {
                Set-SessionState $Session 'CameraLost' 'Camera not found; NOT recording.'
            }
            else { Set-SessionState $Session 'Reconnecting' 'Connection lost; trying to reconnect.' }
        }

        # --- (4) move finished parts ----------------------------------------------------------
        if (-not $Session.NextMoveAt -or $Now -ge $Session.NextMoveAt) {
            # Never touch the part ffmpeg is writing (the highest number while it is alive), and
            # never touch files from other sessions: those are offered to the user at startup.
            $exclude = @()
            if ($c.StagingDir -and (Test-Path -LiteralPath $c.StagingDir)) {
                $exclude += @(Get-ChildItem -LiteralPath $c.StagingDir -Filter '*.mkv' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -notlike "$($Session.Prefix)_part*" } | ForEach-Object { $_.Name })
            }
            if ($alive -and $parts.Count -gt 0) { $exclude += $parts[-1].File.Name }
            $moved = @(Move-FinishedParts -StagingDir $c.StagingDir -DestinationDir $c.DestinationDir -ExcludeNames $exclude)
            $Session.MovedCount += @($moved | Where-Object { $_.Moved }).Count
            $failed = @($moved | Where-Object { -not $_.Moved })
            if ($failed.Count -gt 0) {
                Add-SessionEvent $Session 'Warn' "$($failed.Count) finished file(s) could not be moved yet: $($failed[0].Error)"
                $Session.NextMoveAt = $Now.AddSeconds(30)       # back off so a locked file does not stall every tick
            }
            else { $Session.NextMoveAt = $Now.AddSeconds(5) }
        }

        # --- (5) disk space -------------------------------------------------------------------
        if (-not $Session.LastDiskCheckAt -or ($Now - $Session.LastDiskCheckAt).TotalSeconds -ge 10) {
            $Session.LastDiskCheckAt = $Now
            $free = [double](& $c.GetFreeGb $c.StagingDir)
            if ($free -lt $c.StopGb) {
                Add-SessionEvent $Session 'Error' ("Disk almost full ({0:N1} GB free); stopping." -f $free)
                Stop-RecorderSession -Session $Session -Banner 'Disk full - recording stopped'
            }
            elseif ($free -lt $c.WarnGb -and -not $Session.WarnedLowDisk) {
                $Session.WarnedLowDisk = $true
                [void]$Session.Warnings.Add(("Low disk space: {0:N1} GB free" -f $free))
                Add-SessionEvent $Session 'Warn' ("Low disk space: {0:N1} GB free" -f $free)
            }
        }
    }
    catch {
        # A tick must never throw (see .DESCRIPTION). Log it and let the next tick retry.
        try { Add-SessionEvent $Session 'Error' "Supervisor error: $($_.Exception.Message)" } catch { }
    }
    return $Session.State
}

Export-ModuleMember -Function New-FfmpegArguments, New-RecordingPrefix, New-RecorderSession, Start-RecorderSession, Stop-RecorderSession, Get-SessionStatus, Add-SessionEvent, Start-FfmpegProcess, Get-FreeGbForPath, Invoke-RecorderTick, Test-PartStalled, Get-SessionPartFiles
