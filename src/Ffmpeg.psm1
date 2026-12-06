# Ffmpeg.psm1 -- finds ffmpeg on this PC, or downloads and installs it safely.
#
# WHY IT EXISTS: ffmpeg is the program that actually records the camera. Church PCs will
# not have it, and asking a volunteer to install it by hand is a non-starter, so the
# first-run wizard offers a button that does it for them. This module is the code behind
# that button, plus the "is it already there?" check the app runs at every start.
#
# SAFETY RULES: (1) nothing needs administrator rights -- everything goes in the app's
# own folder; (2) only the pinned download (FfmpegPin.psd1) is accepted, and it is checked
# against its SHA-256 fingerprint before anything is unpacked; (3) a failed or tampered
# download is thrown away completely and never replaces a working install.

function Get-FfmpegPin {
    <#
    .SYNOPSIS
        Returns the pinned ffmpeg download details (Url, Sha256, Version).
    .DESCRIPTION
        The pin lives in a small data file next to this module so that updating ffmpeg
        means editing one obvious file, not hunting through code.
    #>
    param([string]$Path = (Join-Path $PSScriptRoot 'FfmpegPin.psd1'))
    return (Import-PowerShellDataFile -LiteralPath $Path)
}

function Find-Ffmpeg {
    <#
    .SYNOPSIS
        Returns the full path to ffmpeg if it can be found, otherwise $null.
    .DESCRIPTION
        Looks in the app's own ffmpeg folder first (the copy this app installed, so it is
        the version we tested with), then on the Windows PATH (a copy the tech person
        installed themselves). Returning $null is what makes the wizard show its
        "Set up ffmpeg" button.
    #>
    param([Parameter(Mandatory = $true)][string]$AppDir)

    $own = Join-Path $AppDir 'ffmpeg/ffmpeg.exe'
    if (Test-Path -LiteralPath $own) { return $own }

    $onPath = Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($onPath) { return $onPath.Source }
    return $null
}

function Get-FfprobePath {
    <#
    .SYNOPSIS
        Returns the path of the ffprobe program that sits next to a given ffmpeg.
    .DESCRIPTION
        ffprobe (which reports what is inside a video stream) always ships in the same folder
        as ffmpeg, with the same extension, so it can be derived instead of asked for.
    #>
    param([Parameter(Mandatory = $true)][string]$FfmpegPath)

    $dir = [System.IO.Path]::GetDirectoryName($FfmpegPath)
    $leaf = [System.IO.Path]::GetFileName($FfmpegPath) -replace '^ffmpeg', 'ffprobe'
    return (Join-Path $dir $leaf)
}

function Test-FileSha256 {
    <#
    .SYNOPSIS
        True when a file's SHA-256 fingerprint equals the expected value.
    .DESCRIPTION
        Hash text is compared ignoring letter case, because publishers write the same hash
        in upper or lower case.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Expected
    )
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    return ($actual -ieq $Expected.Trim())
}

