# Settings.psm1 -- remembers the camera address, save folder and split choice.
#
# WHY IT EXISTS: the whole point of the design is that a normal Sunday is "open the app,
# click Check camera, click Start". That only works if last time's answers are remembered
# somewhere safe. This module owns that file (settings.json) and also builds the RTSP
# address from the saved pieces, because the address is the one thing that must be exactly
# right for the camera to answer.
#
# DESIGN RULES: (1) a missing or damaged settings file must never stop the app from
# starting -- it falls back to defaults; (2) saving must never leave a half-written file,
# even if the PC loses power mid-save; (3) the camera password is stored encrypted for
# the current Windows user, never as plain text.

function Get-DefaultSettings {
    <#
    .SYNOPSIS
        Returns a fresh hashtable holding every setting at its default value.
    .DESCRIPTION
        One place that lists every setting and its default. Get-Settings starts from this,
        so a settings file saved by an older version of the app (missing newer keys) still
        loads correctly, and the rest of the app can rely on every key existing.
    #>
    return @{
        CameraHost        = ''                   # camera Wi-Fi IP address, filled in during setup
        CameraPort        = 554                  # standard RTSP port, per NearStream's documentation
        CameraPath        = '/live/mainstream'   # the VM33's main stream path, per NearStream
        Username          = ''                   # only needed if the camera has a login
        PasswordProtected = ''                   # DPAPI-encrypted password (see Protect-Secret)
        SaveFolder        = ''                   # where finished recordings are moved to
        SplitMinutes      = 30                   # 0 = do not split; otherwise start a new file this often
        FfmpegPath        = ''                   # filled in when the user picks their own ffmpeg
        SetupDone         = $false               # the first-run wizard sets this when finished
    }
}

function Get-Settings {
    <#
    .SYNOPSIS
        Loads settings.json, falling back to defaults when it is missing or damaged.
    .DESCRIPTION
        Starts from the defaults and copies over any saved value whose key is known. A
        corrupt file (for example after a crash during an old save, or someone editing it
        by hand) is renamed to settings.json.bad rather than deleted, so a tech person can
        look at it, and the app carries on with defaults instead of refusing to start.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    $settings = Get-DefaultSettings
    if (-not (Test-Path -LiteralPath $Path)) { return $settings }

    try {
        $loaded = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($prop in $loaded.PSObject.Properties) {
            # Only known keys are accepted, so a stray key in the file cannot leak into the app.
            if ($settings.ContainsKey($prop.Name)) { $settings[$prop.Name] = $prop.Value }
        }
    }
    catch {
        # Keep the damaged file for inspection; start clean.
        try { Move-Item -LiteralPath $Path -Destination "$Path.bad" -Force -ErrorAction Stop } catch { }
        $settings = Get-DefaultSettings
    }
    return $settings
}

function Save-Settings {
    <#
    .SYNOPSIS
        Writes settings.json safely (temp file, then swap).
    .DESCRIPTION
        Writes the new content to settings.json.tmp first and only then swaps it into
        place. If the PC loses power mid-write, the old settings.json is still intact
        instead of being left half-written, which would send the next launch down the
        "corrupt file" path and lose the remembered camera address.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Settings
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $tmp = "$Path.tmp"
    $Settings | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $tmp -Encoding UTF8
    if (Test-Path -LiteralPath $Path) {
        # File.Replace swaps the files in one step on the same volume. Its third argument is the
        # backup file name; we want NO backup, which .NET expresses as a null string.
        # WHY NullString and not $null: Windows PowerShell 5.1 silently turns a plain $null passed
        # to a string parameter into "" (an empty path), and .NET then throws "The path is not of
        # a legal form" -- which broke the end of the setup wizard on a real PC. PowerShell 7 does
        # not do this, so the problem is invisible there. [NullString]::Value is a genuine null.
        [System.IO.File]::Replace($tmp, $Path, [System.Management.Automation.Language.NullString]::Value)
    }
    else {
        [System.IO.File]::Move($tmp, $Path)
    }
}

function ConvertTo-CameraHost {
    <#
    .SYNOPSIS
        Reduces whatever a person typed in the "camera address" box to just the host/IP.
    .DESCRIPTION
        People paste all sorts of things: "192.168.1.50 " with a trailing space, a whole
        rtsp:// address copied from the camera app, or "ip:port". The rest of the app
        needs only the host, so this strips the scheme, any login, the port and the path.
        Without it, a pasted full address would become rtsp://rtsp://... and the check
        would fail with a confusing message.
    #>
    param([string]$Text)

    $t = "$Text".Trim()
    $t = $t -replace '^[A-Za-z][A-Za-z0-9+.-]*://', ''   # drop "rtsp://"
    $t = $t -replace '^[^/@]*@', ''                      # drop "user:pass@"
    $t = ($t -split '[/:]')[0]                           # drop ":554" and "/live/mainstream"
    return $t.Trim()
}

