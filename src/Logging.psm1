# Logging.psm1 -- the app's diary.
#
# WHY IT EXISTS: PulpitCam runs with its console window hidden, so when something goes
# wrong nobody can see an error message. Everything technical goes into a small daily
# log file instead, and the person-facing screens show only plain-language sentences
# (design section 7.6). The log is what a tech person reads when a Sunday goes wrong.
#
# THE ONE RULE: logging must NEVER be able to stop a recording. Every function here
# swallows its own errors. A full disk or a locked log file costs us a log line, not a sermon.

# Path of today's log file, or $null when logging could not be set up.
$script:LogFile = $null

function Initialize-Log {
    <#
    .SYNOPSIS
        Chooses the log folder, creates it, and deletes old log files.
    .DESCRIPTION
        Called once at startup. It points Write-Log at a file named for today's date, so
        each day gets its own small file and old days are easy to delete. It removes only
        files named pulpitcam-*.log that are older than KeepDays: the log folder is the
        one place this app deletes anything, and it must never be able to touch a
        recording. If the folder cannot be created, logging quietly switches to the console.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [int]$KeepDays = 30
    )
    try {
        if (-not (Test-Path -LiteralPath $Directory)) {
            New-Item -ItemType Directory -Path $Directory -Force -ErrorAction Stop | Out-Null
        }
        $script:LogFile = Join-Path $Directory ("pulpitcam-{0:yyyy-MM-dd}.log" -f (Get-Date))

        # Rotation: the name filter is deliberately narrow (see .DESCRIPTION).
        $cutoff = (Get-Date).AddDays(-$KeepDays)
        Get-ChildItem -LiteralPath $Directory -Filter 'pulpitcam-*.log' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $cutoff } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    }
    catch {
        # Could not create the folder: fall back to console-only logging.
        $script:LogFile = $null
    }
}

function Write-Log {
    <#
    .SYNOPSIS
        Appends one timestamped line to today's log file.
    .DESCRIPTION
        Never throws. Camera passwords are masked first, because the RTSP address (which
        contains the password when the camera needs one) is exactly the kind of text that
        gets logged by accident, and the log folder is readable by anyone using the PC.
        Falls back to Write-Host if the file cannot be written.
    #>
    param(
        [ValidateSet('Info', 'Warn', 'Error')][string]$Level = 'Info',
        [Parameter(Mandatory = $true)][string]$Message
    )
    try {
        # Turn  rtsp://user:password@host  into  rtsp://***@host  before anything is written.
        $safe = [regex]::Replace($Message, '(?<=://)[^/@\s]+@', '***@')
        $line = "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level, $safe
        if ($script:LogFile) {
            Add-Content -LiteralPath $script:LogFile -Value $line -ErrorAction Stop
        }
        else {
            Write-Host $line
        }
    }
    catch {
        # The log itself is broken (disk full, file locked). Try the console; ignore if even that fails.
        try { Write-Host "[log unavailable] $Message" } catch { }
    }
}

Export-ModuleMember -Function Initialize-Log, Write-Log
