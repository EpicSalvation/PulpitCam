# Windows.psm1 -- the few places PulpitCam has to talk to Windows itself.
#
# WHY A SEPARATE FILE: everything here is a Windows-only API (keep-awake, a per-user "only one
# copy" lock, a warning sound). Isolating them means (a) the rest of the app has no Windows-only
# calls to guard, and (b) every function here is written to be HARMLESS elsewhere -- it returns
# a safe value instead of throwing -- so the whole app can still be imported and tested on Linux.

# Is this Windows? [Environment]::OSVersion works on Windows PowerShell 5.1, where the
# automatic IsWindows variable does not exist, so it is the portable check (see the plan's constraints).
function Test-IsWindows {
    <#
    .SYNOPSIS
        True when running on Windows.
    .DESCRIPTION
        The automatic IsWindows variable only exists in PowerShell 6+, and PulpitCam must run on the Windows
        PowerShell 5.1 that ships with every Windows PC, so we ask .NET directly.
    #>
    return ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT)
}

# SetThreadExecutionState tells Windows "do not go to sleep, a program is working". Without it
# an old laptop's power plan can put the PC to sleep 15 minutes into a sermon and silently end
# the recording. It is compiled once, and only on Windows, because kernel32 does not exist elsewhere.
$script:NativeReady = $false
if (Test-IsWindows) {
    try {
        if (-not ('PulpitNative' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class PulpitNative
{
    [DllImport("kernel32.dll")]
    public static extern uint SetThreadExecutionState(uint esFlags);
}
"@
        }
        $script:NativeReady = $true
    }
    catch { $script:NativeReady = $false }
}

function Set-KeepAwake {
    <#
    .SYNOPSIS
        Keeps Windows from going to sleep (-On $true) or lets it sleep normally again (-On $false).
    .DESCRIPTION
        Uses ES_CONTINUOUS (0x80000000) plus ES_SYSTEM_REQUIRED (0x1). The setting belongs to the
        THREAD that makes the call and lasts until that thread says otherwise, so the window calls
        this from its own UI thread every time recording starts or stops. The screen may still turn
        off; only the system sleep is blocked, which saves power and is all recording needs.
        Returns $true when Windows accepted the request, $false otherwise (including off Windows).
    #>
    param([Parameter(Mandatory = $true)][bool]$On)
    if (-not $script:NativeReady) { return $false }
    try {
        $continuous = [uint32]2147483648     # ES_CONTINUOUS = 0x80000000
        $systemRequired = [uint32]1          # ES_SYSTEM_REQUIRED
        $flags = if ($On) { $continuous -bor $systemRequired } else { $continuous }
        return ([PulpitNative]::SetThreadExecutionState($flags) -ne 0)
    }
    catch { return $false }
}

function Enter-SingleInstance {
    <#
    .SYNOPSIS
        Claims the "only one PulpitCam at a time" lock; returns $false if another copy already has it.
    .DESCRIPTION
        Two copies would fight over the same camera and the same staging folder, and a volunteer
        double-clicking the icon twice is very easy. The lock is a named mutex in the "Local\"
        namespace (one per signed-in user). It is held in a script variable for the life of the
        process so garbage collection cannot release it early. If anything goes wrong we return
        $true: failing to ENFORCE the rule must never stop the sermon being recorded.
    #>
    param([Parameter(Mandatory = $true)][string]$Name)
    try {
        $created = $false
        $mutex = New-Object System.Threading.Mutex($true, "Local\$Name", [ref]$created)
        if ($created) { $script:InstanceMutex = $mutex; return $true }
        try {
            # Someone else created it: it is only ours if they crashed and abandoned it.
            if ($mutex.WaitOne(0)) { $script:InstanceMutex = $mutex; return $true }
        }
        catch [System.Threading.AbandonedMutexException] { $script:InstanceMutex = $mutex; return $true }
        $mutex.Dispose()
        return $false
    }
    catch { return $true }
}

function Get-FreeSpaceGb {
    <#
    .SYNOPSIS
        Free space, in gigabytes, on the drive that holds Path.
    .DESCRIPTION
        If the drive cannot be measured the answer is "a huge number", never zero: a failure to
        MEASURE must not be mistaken for a full disk and make the app refuse or stop a recording.
    #>
    param([string]$Path)
    try {
        $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Path))
        return ([System.IO.DriveInfo]::new($root).AvailableFreeSpace / 1GB)
    }
    catch { return [double]::MaxValue }
}

function Show-AlertSound {
    <#
    .SYNOPSIS
        Plays an attention-getting sound (used once when the camera is lost).
    .DESCRIPTION
        Prefers Windows' own alarm sound file, played asynchronously so the window never
        freezes; falls back to the system "exclamation" beep. Does nothing off Windows.
    #>
    if (-not (Test-IsWindows)) { return }
    try {
        $wav = Join-Path ([Environment]::GetFolderPath('Windows')) 'Media\Alarm02.wav'
        if (Test-Path -LiteralPath $wav) {
            $player = New-Object System.Media.SoundPlayer($wav)
            $player.Play()                     # asynchronous: returns immediately
        }
        else { [System.Media.SystemSounds]::Exclamation.Play() }
    }
    catch { }                                  # a missing sound must never cause an error box
}

Export-ModuleMember -Function Test-IsWindows, Set-KeepAwake, Enter-SingleInstance, Get-FreeSpaceGb, Show-AlertSound