function Save-UrlToFile {
    <#
    .SYNOPSIS
        Downloads a URL to a file, reporting percentage progress as it goes.
    .DESCRIPTION
        Uses a plain streamed copy instead of Invoke-WebRequest because, in Windows
        PowerShell 5.1, Invoke-WebRequest's built-in progress bar makes large downloads many
        times slower. It runs on the caller's thread, so the window stays responsive only
        if the -OnProgress handler pumps UI events (the GUI's handler does).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Path,
        [scriptblock]$OnProgress
    )
    # Windows PowerShell 5.1 defaults to old TLS versions that modern download sites reject.
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

    $response = $null; $in = $null; $out = $null
    try {
        $request = [System.Net.WebRequest]::Create($Url)
        $response = $request.GetResponse()
        $total = $response.ContentLength
        $in = $response.GetResponseStream()
        $out = [System.IO.File]::Create($Path)
        $buffer = New-Object byte[] 81920
        $done = 0
        while (($n = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $out.Write($buffer, 0, $n)
            $done += $n
            if ($OnProgress) {
                $pct = if ($total -gt 0) { [int](100 * $done / $total) } else { -1 }   # -1 = size unknown
                & $OnProgress $pct
            }
        }
        if ($OnProgress) { & $OnProgress 100 }
    }
    finally {
        if ($out) { $out.Dispose() }
        if ($in) { $in.Dispose() }
        if ($response) { $response.Dispose() }
    }
}

function Expand-FfmpegZip {
    <#
    .SYNOPSIS
        Pulls just ffmpeg.exe and ffprobe.exe out of the downloaded zip, flat, into a folder.
    .DESCRIPTION
        Reads only the two files we need, by name, instead of extracting the whole archive.
        That is faster (the full zip holds many extra files) and it means a malicious zip
        entry with a path like ..\..\something cannot write outside our folder: we never
        use the entry's own path, only its file name, and only for these two names.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [Parameter(Mandatory = $true)][string]$Destination
    )
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            if ($entry.FullName -imatch '(^|/)bin/(ffmpeg|ffprobe)\.exe$') {
                $target = Join-Path $Destination $entry.Name
                $s = $entry.Open()
                try {
                    $f = [System.IO.File]::Create($target)
                    try { $s.CopyTo($f) } finally { $f.Dispose() }
                }
                finally { $s.Dispose() }
            }
        }
    }
    finally { $zip.Dispose() }
}

function Install-Ffmpeg {
    <#
    .SYNOPSIS
        Downloads, verifies and installs ffmpeg into the app folder; returns the ffmpeg.exe path.
    .DESCRIPTION
        Order matters: download into a scratch folder, check the SHA-256 fingerprint, only
        then unpack, and only then swap the result into <AppDir>\ffmpeg. Any failure along
        the way deletes the scratch folder and leaves any previous working install
        untouched. It refuses to start at all if no fingerprint is pinned, because
        installing an unverified download is exactly what the pin exists to prevent.
        Error messages are written for the volunteer reading them on screen.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$AppDir,
        [Parameter(Mandatory = $true)][string]$Url,
        [string]$Sha256,
        [scriptblock]$OnProgress
    )

    if ($Sha256 -notmatch '^[0-9A-Fa-f]{64}$') {
        throw 'ffmpeg setup is not ready: no checksum has been pinned in FfmpegPin.psd1. Ask the person who installed PulpitCam to finish setup, or choose an existing ffmpeg.exe.'
    }

    $work = Join-Path $AppDir '_download'
    $final = Join-Path $AppDir 'ffmpeg'
    try {
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $zip = Join-Path $work 'ffmpeg.zip'

        try { Save-UrlToFile -Url $Url -Path $zip -OnProgress $OnProgress }
        catch { throw "Could not download ffmpeg. Check that this PC is connected to the internet, then try again. ($($_.Exception.Message))" }

        if (-not (Test-FileSha256 -Path $zip -Expected $Sha256)) {
            throw 'The ffmpeg download did not match its expected checksum, so it was discarded. Try again, or choose an ffmpeg.exe you already have.'
        }

        $new = Join-Path $work 'new'
        Expand-FfmpegZip -ZipPath $zip -Destination $new
        foreach ($name in 'ffmpeg.exe', 'ffprobe.exe') {
            if (-not (Test-Path -LiteralPath (Join-Path $new $name))) { throw "The ffmpeg download was missing $name, so it was discarded." }
        }

        # Swap in the new copy, keeping the old one aside until the move has worked.
        $old = Join-Path $AppDir 'ffmpeg.old'
        if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Recurse -Force }
        if (Test-Path -LiteralPath $final) { Move-Item -LiteralPath $final -Destination $old }
        try { Move-Item -LiteralPath $new -Destination $final }
        catch {
            if (Test-Path -LiteralPath $old) { Move-Item -LiteralPath $old -Destination $final }   # put the old one back
            throw
        }
        if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Recurse -Force }
        return (Join-Path $final 'ffmpeg.exe')
    }
    finally {
        # Whatever happened, never leave the scratch folder (and its big zip) behind.
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Export-ModuleMember -Function Get-FfmpegPin, Find-Ffmpeg, Get-FfprobePath, Test-FileSha256, Install-Ffmpeg
