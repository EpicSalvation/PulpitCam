# Camera.psm1 -- the "Check camera" step (design section 7.2a).
#
# WHY IT EXISTS: before anyone presses Start, we want proof that the camera is reachable,
# that it is sending video, and that it is sending SOUND (a sermon with no audio is
# worthless). The check also grabs one still picture so the volunteer can see it is the
# right camera pointed at the right place. Doing this up front means a wrong address never
# produces an empty recording file on a Sunday morning.
#
# WHAT IT DOES NOT DO: it never shows live video. Decoding video continuously would cost
# the old, cheap PCs this app targets more CPU than recording itself. One still frame costs
# almost nothing.

# Proc.psm1 runs ffprobe/ffmpeg with correct quoting and a time limit; Ffmpeg.psm1 finds ffprobe.
# They are normally imported by PulpitCam.ps1 first; this keeps the module usable on its own.
if (-not (Get-Command Invoke-Tool -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $PSScriptRoot 'Proc.psm1') }
if (-not (Get-Command Get-FfprobePath -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $PSScriptRoot 'Ffmpeg.psm1') }

function ConvertTo-CameraReason {
    <#
    .SYNOPSIS
        Turns ffprobe/ffmpeg error text into one of a few simple reason codes.
    .DESCRIPTION
        The tools' own messages are technical and vary between versions. The window needs
        only a handful of categories, each with a plain-language message, so this maps the
        text we have seen onto: AuthFailed, Timeout, NoVideo, or Unreachable (the default,
        because "can't reach it" is the most likely thing for any unexpected error).
    #>
    param([string]$StderrText)

    if ($StderrText -match '401|403|Unauthorized|Forbidden') { return 'AuthFailed' }
    # Checked BEFORE the timeout test on purpose: ffmpeg's refusal message quotes the URL it tried,
    # "Connection to tcp://10.0.0.5:554?timeout=0 failed: Connection refused", and that "timeout="
    # used to be read as a timeout, so a wrong IP or a camera with RTSP switched off got the
    # "did not answer in time" message instead of "can't reach it, check the IP address".
    if ($StderrText -match 'Connection refused|No route to host|Network is unreachable|Name or service not known|No such host') { return 'Unreachable' }
    # "timeout" only as a word on its own, never as the "timeout=" URL option mentioned above.
    # (PowerShell's -match ignores letter case, so this also matches "Timeout" and "TIMEOUT".)
    if ($StderrText -match 'timed out|\btimeout\b(?!=)') { return 'Timeout' }
    if ($StderrText -match 'Invalid data found|moov atom not found|could not find codec') { return 'NoVideo' }
    return 'Unreachable'
}

function Get-CameraMessage {
    <#
    .SYNOPSIS
        Returns the plain-language sentence (plus one thing to try) for a reason code.
    .DESCRIPTION
        Every message names a likely fix, because the person reading it is a volunteer, not
        a technician. None of them ever include the camera address, so a password inside it
        can never leak onto the screen.
    #>
    param([string]$Reason)

    switch ($Reason) {
        'AuthFailed' { return "The camera did not accept the username or password. Check them in PulpitCam's settings and in the NearStream app." }
        'Timeout'    { return "The camera did not answer in time. Check that it is on and in range of the Wi-Fi, and that the IP address is right." }
        'NoVideo'    { return "Connected, but no usable video came through. In the NearStream app, make sure the RTSP stream is turned on." }
        default      { return "Can't reach the camera. Is it on and on the same Wi-Fi? Make sure the RTSP stream is turned on in the NearStream app, and check the camera's IP address - it may have changed." }
    }
}

function Test-CameraStream {
    <#
    .SYNOPSIS
        Opens the camera stream briefly, reports what is in it, and saves one still picture.
    .DESCRIPTION
        Step 1 asks ffprobe what streams exist (video codec, size, whether audio is present).
        Step 2 asks ffmpeg for a single frame, saved as a JPEG at -StillPath. Both steps
        have a hard time limit (-TimeoutSec each) so a camera that connects and then goes
        silent cannot freeze the window. The result object always has the same shape so the
        window can show it without special cases: Ok, Reason, Message, Codec, Width, Height,
        HasAudio, StillPath. The -Url may be an rtsp:// address or, for tests, a local file.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FfmpegPath,
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$StillPath,
        [int]$TimeoutSec = 10
    )

    $fail = {
        param($reason, $detail)
        # The technical detail goes to the log (credentials masked there); the screen gets the plain message.
        if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log -Level Warn -Message "Camera check failed ($reason): $detail" }
        [pscustomobject]@{ Ok = $false; Reason = $reason; Message = (Get-CameraMessage $reason)
                           Codec = ''; Width = 0; Height = 0; HasAudio = $false; StillPath = '' }
    }

    # RTSP over TCP is far more reliable than UDP on busy Wi-Fi; it only applies to rtsp:// inputs.
    $input = @('-i', $Url)
    if ($Url -match '^rtsp://') { $input = @('-rtsp_transport', 'tcp') + $input }

    # --- Step 1: what is in the stream?
    $probe = Invoke-Tool -Path (Get-FfprobePath -FfmpegPath $FfmpegPath) -TimeoutSec $TimeoutSec `
        -Arguments (@('-v', 'error', '-show_streams', '-of', 'json') + $input)
    if ($probe.TimedOut) { return (& $fail 'Timeout' 'ffprobe timed out') }
    if ($probe.ExitCode -ne 0) { return (& $fail (ConvertTo-CameraReason -StderrText $probe.StdErr) $probe.StdErr.Trim()) }

    try { $streams = @(($probe.StdOut | ConvertFrom-Json).streams) }
    catch { return (& $fail 'NoVideo' 'ffprobe output was not readable') }
    $video = $streams | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1
    if (-not $video) { return (& $fail 'NoVideo' 'no video stream present') }
    $hasAudio = [bool]($streams | Where-Object { $_.codec_type -eq 'audio' })

    # --- Step 2: one still frame, so a human can confirm it is the right camera.
    if (Test-Path -LiteralPath $StillPath) { Remove-Item -LiteralPath $StillPath -Force -ErrorAction SilentlyContinue }
    $still = Invoke-Tool -Path $FfmpegPath -TimeoutSec $TimeoutSec `
        -Arguments (@('-v', 'error', '-y') + $input + @('-frames:v', '1', '-an', '-q:v', '3', '-update', '1', $StillPath))
    if ($still.TimedOut -or $still.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $StillPath) -or (Get-Item -LiteralPath $StillPath).Length -eq 0) {
        return (& $fail 'NoVideo' "could not decode a picture: $($still.StdErr.Trim())")
    }

    return [pscustomobject]@{
        Ok = $true; Reason = ''; Message = 'Camera is working.'
        Codec = "$($video.codec_name)"; Width = [int]$video.width; Height = [int]$video.height
        HasAudio = $hasAudio; StillPath = $StillPath
    }
}

Export-ModuleMember -Function Test-CameraStream, ConvertTo-CameraReason
