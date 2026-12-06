# Mover.psm1 -- moves finished recordings from local staging into the chosen (cloud) folder.
#
# WHY IT EXISTS (design section 7.4): the camera is recorded into a LOCAL staging folder,
# never straight into OneDrive/Dropbox. A sync app would start uploading a file while it is
# still being written, wasting bandwidth and fighting over the file. Instead, each part is
# moved to the synced folder only once it is finished, so the sync app sees one complete
# file appear.
#
# THE GOLDEN RULE: a recording is never lost. The staging copy is removed ONLY after the
# copy in the destination has been verified to be the same size. If anything goes wrong
# (folder missing, OneDrive signed out, file briefly locked) the file simply stays in
# staging and is tried again later, including on the next launch of the app.

function Write-MoverLog {
    <#
    .SYNOPSIS
        Logs a message if the Logging module is loaded; otherwise does nothing.
    .DESCRIPTION
        This module must work on its own (and be testable on its own), so it cannot assume
        Write-Log exists.
    #>
    param([string]$Level, [string]$Message)
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log -Level $Level -Message $Message }
}

function Get-LeftoverParts {
    <#
    .SYNOPSIS
        Lists the recording files currently sitting in the staging folder.
    .DESCRIPTION
        At startup the app calls this to find parts that were never moved (a crash, a power
        cut, or a cloud folder that was unavailable last time) so it can offer to move them.
    #>
    param([Parameter(Mandatory = $true)][string]$StagingDir)
    if (-not (Test-Path -LiteralPath $StagingDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $StagingDir -Filter '*.mkv' -File | Sort-Object Name)
}

function Get-FreeTargetPath {
    <#
    .SYNOPSIS
        Picks the destination file path, never one that would overwrite a different file.
    .DESCRIPTION
        Returns a hashtable: Path (where to put the file) and AlreadyThere (true when an
        identical file is already at the natural name, so no copy is needed). A different
        file with the same name is never overwritten: the new one gets a "-1", "-2" ... suffix.
        Identical is decided by size, then by SHA-256 only when the sizes match (hashing a
        multi-gigabyte file is slow, so it is saved for this rare case).
    #>
    param([System.IO.FileInfo]$Source, [string]$DestinationDir)

    $name = $Source.Name
    $candidate = Join-Path $DestinationDir $name
    $n = 0
    while (Test-Path -LiteralPath $candidate) {
        $existing = Get-Item -LiteralPath $candidate
        if ($existing.Length -eq $Source.Length) {
            $same = ((Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $Source.FullName -Algorithm SHA256).Hash)
            if ($same) { return @{ Path = $candidate; AlreadyThere = $true } }
        }
        $n++
        $candidate = Join-Path $DestinationDir ("{0}-{1}{2}" -f [System.IO.Path]::GetFileNameWithoutExtension($name), $n, [System.IO.Path]::GetExtension($name))
    }
    return @{ Path = $candidate; AlreadyThere = $false }
}

function Move-OnePart {
    <#
    .SYNOPSIS
        Moves one file with retries; returns a Name/Moved/Error result.
    .DESCRIPTION
        Copy to "<name>.partial" in the destination, check the size matches, rename it into
        place, and only THEN delete the staging copy. The ".partial" name keeps a half-copied
        file from ever looking like a finished recording. A file that is briefly locked (for
        example by antivirus scanning it) is retried a few times before giving up.
    #>
    param([System.IO.FileInfo]$File, [string]$DestinationDir, [int]$RetryCount, [int]$RetryDelayMs)

    $lastError = ''
    for ($attempt = 1; $attempt -le [Math]::Max(1, $RetryCount); $attempt++) {
        $partial = $null
        try {
            if (-not (Test-Path -LiteralPath $DestinationDir)) {
                New-Item -ItemType Directory -Path $DestinationDir -Force -ErrorAction Stop | Out-Null
            }
            $target = Get-FreeTargetPath -Source $File -DestinationDir $DestinationDir
            if (-not $target.AlreadyThere) {
                $partial = "$($target.Path).partial"
                Copy-Item -LiteralPath $File.FullName -Destination $partial -Force -ErrorAction Stop
                if ((Get-Item -LiteralPath $partial).Length -ne $File.Length) { throw 'copy was not the same size as the original' }
                Move-Item -LiteralPath $partial -Destination $target.Path -ErrorAction Stop
                $partial = $null
            }
            # Only now, with a verified copy in place, is it safe to let go of the staging file.
            Remove-Item -LiteralPath $File.FullName -Force -ErrorAction Stop
            Write-MoverLog 'Info' "Moved $($File.Name) to $($target.Path)"
            return [pscustomobject]@{ Name = $File.Name; Moved = $true; Error = ''; Destination = $target.Path }
        }
        catch {
            $lastError = $_.Exception.Message
            if ($partial -and (Test-Path -LiteralPath $partial)) { Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue }
            if ($attempt -lt $RetryCount) { Start-Sleep -Milliseconds $RetryDelayMs }
        }
    }
    Write-MoverLog 'Warn' "Could not move $($File.Name); it stays in staging. $lastError"
    return [pscustomobject]@{ Name = $File.Name; Moved = $false; Error = $lastError; Destination = '' }
}

function Move-FinishedParts {
    <#
    .SYNOPSIS
        Moves every finished recording part from staging to the destination folder.
    .DESCRIPTION
        -ExcludeNames lists files that must not be touched yet (the part ffmpeg is still
        writing). Never throws: a destination that is missing, offline or unwritable just
        produces Moved = $false results and leaves the files safely in staging for the next
        attempt. Returns one result per file it tried.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$StagingDir,
        [Parameter(Mandatory = $true)][string]$DestinationDir,
        [string[]]$ExcludeNames = @(),
        [int]$RetryCount = 3,
        [int]$RetryDelayMs = 500
    )
    $results = New-Object System.Collections.ArrayList
    foreach ($file in (Get-LeftoverParts -StagingDir $StagingDir)) {
        if ($ExcludeNames -contains $file.Name) { continue }
        [void]$results.Add((Move-OnePart -File $file -DestinationDir $DestinationDir -RetryCount $RetryCount -RetryDelayMs $RetryDelayMs))
    }
    return $results.ToArray()
}

Export-ModuleMember -Function Move-FinishedParts, Get-LeftoverParts