function ConvertTo-CameraPort {
    <#
    .SYNOPSIS
        Turns what was typed in the "Port" box into a valid port number, or $null if it is not one.
    .DESCRIPTION
        Part of the Advanced camera settings. A port must be a whole number from 1 to 65535.
        Returning $null (instead of guessing) lets the setup window say what is wrong rather
        than quietly saving a port that could never connect.
    #>
    param([string]$Text)

    $t = "$Text".Trim()
    if ($t -notmatch '^\d{1,5}$') { return $null }
    $n = [int]$t
    if ($n -lt 1 -or $n -gt 65535) { return $null }
    return $n
}

function ConvertTo-CameraPath {
    <#
    .SYNOPSIS
        Cleans up what was typed in the "Path" box so it always starts with a single "/".
    .DESCRIPTION
        Part of the Advanced camera settings. Camera manuals show the stream address in
        different ways ("live/ch0", "/live/ch0", or a whole rtsp://192.168.1.50:554/live/ch0
        copied from the manual). This keeps only the path part, so the address built by
        Get-CameraUrl is never rtsp://host:554live/ch0 or has the scheme in the wrong place.
    #>
    param([string]$Text)

    $t = "$Text".Trim()
    $t = $t -replace '^[A-Za-z][A-Za-z0-9+.-]*://[^/]*', ''   # drop "rtsp://host:port" if a whole address was pasted
    if (-not $t.StartsWith('/')) { $t = "/$t" }
    return $t
}

function Protect-Secret {
    <#
    .SYNOPSIS
        Encrypts a password for the current Windows user (DPAPI).
    .DESCRIPTION
        ConvertFrom-SecureString without a key uses Windows DPAPI: the result can only be
        decrypted by the same Windows user on the same PC. That is the right level for a
        camera password in a settings file. It is Windows-only, so on other platforms this
        throws NotSupported instead of storing something that only looks encrypted.
    #>
    param([Parameter(Mandatory = $true)][string]$Plain)

    if ([Environment]::OSVersion.Platform -ne 'Win32NT') {
        throw [System.NotSupportedException]::new('NotSupported: password protection needs Windows (DPAPI).')
    }
    $secure = ConvertTo-SecureString -String $Plain -AsPlainText -Force
    return (ConvertFrom-SecureString -SecureString $secure)
}

function Unprotect-Secret {
    <#
    .SYNOPSIS
        Reverses Protect-Secret.
    .DESCRIPTION
        Decrypts a DPAPI string back to plain text, only for the moment the RTSP address
        is built. The BSTR is zeroed afterwards so the plain text does not linger in memory.
    #>
    param([Parameter(Mandatory = $true)][string]$Protected)

    if ([Environment]::OSVersion.Platform -ne 'Win32NT') {
        throw [System.NotSupportedException]::new('NotSupported: password protection needs Windows (DPAPI).')
    }
    $secure = ConvertTo-SecureString -String $Protected
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Get-CameraUrl {
    <#
    .SYNOPSIS
        Builds the rtsp:// address from the saved settings.
    .DESCRIPTION
        Username and password are URL-encoded because characters such as @ : / # % have
        special meaning inside a URL; an unencoded "p@ss" password would be read as a
        different host and the camera would never be reached. The -Unprotect parameter
        exists so tests can supply a password without needing Windows DPAPI.
    #>
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [scriptblock]$Unprotect = { param($p) Unprotect-Secret -Protected $p }
    )
    $login = ''
    if ($Settings.Username) {
        $login = [System.Uri]::EscapeDataString($Settings.Username)
        if ($Settings.PasswordProtected) {
            $login += ':' + [System.Uri]::EscapeDataString((& $Unprotect $Settings.PasswordProtected))
        }
        $login += '@'
    }
    $path = "$($Settings.CameraPath)"
    if (-not $path.StartsWith('/')) { $path = "/$path" }
    return "rtsp://$login$($Settings.CameraHost):$($Settings.CameraPort)$path"
}

Export-ModuleMember -Function Get-DefaultSettings, Get-Settings, Save-Settings, ConvertTo-CameraHost, ConvertTo-CameraPort, ConvertTo-CameraPath, Protect-Secret, Unprotect-Secret, Get-CameraUrl
