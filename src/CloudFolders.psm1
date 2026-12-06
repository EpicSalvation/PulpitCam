# CloudFolders.psm1 -- finds the cloud-sync folders on this PC (OneDrive, Dropbox, ...).
#
# WHY IT EXISTS: the church wants recordings to upload without anyone doing anything.
# The simplest way to get that is to save into a folder that a sync app (OneDrive etc.)
# already watches. A non-technical person should not have to hunt for that folder, so the
# setup wizard asks this module "which cloud folders does this PC have?" and offers them
# as a list. It only looks in the DEFAULT places each service uses; anything unusual is
# covered by the wizard's "Choose a folder..." button.
#
# HOW IT IS TESTED: the real lookups need Windows (environment variables, registry, drive
# labels). Get-CloudFolders therefore accepts a -Probe hashtable of replaceable
# scriptblocks, so tests can describe a pretend PC. Real runs use Get-DefaultProbe.

function Write-CloudLog {
    <#
    .SYNOPSIS
        Logs a message if the Logging module is loaded; otherwise does nothing.
    .DESCRIPTION
        This module must work (and be testable) on its own, without Logging.psm1 being
        imported, so it cannot call Write-Log unconditionally.
    #>
    param([string]$Message)
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log -Level Warn -Message $Message }
}

function Get-DefaultProbe {
    <#
    .SYNOPSIS
        The real Windows lookups used when no test probe is supplied.
    .DESCRIPTION
        Five tiny "senses": read an environment variable, check a path exists, read a text
        file, read the registry, and list drive letters with their labels. Keeping them as
        scriptblocks in one table is what lets tests swap them for fakes.
    #>
    return @{
        Env            = { param($name) [Environment]::GetEnvironmentVariable($name) }
        Exists         = { param($path) $path -and (Test-Path -LiteralPath $path) }
        ReadText       = { param($path) if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw } }
        RegistryValues = {
            # Each signed-in OneDrive account has a sub-key with a UserFolder value.
            param($key)
            if (Test-Path -LiteralPath $key) {
                Get-ChildItem -LiteralPath $key | ForEach-Object { (Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue).UserFolder } | Where-Object { $_ }
            }
        }
        Drives         = {
            # Google Drive for desktop appears as a drive letter whose label is "Google Drive".
            [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady } |
                ForEach-Object { [pscustomobject]@{ Letter = $_.Name.Substring(0, 1); Label = $_.VolumeLabel } }
        }
    }
}

function Get-LeafName {
    <#
    .SYNOPSIS
        Returns the last part of a Windows-style path (works for either slash direction).
    .DESCRIPTION
        Split-Path -Leaf only understands the slash style of the OS it runs on, which would
        make this module untestable in the Linux build sandbox. A manual split works everywhere.
    #>
    param([string]$Path)
    return (($Path.TrimEnd('\', '/')) -split '[\\/]')[-1]
}

function Get-CloudFolders {
    <#
    .SYNOPSIS
        Returns the cloud-sync folders found on this PC, as Name/Path objects.
    .DESCRIPTION
        Checks OneDrive (business and personal), Dropbox, Google Drive, iCloud Drive and Box
        in their default locations and returns only folders that actually exist. Each
        provider is checked inside its own try/catch: a malformed Dropbox file or an
        unreadable registry key must not hide the OneDrive folder the church actually uses.
        A folder reported by several sources (for example %OneDrive% and the registry) is
        listed once, under the first, most specific name found.
    #>
    param([hashtable]$Probe = @{})

    # Start from the real senses and let the caller override any of them (used by tests).
    $p = Get-DefaultProbe
    foreach ($k in $Probe.Keys) { $p[$k] = $Probe[$k] }

    $found = New-Object System.Collections.ArrayList
    $seen = @{}
    $add = {
        param($name, $path)
        if (-not $path) { return }
        $key = $path.ToLowerInvariant().TrimEnd('\', '/')
        if ($seen.ContainsKey($key)) { return }                 # already listed under another source
        if (-not (& $p.Exists $path)) { return }                # a stale setting pointing at a deleted folder
        $seen[$key] = $true
        [void]$found.Add([pscustomobject]@{ Name = $name; Path = $path })
    }

    # --- OneDrive: business env var, then every account in the registry, then personal, then the generic variable.
    try {
        $biz = & $p.Env 'OneDriveCommercial'
        if ($biz) { & $add (Get-LeafName $biz) $biz }
        foreach ($folder in @(& $p.RegistryValues 'HKCU:\Software\Microsoft\OneDrive\Accounts')) {
            if ($folder) { & $add (Get-LeafName $folder) $folder }
        }
        $personal = & $p.Env 'OneDriveConsumer'
        if ($personal) { & $add 'OneDrive (Personal)' $personal }
        $generic = & $p.Env 'OneDrive'
        if ($generic) { & $add (Get-LeafName $generic) $generic }
    }
    catch { Write-CloudLog "OneDrive detection failed: $($_.Exception.Message)" }

    # --- Dropbox: its info.json lives in LocalAppData (or AppData on older installs).
    try {
        foreach ($root in @((& $p.Env 'LOCALAPPDATA'), (& $p.Env 'APPDATA'))) {
            if (-not $root) { continue }
            $text = & $p.ReadText "$root\Dropbox\info.json"
            if (-not $text) { continue }
            $info = $text | ConvertFrom-Json
            if ($info.personal.path) { & $add 'Dropbox' $info.personal.path }
            if ($info.business.path) { & $add 'Dropbox (Business)' $info.business.path }
        }
    }
    catch { Write-CloudLog "Dropbox detection failed: $($_.Exception.Message)" }

    # --- Google Drive for desktop: a virtual drive labelled "Google Drive" containing "My Drive".
    try {
        foreach ($d in @(& $p.Drives)) {
            if ($d.Label -eq 'Google Drive') { & $add 'Google Drive' "$($d.Letter):\My Drive" }
        }
    }
    catch { Write-CloudLog "Google Drive detection failed: $($_.Exception.Message)" }

    # --- iCloud Drive and Box: plain folders in the user's profile.
    try {
        $profileDir = & $p.Env 'USERPROFILE'
        if ($profileDir) {
            & $add 'iCloud Drive' "$profileDir\iCloudDrive"
            & $add 'Box' "$profileDir\Box"
        }
    }
    catch { Write-CloudLog "iCloud/Box detection failed: $($_.Exception.Message)" }

    return $found.ToArray()
}

Export-ModuleMember -Function Get-CloudFolders
