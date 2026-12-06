# Gui.psm1 -- the windows a volunteer sees: the main window and the first-run setup wizard.
#
# DESIGN RULE: this file is a THIN layer. Every decision that matters (is the camera reachable,
# what happens when it drops, where files go, what the big button should say) is made by a
# function in another module that is unit-tested. Here we only draw controls and call those
# functions. The one decision that lives here, Get-ButtonState, is a pure function so it CAN
# be tested; the WinForms code itself can only be tested on Windows (docs/windows-checklist.md).
#
# WHY WinForms: it ships with every copy of Windows PowerShell 5.1, so nothing extra must be
# installed on the church's old PC. All windows are built in code (no designer files).
#
# SCOPING NOTE for maintainers: WinForms event handlers run after the function that created
# them has moved on, so they cannot rely on that function's local variables. All state the
# handlers need therefore lives in two module-level hashtables, $script:App (the app's data)
# and $script:UI (the controls). Handlers are created inside this module, so $script: refers
# to this module's variables when they fire.

# Bring in every module the windows call. -DisableNameChecking silences the "unapproved verb"
# warning some helper names would otherwise print.
foreach ($m in 'Logging', 'Settings', 'CloudFolders', 'Ffmpeg', 'Camera', 'Mover', 'Recorder', 'Windows') {
    Import-Module (Join-Path $PSScriptRoot "$m.psm1") -DisableNameChecking
}

# The WinForms assemblies exist only on Windows. Loading them inside try/catch lets this file be
# imported (and Get-ButtonState tested) on any machine; the window functions simply refuse to
# run without them.
$script:HasForms = $false
try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $script:HasForms = $true
}
catch { $script:HasForms = $false }

$script:App = $null      # the running app's data (settings, session, last check result...)
$script:UI = $null       # the main window's controls
$script:Wiz = $null      # the setup wizard's controls and answers

# ------------------------------------------------------------------------------------------
# The one piece of pure logic: what should the big button look like and do?
# ------------------------------------------------------------------------------------------
function Get-ButtonState {
    <#
    .SYNOPSIS
        Decides the big button's text, colour, action and enabled state from the app's state.
    .DESCRIPTION
        AppState keys: FfmpegPresent, SetupDone, CameraChecked, RecorderState.
        The volunteer's whole job is this one button changing: blue "Check camera", then green
        "Start recording", then red "Stop recording", then back to blue. Keeping the rules in a
        pure function means they are tested without a screen. Order matters: "recording in
        progress" is tested FIRST so that nothing (a missing setting, say) can ever turn the
        Stop button into something else while a sermon is being recorded.
    #>
    param([Parameter(Mandatory = $true)][hashtable]$AppState)

    $rec = "$($AppState.RecorderState)"
    if ($rec -in 'Recording', 'Reconnecting', 'CameraLost') {
        return [pscustomobject]@{ Text = 'Stop recording'; Color = '#C62828'; Action = 'Stop'; Enabled = $true }
    }
    if ($rec -eq 'Stopping') {
        return [pscustomobject]@{ Text = 'Stopping...'; Color = '#757575'; Action = 'Busy'; Enabled = $false }
    }
    if (-not $AppState.FfmpegPresent) {
        return [pscustomobject]@{ Text = 'Set up ffmpeg'; Color = '#EF6C00'; Action = 'Setup'; Enabled = $true }
    }
    if (-not $AppState.SetupDone) {
        return [pscustomobject]@{ Text = 'Finish setup'; Color = '#EF6C00'; Action = 'Setup'; Enabled = $true }
    }
    # "Stopped" deliberately ignores an old successful check: the camera may have been switched
    # off since, so the next recording starts with a fresh check.
    if ($AppState.CameraChecked -and $rec -ne 'Stopped') {
        return [pscustomobject]@{ Text = 'Start recording'; Color = '#2E7D32'; Action = 'Start'; Enabled = $true }
    }
    return [pscustomobject]@{ Text = 'Check camera'; Color = '#1565C0'; Action = 'Check'; Enabled = $true }
}

# ------------------------------------------------------------------------------------------
# Small helpers shared by both windows
# ------------------------------------------------------------------------------------------
function Show-Message {
    <#
    .SYNOPSIS
        Shows a message box and returns the button pressed as text ('OK', 'Yes' or 'No').
    .DESCRIPTION
        One place to build message boxes so wording is easy to find and every box is owned by
        the main window (an un-owned box can open BEHIND it, where a volunteer never sees it).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [string]$Title = 'PulpitCam',
        [ValidateSet('OK', 'YesNo')][string]$Buttons = 'OK',
        [ValidateSet('Information', 'Warning', 'Question', 'Error')][string]$Icon = 'Information',
        $Owner = $null
    )
    if (-not $script:HasForms) { return 'OK' }
    if (-not $Owner -and $script:UI -and $script:UI.Form) { $Owner = $script:UI.Form }
    if ($Owner) { return "$([System.Windows.Forms.MessageBox]::Show($Owner, $Text, $Title, $Buttons, $Icon))" }
    return "$([System.Windows.Forms.MessageBox]::Show($Text, $Title, $Buttons, $Icon))"
}

function Invoke-UiAction {
    <#
    .SYNOPSIS
        Runs a button handler and turns any error into a friendly message instead of a crash.
    .DESCRIPTION
        An uncaught exception inside a WinForms handler can end the whole program, which in the
        middle of a service would also end the recording. So every handler runs through here:
        the error goes to the log (with details for the tech person) and the volunteer sees a
        plain sentence. The recording itself is a separate ffmpeg process and keeps going.
    #>
    param([Parameter(Mandatory = $true)][scriptblock]$Action, [string]$What = 'do that', [object[]]$ArgumentList = @())
    try { & $Action @ArgumentList }
    catch {
        Write-Log -Level Error -Message "Failed to $What : $($_.Exception.Message)"
        [void](Show-Message -Text "Sorry, PulpitCam could not $What.`n`n$($_.Exception.Message)" -Icon Error)
    }
}

function New-UiControl {
    <#
    .SYNOPSIS
        Creates one WinForms control with its text, position, size and any extra properties.
    .DESCRIPTION
        WinForms code is mostly "create, set five properties, add to parent". This collapses that
        to one call so the layout code below reads like a list of what is on the screen. Every
        control gets the same readable 11-point Segoe UI font (big text matters for volunteers
        and for old projectors/monitors) unless Props overrides it.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Type,
        [string]$Text = '', [int]$X = 0, [int]$Y = 0, [int]$W = 100, [int]$H = 28,
        [hashtable]$Props = @{}
    )
    $c = New-Object "System.Windows.Forms.$Type"
    $c.Location = New-Object System.Drawing.Point($X, $Y)
    $c.Size = New-Object System.Drawing.Size($W, $H)
    if ($Type -ne 'PictureBox' -and $Type -ne 'Panel') { $c.Text = $Text }
    $c.Font = New-Object System.Drawing.Font('Segoe UI', 11)
    foreach ($k in $Props.Keys) { $c.$k = $Props[$k] }
    return $c
}

function ConvertTo-UiColor {
    <#
    .SYNOPSIS
        Converts a '#RRGGBB' string into a System.Drawing.Color.
    .DESCRIPTION
        Colours are kept as plain strings in Get-ButtonState so that function stays testable
        without System.Drawing.
    #>
    param([string]$Hex)
    return [System.Drawing.ColorTranslator]::FromHtml($Hex)
}

function Get-StagingDir {
    <#
    .SYNOPSIS
        The local folder where ffmpeg writes while recording (never the cloud folder).
    .DESCRIPTION
        Recording straight into a OneDrive folder lets the sync client grab half-written files
        and lock them. We record locally, then move each finished part (see Mover.psm1).
        LocalApplicationData is per-user and always writable, even on a locked-down PC.
    #>
    return (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'PulpitCam\staging')
}

function Resolve-FfmpegPath {
    <#
    .SYNOPSIS
        Returns the ffmpeg.exe to use (the user's chosen one, else our own copy, else PATH), or $null.
    .DESCRIPTION
        A path saved in settings wins only if the file still exists, so a deleted or moved
        ffmpeg falls back to the normal search instead of breaking the app.
    #>
    param([string]$AppDir, [hashtable]$Settings)
    if ($Settings.FfmpegPath -and (Test-Path -LiteralPath $Settings.FfmpegPath)) { return $Settings.FfmpegPath }
    return (Find-Ffmpeg -AppDir $AppDir)
}

function Invoke-FfmpegSetup {
    <#
    .SYNOPSIS
        Asks permission, then downloads and installs ffmpeg, showing progress in a label.
    .DESCRIPTION
        Returns the new ffmpeg.exe path, or $null if declined or failed (a message has already
        explained why). The download is checked against the checksum pinned in FfmpegPin.psd1
        before use; Install-Ffmpeg refuses to run if the pin is empty.
    #>
    param([Parameter(Mandatory = $true)][string]$AppDir, $ProgressLabel = $null)

    $answer = Show-Message -Buttons YesNo -Icon Question -Text ("PulpitCam needs a free video tool called ffmpeg (about 100 MB).`n`nDownload and install it now?")
    if ($answer -ne 'Yes') { return $null }
    $script:ProgressLabel = $ProgressLabel
    try {
        $pin = Get-FfmpegPin
        $path = Install-Ffmpeg -AppDir $AppDir -Url $pin.Url -Sha256 $pin.Sha256 -OnProgress {
            param($pct)
            if ($script:ProgressLabel) { $script:ProgressLabel.Text = "Downloading ffmpeg... $pct%" }
            # Without this the window cannot repaint during the download and looks frozen.
            [System.Windows.Forms.Application]::DoEvents()
        }
        if ($ProgressLabel) { $ProgressLabel.Text = 'ffmpeg is ready.' }
        return $path
    }
    catch {
        Write-Log -Level Error -Message "ffmpeg setup failed: $($_.Exception.Message)"
        if ($ProgressLabel) { $ProgressLabel.Text = '' }
        [void](Show-Message -Icon Warning -Text $_.Exception.Message)
        return $null
    }
}

function Test-CameraFromSettings {
    <#
    .SYNOPSIS
        Runs the camera check for the given settings and returns Test-CameraStream's result.
    .DESCRIPTION
        Builds the address from settings (a failure to decrypt the saved password becomes a
        normal "could not connect" style result rather than an exception), shows the wait
        cursor, and lets the window repaint first so "Checking..." is visible during the few
        seconds the check takes.
    #>
    param([Parameter(Mandatory = $true)][hashtable]$Settings, [Parameter(Mandatory = $true)][string]$FfmpegPath)

    $still = Join-Path ([System.IO.Path]::GetTempPath()) 'pulpitcam-check.jpg'
    $previous = [System.Windows.Forms.Cursor]::Current
    try {
        [System.Windows.Forms.Cursor]::Current = [System.Windows.Forms.Cursors]::WaitCursor
        [System.Windows.Forms.Application]::DoEvents()
        $url = Get-CameraUrl -Settings $Settings
        return (Test-CameraStream -FfmpegPath $FfmpegPath -Url $url -StillPath $still -TimeoutSec 20)
    }
    catch {
        Write-Log -Level Error -Message "Camera check failed to run: $($_.Exception.Message)"
        return [pscustomobject]@{ Ok = $false; Reason = 'Unknown'; Message = 'PulpitCam could not run the camera check. Check the camera address and try again.'
            Codec = ''; Width = 0; Height = 0; HasAudio = $false; StillPath = '' }
    }
    finally { [System.Windows.Forms.Cursor]::Current = $previous }
}

function Format-StreamInfo {
    <#
    .SYNOPSIS
        Turns a successful camera check into the one-line report shown under the picture.
    .DESCRIPTION
        Example: "H264 video, 1920x1080, with sound". Lets a tech person confirm at a glance that
        the stream is the one they expect (and that the microphone is actually in it).
    #>
    param($Result)
    $sound = if ($Result.HasAudio) { 'with sound' } else { 'NO SOUND found' }
    return ('{0} video, {1}x{2}, {3}' -f "$($Result.Codec)".ToUpper(), $Result.Width, $Result.Height, $sound)
}

# ------------------------------------------------------------------------------------------
# MAIN WINDOW
# ------------------------------------------------------------------------------------------
function Update-MainWindow {
    <#
    .SYNOPSIS
        Refreshes every label, the big button and the banner from the current app state.
    .DESCRIPTION
        Called after every click and every timer tick. It only READS state and sets control
        properties, so calling it too often is harmless.
    #>
    $app = $script:App; $ui = $script:UI
    $session = $app.Session
    $recState = if ($session) { $session.State } else { 'Idle' }

    $b = Get-ButtonState -AppState @{
        FfmpegPresent = [bool]$app.FfmpegPath; SetupDone = [bool]$app.Settings.SetupDone
        CameraChecked = [bool]$app.CameraChecked; RecorderState = $recState
    }
    $ui.Button.Text = $b.Text
    $ui.Button.BackColor = ConvertTo-UiColor $b.Color
    $ui.Button.Enabled = $b.Enabled
    $ui.Button.Tag = $b.Action

    $status = if ($session) { Get-SessionStatus -Session $session } else { $null }
    $banner = if ($status) { "$($status.Banner)" } else { '' }
    $ui.Banner.Text = $banner
    $ui.Banner.Visible = [bool]$banner

    $line = $app.Message
    $elapsed = ''
    $file = ''
    if ($status -and $recState -in 'Recording', 'Reconnecting', 'CameraLost') {
        $t = $status.Elapsed
        $elapsed = 'Elapsed: {0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds
        $file = if ($status.CurrentFile) { "File: $($status.CurrentFile)  (part $($status.PartCount))" } else { '' }
        $line = switch ($recState) {
            'Recording'    { 'Recording.' }
            'Reconnecting' { 'Connection lost - trying to reconnect. Still saving what was recorded.' }
            'CameraLost'   { 'The camera cannot be reached. NOT recording. Check that it is switched on.' }
        }
    }
    $ui.Status.Text = $line
    $ui.Elapsed.Text = $elapsed
    $ui.File.Text = $file
    $ui.Warnings.Text = if ($status -and $status.Warnings.Count -gt 0) { ($status.Warnings -join '  ') } else { $app.Warning }
    $ui.Info.Text = $app.Info
    $ui.Info.Visible = [bool]$app.Info
    $ui.Picture.Visible = [bool]$ui.Picture.Image
    # The IP box appears only after a failed check, exactly as the volunteer flow requires.
    $ui.AddressPanel.Visible = [bool]$app.ShowAddress
    $ui.SetupButton.Enabled = ($recState -notin 'Recording', 'Reconnecting', 'CameraLost', 'Stopping')
}

function Set-CheckPicture {
    <#
    .SYNOPSIS
        Shows the still frame from a camera check (or clears it).
    .DESCRIPTION
        The image is read into memory first so the file on disk is not left locked, which would
        make the NEXT check fail to overwrite it.
    #>
    param([string]$Path)
    $old = $script:UI.Picture.Image
    $script:UI.Picture.Image = $null
    if ($old) { $old.Dispose() }
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $stream = New-Object System.IO.MemoryStream(, $bytes)
        $script:UI.Picture.Image = [System.Drawing.Image]::FromStream($stream)
    }
}

function Read-AdvancedCameraBoxes {
    <#
    .SYNOPSIS
        Checks the Advanced "Port" and "Path" boxes and returns the cleaned-up values.
    .DESCRIPTION
        Shared by the main window and the setup wizard so both treat these boxes the same way.
        Returns Ok = $false with a plain-language Message when the port is not a number from
        1 to 65535; otherwise returns the port and the path (always starting with "/").
    #>
    param([string]$PortText, [string]$PathText)
    $port = ConvertTo-CameraPort -Text $PortText
    if (-not $port) {
        return [pscustomobject]@{ Ok = $false; Port = 0; Path = ''; Message = 'The port must be a number from 1 to 65535 (most cameras use 554). Check the Advanced settings.' }
    }
    return [pscustomobject]@{ Ok = $true; Port = $port; Path = (ConvertTo-CameraPath -Text $PathText); Message = '' }
}

function Invoke-CheckCamera {
    <#
    .SYNOPSIS
        The "Check camera" click: tests the camera and shows a picture, or explains what to fix.
    .DESCRIPTION
        If the address box is showing (a previous check failed) its text is saved first, so
        typing a corrected address and pressing the same big button is all that is needed.
        On success the button turns into "Start recording"; on failure the plain-language
        message from Camera.psm1 appears and the address box is shown.
    #>
    $app = $script:App; $ui = $script:UI
    if ($app.ShowAddress) {
        $typedHost = ConvertTo-CameraHost -Text $ui.AddressBox.Text
        if ($typedHost) {
            $app.Settings.CameraHost = $typedHost
        }
        $adv = Read-AdvancedCameraBoxes -PortText $ui.PortBox.Text -PathText $ui.PathBox.Text
        if (-not $adv.Ok) {
            $ui.AdvancedPanel.Visible = $true
            $app.Message = $adv.Message
            return
        }
        $app.Settings.CameraPort = $adv.Port
        $app.Settings.CameraPath = $adv.Path
        $ui.PathBox.Text = $adv.Path
        Save-Settings -Path $app.SettingsPath -Settings $app.Settings
    }
    if (-not $app.Settings.CameraHost) {
        $app.ShowAddress = $true
        $app.Message = "Type the camera's address (its IP, like 192.168.1.50), then click Check camera."
        return
    }
    $app.Message = 'Checking the camera...'
    $app.Info = ''
    Update-MainWindow
    [System.Windows.Forms.Application]::DoEvents()

    $r = Test-CameraFromSettings -Settings $app.Settings -FfmpegPath $app.FfmpegPath
    if ($r.Ok) {
        $app.CameraChecked = $true
        $app.ShowAddress = $false
        $app.Message = 'Camera is working. Click Start recording when ready.'
        $app.Info = Format-StreamInfo -Result $r
        Set-CheckPicture -Path $r.StillPath
    }
    else {
        $app.CameraChecked = $false
        $app.ShowAddress = $true
        $ui.AddressBox.Text = "$($app.Settings.CameraHost)"
        $ui.PortBox.Text = "$($app.Settings.CameraPort)"
        $ui.PathBox.Text = "$($app.Settings.CameraPath)"
        $app.Message = $r.Message
        $app.Info = ''
        Set-CheckPicture -Path ''
    }
}

function Invoke-StartRecording {
    <#
    .SYNOPSIS
        The "Start recording" click: builds a recorder session and starts it.
    .DESCRIPTION
        Recording starts even when the save folder cannot be reached right now: files are kept
        safely in the local staging folder and moved when the folder is back (the supervisor
        retries). Losing a sermon because OneDrive was signed out would be far worse than a
        warning, so that case only shows a warning line.
    #>
    $app = $script:App
    $s = $app.Settings
    $app.Warning = ''
    try { New-Item -ItemType Directory -Path $s.SaveFolder -Force -ErrorAction Stop | Out-Null }
    catch {
        $app.Warning = 'The save folder cannot be reached. Recording anyway; files are kept on this PC and will be moved later.'
        Write-Log -Level Warn -Message "Save folder unavailable at start: $($_.Exception.Message)"
    }
    $session = New-RecorderSession -Config @{
        FfmpegPath = $app.FfmpegPath; Url = (Get-CameraUrl -Settings $s)
        StagingDir = (Get-StagingDir); DestinationDir = $s.SaveFolder; SplitMinutes = [int]$s.SplitMinutes
    }
    Start-RecorderSession -Session $session
    $app.Session = $session
    $app.AlertPlayed = $false
    $app.Message = ''
    [void](Set-KeepAwake -On $true)
}

function Invoke-StopRecording {
    <#
    .SYNOPSIS
        The "Stop recording" click: confirms, stops cleanly and reports what was saved.
    .DESCRIPTION
        Asks first because one accidental click would end a sermon recording. Stop works in any
        state, including "camera lost".
    #>
    $app = $script:App
    $answer = Show-Message -Buttons YesNo -Icon Question -Text 'Stop recording?'
    if ($answer -ne 'Yes') { return }
    $script:UI.Button.Enabled = $false
    [System.Windows.Forms.Application]::DoEvents()
    Stop-RecorderSession -Session $app.Session
    [void](Set-KeepAwake -On $false)
    $st = Get-SessionStatus -Session $app.Session
    $app.CameraChecked = $false
    $app.Info = ''
    Set-CheckPicture -Path ''
    $app.Message = "Recording saved ($($app.Session.MovedCount) file(s) in $($app.Settings.SaveFolder))."
    if ($app.Session.Events | Where-Object { $_.Text -like '*could not be moved*' }) {
        $app.Warning = "Some files could not be copied to the save folder and are kept in $(Get-StagingDir)."
    }
}

function Invoke-MainTimerTick {
    <#
    .SYNOPSIS
        The once-a-second heartbeat: supervises the recorder and refreshes the window.
    .DESCRIPTION
        Calls Invoke-RecorderTick (which never throws), plays the alarm exactly once when the camera is
        first lost, and turns keep-awake off if the recorder stopped itself (for example, disk
        full). Wrapped in try/catch because an exception in a timer would pop up an error box.
    #>
    try {
        $app = $script:App
        $session = $app.Session
        if ($session -and $session.State -in 'Recording', 'Reconnecting', 'CameraLost') {
            $state = Invoke-RecorderTick -Session $session -Now (Get-Date)
            if ($state -eq 'CameraLost' -and -not $app.AlertPlayed) { Show-AlertSound; $app.AlertPlayed = $true }
            if ($state -eq 'Recording') { $app.AlertPlayed = $false }      # re-arm for a later loss
            if ($state -eq 'Stopped') {
                # The recorder stopped itself (disk full). Release keep-awake and reset the button.
                [void](Set-KeepAwake -On $false)
                $app.CameraChecked = $false
                $app.Message = 'Recording stopped automatically.'
            }
        }
        Update-MainWindow
    }
    catch { Write-Log -Level Error -Message "Timer error: $($_.Exception.Message)" }
}

function Invoke-OfferLeftovers {
    <#
    .SYNOPSIS
        At startup, offers to move recordings left in staging by an earlier run.
    .DESCRIPTION
        A crash, power cut or an unavailable cloud folder can leave finished recordings in the
        local staging folder. Nothing is ever deleted; the volunteer is simply asked whether to
        move them to the save folder now.
    #>
    $s = $script:App.Settings
    if (-not $s.SaveFolder) { return }
    $left = @(Get-LeftoverParts -StagingDir (Get-StagingDir))
    if ($left.Count -eq 0) { return }
    $answer = Show-Message -Buttons YesNo -Icon Question -Text "Found $($left.Count) recording file(s) from earlier that were never copied to your save folder.`n`nMove them there now?"
    if ($answer -ne 'Yes') { return }
    try { New-Item -ItemType Directory -Path $s.SaveFolder -Force -ErrorAction Stop | Out-Null } catch { }
    $res = @(Move-FinishedParts -StagingDir (Get-StagingDir) -DestinationDir $s.SaveFolder)
    $failed = @($res | Where-Object { -not $_.Moved })
    if ($failed.Count -gt 0) { [void](Show-Message -Icon Warning -Text "$($failed.Count) file(s) could not be moved yet. They are safe in $(Get-StagingDir).") }
    else { [void](Show-Message -Text 'All earlier recordings were moved.') }
}

function Show-MainWindow {
    <#
    .SYNOPSIS
        Builds and shows the main window; returns when it is closed.
    .DESCRIPTION
        One big button, the picture from the last camera check, a status line, elapsed time, the
        current file, and a red banner for emergencies. A 1-second timer drives everything.
        Closing the window while recording asks first and then stops cleanly.
    #>
    param([Parameter(Mandatory = $true)][string]$AppDir, [Parameter(Mandatory = $true)][string]$SettingsPath)

    if (-not $script:HasForms) { throw 'Windows Forms is not available on this computer.' }
    $settings = Get-Settings -Path $SettingsPath
    $script:App = @{
        AppDir = $AppDir; SettingsPath = $SettingsPath; Settings = $settings
        FfmpegPath = (Resolve-FfmpegPath -AppDir $AppDir -Settings $settings)
        CameraChecked = $false; Session = $null; AlertPlayed = $false
        Message = ''; Info = ''; Warning = ''; ShowAddress = $false
    }
    $ui = @{}
    $script:UI = $ui
    $ui.Form = New-UiControl -Type Form -Text 'PulpitCam' -W 540 -H 660 -Props @{
        StartPosition = 'CenterScreen'; FormBorderStyle = 'FixedSingle'; MaximizeBox = $false }
    $f = $ui.Form
    # Layout is absolute positions on a fixed-size window. That is deliberately simple: the
    # window has about ten controls, it is never resized, and fixed positions cannot surprise
    # a volunteer by rearranging themselves on a small laptop screen.

    # Red emergency banner across the top; hidden unless something needs attention NOW.
    $ui.Banner = New-UiControl -Type Label -X 0 -Y 0 -W 540 -H 56 -Props @{
        BackColor = (ConvertTo-UiColor '#C62828'); ForeColor = [System.Drawing.Color]::White
        TextAlign = 'MiddleCenter'; Visible = $false
        Font = (New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold)) }
    # The one big button.
    $ui.Button = New-UiControl -Type Button -X 20 -Y 66 -W 484 -H 90 -Props @{
        ForeColor = [System.Drawing.Color]::White; FlatStyle = 'Flat'
        Font = (New-Object System.Drawing.Font('Segoe UI', 22, [System.Drawing.FontStyle]::Bold)) }
    # The status line sits directly under the button so the first thing a volunteer reads after
    # clicking is what happened ("Camera is working", "Recording", a problem...).
    $ui.Status = New-UiControl -Type Label -X 20 -Y 164 -W 484 -H 44 -Props @{ AutoSize = $false }
    $ui.Elapsed = New-UiControl -Type Label -X 20 -Y 210 -W 484 -H 26
    $ui.File = New-UiControl -Type Label -X 20 -Y 236 -W 484 -H 26
    $ui.Warnings = New-UiControl -Type Label -X 20 -Y 262 -W 484 -H 40 -Props @{ ForeColor = (ConvertTo-UiColor '#EF6C00') }

    # Address box: only visible after a failed check (see Update-MainWindow).
    # The Advanced button reveals the stream port and path, for cameras other than the VM33.
    # It is hidden by default so a volunteer never sees technical settings.
    $ui.AddressPanel = New-UiControl -Type Panel -X 20 -Y 306 -W 484 -H 130 -Props @{ Visible = $false }
    $ui.AddressPanel.Controls.Add((New-UiControl -Type Label -Text 'Camera address (IP):' -X 0 -Y 4 -W 484 -H 24))
    $ui.AddressBox = New-UiControl -Type TextBox -X 0 -Y 30 -W 300 -H 28
    $ui.AdvancedButton = New-UiControl -Type Button -Text 'Advanced...' -X 310 -Y 28 -W 174 -H 32
    $ui.AdvancedPanel = New-UiControl -Type Panel -X 0 -Y 66 -W 484 -H 62 -Props @{ Visible = $false }
    $ui.AdvancedPanel.Controls.Add((New-UiControl -Type Label -Text 'Port:' -X 0 -Y 4 -W 60 -H 24))
    $ui.PortBox = New-UiControl -Type TextBox -X 60 -Y 0 -W 90 -H 28
    $ui.AdvancedPanel.Controls.Add($ui.PortBox)
    $ui.AdvancedPanel.Controls.Add((New-UiControl -Type Label -Text 'Path:' -X 170 -Y 4 -W 60 -H 24))
    $ui.PathBox = New-UiControl -Type TextBox -X 230 -Y 0 -W 254 -H 28
    $ui.AdvancedPanel.Controls.Add($ui.PathBox)
    $ui.AdvancedPanel.Controls.Add((New-UiControl -Type Label -Text 'The VM33 uses port 554 and path /live/mainstream.' -X 0 -Y 34 -W 484 -H 24))
    foreach ($c in $ui.AddressBox, $ui.AdvancedButton, $ui.AdvancedPanel) { $ui.AddressPanel.Controls.Add($c) }
    $ui.PortBox.Text = "$($script:App.Settings.CameraPort)"
    $ui.PathBox.Text = "$($script:App.Settings.CameraPath)"

    $ui.Picture = New-UiControl -Type PictureBox -X 20 -Y 372 -W 288 -H 162 -Props @{
        SizeMode = 'Zoom'; BorderStyle = 'FixedSingle'; Visible = $false }
    $ui.Info = New-UiControl -Type Label -X 20 -Y 540 -W 484 -H 26 -Props @{ Visible = $false }
    $ui.SetupButton = New-UiControl -Type Button -Text 'Setup...' -X 20 -Y 580 -W 130 -H 36
    $ui.FolderButton = New-UiControl -Type Button -Text 'Open recordings folder' -X 160 -Y 580 -W 230 -H 36

    foreach ($c in 'Banner', 'Button', 'Status', 'Elapsed', 'File', 'Warnings', 'AddressPanel', 'Picture', 'Info', 'SetupButton', 'FolderButton') { $f.Controls.Add($ui[$c]) }

    # --- events ----------------------------------------------------------------------------
    # One handler serves all four jobs of the big button. It looks at the action stored in the
    # button's Tag (set by Update-MainWindow from Get-ButtonState) instead of keeping its own
    # idea of the state, so what the button SAYS and what it DOES can never disagree.
    $ui.Button.Add_Click({
        Invoke-UiAction -What 'carry out that click' -Action {
            switch ("$($script:UI.Button.Tag)") {
                'Setup' {
                    if (-not $script:App.FfmpegPath) {
                        $p = Invoke-FfmpegSetup -AppDir $script:App.AppDir -ProgressLabel $script:UI.Status
                        if ($p) { $script:App.FfmpegPath = $p; $script:App.Message = '' }
                    }
                    elseif (Show-SetupWizard -AppDir $script:App.AppDir -SettingsPath $script:App.SettingsPath) {
                        $script:App.Settings = Get-Settings -Path $script:App.SettingsPath
                        $script:App.FfmpegPath = Resolve-FfmpegPath -AppDir $script:App.AppDir -Settings $script:App.Settings
                    }
                }
                'Check' { Invoke-CheckCamera }
                'Start' { Invoke-StartRecording }
                'Stop'  { Invoke-StopRecording }
            }
            Update-MainWindow
        }
    })
    $ui.AdvancedButton.Add_Click({
        Invoke-UiAction -What 'show advanced settings' -Action {
            $script:UI.AdvancedPanel.Visible = -not $script:UI.AdvancedPanel.Visible
        }
    })
    # "Setup..." re-opens the wizard (for example when the camera's IP changed). The old camera
    # check is thrown away afterwards because the settings it was based on may have changed.
    $ui.SetupButton.Add_Click({
        Invoke-UiAction -What 'open setup' -Action {
            if (Show-SetupWizard -AppDir $script:App.AppDir -SettingsPath $script:App.SettingsPath) {
                $script:App.Settings = Get-Settings -Path $script:App.SettingsPath
                $script:App.FfmpegPath = Resolve-FfmpegPath -AppDir $script:App.AppDir -Settings $script:App.Settings
                $script:App.CameraChecked = $false          # settings changed, so the old check no longer counts
            }
            Update-MainWindow
        }
    })
    $ui.FolderButton.Add_Click({
        Invoke-UiAction -What 'open the folder' -Action {
            $dir = $script:App.Settings.SaveFolder
            if ($dir -and (Test-Path -LiteralPath $dir)) { Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$dir`"" }
            else { [void](Show-Message -Text 'The save folder does not exist yet. It is created when you start recording.') }
        }
    })
    # Closing the window is the other way a recording could be lost by accident, so it gets the
    # same protection as the Stop button: ask, then stop cleanly so the last file is finished.
    $f.Add_FormClosing({
        param($sender, $e)
        $sess = $script:App.Session
        if ($sess -and $sess.State -in 'Recording', 'Reconnecting', 'CameraLost') {
            $answer = Show-Message -Buttons YesNo -Icon Warning -Text "A recording is in progress.`n`nStop recording and close PulpitCam?"
            if ($answer -ne 'Yes') { $e.Cancel = $true; return }
            try { Stop-RecorderSession -Session $sess } catch { Write-Log -Level Error -Message "Stop on close failed: $($_.Exception.Message)" }
            [void](Set-KeepAwake -On $false)
        }
    })
    $f.Add_Shown({ Invoke-UiAction -What 'check for earlier recordings' -Action { Invoke-OfferLeftovers; Update-MainWindow } })

    # A WinForms timer ticks on the UI thread, so supervision and screen updates never run at the
    # same time (no locks needed). One second is fast enough to show an outage promptly and
    # cheap enough to be invisible on an old CPU.
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.Add_Tick({ Invoke-MainTimerTick })
    $timer.Start()

    Update-MainWindow
    try { [void]$f.ShowDialog() }
    finally { $timer.Stop(); $timer.Dispose(); [void](Set-KeepAwake -On $false) }
}

# ------------------------------------------------------------------------------------------
# SETUP WIZARD (5 steps)
# ------------------------------------------------------------------------------------------
function Select-WizardPage {
    <#
    .SYNOPSIS
        Shows wizard page Index (0-4) and sets the Back/Next buttons for it.
    .DESCRIPTION
        Step 1 needs ffmpeg before Next is allowed; the last page turns Next into Finish and
        fills in a plain-language summary of what was chosen.
    #>
    param([int]$Index)
    $w = $script:Wiz
    $w.Index = $Index
    for ($i = 0; $i -lt $w.Pages.Count; $i++) { $w.Pages[$i].Visible = ($i -eq $Index) }
    $w.Title.Text = ('Step {0} of 5: {1}' -f ($Index + 1), $w.Names[$Index])
    $w.Back.Enabled = ($Index -gt 0)
    $w.Next.Text = if ($Index -eq 4) { 'Finish' } else { 'Next >' }
    $w.Next.Enabled = $true
    if ($Index -eq 0) { $w.Next.Enabled = [bool]$w.FfmpegPath }
    if ($Index -eq 2 -and -not $w.SavePath) { $w.Next.Enabled = $false }
    if ($Index -eq 4) {
        $split = if ([int]$w.Settings.SplitMinutes -eq 0) { 'one file for the whole recording' } else { "a new file every $($w.Settings.SplitMinutes) minutes" }
        $w.Summary.Text = "Camera address: $($w.Settings.CameraHost) (port $($w.Settings.CameraPort), $($w.Settings.CameraPath))`r`nSave to: $($w.SavePath)`r`nSplitting: $split`r`n`r`nClick Finish to save these choices."
    }
}

function Complete-Wizard {
    <#
    .SYNOPSIS
        Saves the wizard's choices; returns $true on success.
    .DESCRIPTION
        Creates the Sermons folder now so a problem (read-only drive, signed-out cloud client)
        is found during setup by the tech person, not on Sunday by a volunteer.
    #>
    $w = $script:Wiz
    try { New-Item -ItemType Directory -Path $w.SavePath -Force -ErrorAction Stop | Out-Null }
    catch {
        [void](Show-Message -Owner $w.Form -Icon Warning -Text "Could not create the save folder:`n$($w.SavePath)`n`n$($_.Exception.Message)`n`nGo back and choose another location.")
        return $false
    }
    $w.Settings.SaveFolder = $w.SavePath
    $w.Settings.SetupDone = $true
    if ($w.FfmpegPath) { $w.Settings.FfmpegPath = $(if ($w.UserFfmpeg) { $w.FfmpegPath } else { '' }) }
    Save-Settings -Path $w.SettingsPath -Settings $w.Settings
    return $true
}

function Show-SetupWizard {
    <#
    .SYNOPSIS
        The first-run guided setup; returns $true if the user finished it.
    .DESCRIPTION
        Five steps (ffmpeg, camera, save location, splitting, finish), built for a tech person
        doing it once. Nothing is saved until Finish, so cancelling leaves the old settings alone.
    #>
    param([Parameter(Mandatory = $true)][string]$AppDir, [Parameter(Mandatory = $true)][string]$SettingsPath)

    if (-not $script:HasForms) { throw 'Windows Forms is not available on this computer.' }
    $settings = Get-Settings -Path $SettingsPath
    $w = @{
        AppDir = $AppDir; SettingsPath = $SettingsPath; Settings = $settings; Index = 0; Result = $false
        FfmpegPath = (Resolve-FfmpegPath -AppDir $AppDir -Settings $settings); UserFfmpeg = $false
        SavePath = ''; Names = @('ffmpeg', 'Camera', 'Save location', 'Splitting', 'Finish'); Pages = @(); SaveRadios = @()
    }
    $script:Wiz = $w
    $w.Form = New-UiControl -Type Form -Text 'PulpitCam setup' -W 580 -H 520 -Props @{
        StartPosition = 'CenterScreen'; FormBorderStyle = 'FixedDialog'; MaximizeBox = $false; MinimizeBox = $false }
    $w.Title = New-UiControl -Type Label -X 20 -Y 14 -W 520 -H 30 -Props @{
        Font = (New-Object System.Drawing.Font('Segoe UI', 14, [System.Drawing.FontStyle]::Bold)) }
    $w.Form.Controls.Add($w.Title)
    for ($i = 0; $i -lt 5; $i++) {
        $p = New-UiControl -Type Panel -X 20 -Y 56 -W 530 -H 340 -Props @{ Visible = $false }
        $w.Pages += $p
        $w.Form.Controls.Add($p)
    }

    # --- page 1: ffmpeg ------------------------------------------------------------------
    $p = $w.Pages[0]
    $w.FfmpegLabel = New-UiControl -Type Label -X 0 -Y 0 -W 530 -H 60 -Props @{ AutoSize = $false }
    $w.FfmpegSetup = New-UiControl -Type Button -Text 'Set up ffmpeg' -X 0 -Y 70 -W 220 -H 44
    $w.FfmpegBrowse = New-UiControl -Type Button -Text 'I already have ffmpeg.exe...' -X 230 -Y 70 -W 270 -H 44
    $w.FfmpegProgress = New-UiControl -Type Label -X 0 -Y 124 -W 530 -H 28
    foreach ($c in $w.FfmpegLabel, $w.FfmpegSetup, $w.FfmpegBrowse, $w.FfmpegProgress) { $p.Controls.Add($c) }

    # --- page 2: camera ------------------------------------------------------------------
    # The password box is masked, and the password is stored encrypted for this Windows user
    # only (Protect-Secret), never as plain text in the settings file.
    $p = $w.Pages[1]
    $p.Controls.Add((New-UiControl -Type Label -Text 'Camera address (the IP shown in the NearStream app):' -X 0 -Y 0 -W 530 -H 26))
    $w.HostBox = New-UiControl -Type TextBox -Text "$($settings.CameraHost)" -X 0 -Y 28 -W 300 -H 28
    $p.Controls.Add($w.HostBox)
    $p.Controls.Add((New-UiControl -Type Label -Text 'Camera login (leave empty if the camera has none):' -X 0 -Y 70 -W 530 -H 26))
    $w.UserBox = New-UiControl -Type TextBox -Text "$($settings.Username)" -X 0 -Y 98 -W 240 -H 28
    $w.PassBox = New-UiControl -Type TextBox -X 250 -Y 98 -W 240 -H 28 -Props @{ UseSystemPasswordChar = $true }
    $w.CheckButton = New-UiControl -Type Button -Text 'Check camera' -X 0 -Y 150 -W 220 -H 44
    # Advanced settings (stream port and path) stay hidden: the VM33 defaults are right for the
    # camera PulpitCam is tested with. Other RTSP cameras may need different values.
    $w.AdvancedButton = New-UiControl -Type Button -Text 'Advanced settings...' -X 230 -Y 150 -W 220 -H 44
    $w.AdvancedPanel = New-UiControl -Type Panel -X 0 -Y 204 -W 530 -H 90 -Props @{ Visible = $false }
    $w.AdvancedPanel.Controls.Add((New-UiControl -Type Label -Text 'Port:' -X 0 -Y 4 -W 60 -H 26))
    $w.PortBox = New-UiControl -Type TextBox -Text "$($settings.CameraPort)" -X 60 -Y 0 -W 90 -H 28
    $w.AdvancedPanel.Controls.Add($w.PortBox)
    $w.AdvancedPanel.Controls.Add((New-UiControl -Type Label -Text 'Path:' -X 180 -Y 4 -W 60 -H 26))
    $w.PathBox = New-UiControl -Type TextBox -Text "$($settings.CameraPath)" -X 240 -Y 0 -W 290 -H 28
    $w.AdvancedPanel.Controls.Add($w.PathBox)
    $w.AdvancedPanel.Controls.Add((New-UiControl -Type Label -Text 'The VM33 uses port 554 and path /live/mainstream. Other cameras: see the camera manual for its RTSP address.' -X 0 -Y 34 -W 530 -H 52 -Props @{ AutoSize = $false }))
    $w.CheckResult = New-UiControl -Type Label -X 0 -Y 204 -W 530 -H 120 -Props @{ AutoSize = $false }
    foreach ($c in $w.UserBox, $w.PassBox, $w.CheckButton, $w.AdvancedButton, $w.AdvancedPanel, $w.CheckResult) { $p.Controls.Add($c) }

    # --- page 3: save location -----------------------------------------------------------
    # One radio button per cloud folder found on this PC, plus "this PC only" and "choose a
    # folder". Recordings always go into a "Sermons" subfolder so they never mix with the
    # church's other files.
    $p = $w.Pages[2]
    $p.Controls.Add((New-UiControl -Type Label -Text 'Where should recordings be saved?' -X 0 -Y 0 -W 530 -H 26))
    $y = 32
    $choices = @()
    foreach ($cf in @(Get-CloudFolders)) { $choices += [pscustomobject]@{ Text = "$($cf.Name)  ($($cf.Path))"; Path = $cf.Path } }
    $docs = [Environment]::GetFolderPath('MyDocuments')
    $choices += [pscustomobject]@{ Text = "This PC only  ($docs\PulpitCam)"; Path = (Join-Path $docs 'PulpitCam') }
    foreach ($ch in $choices) {
        $rb = New-UiControl -Type RadioButton -Text $ch.Text -X 0 -Y $y -W 530 -H 30 -Props @{ Tag = $ch.Path }
        $p.Controls.Add($rb); $w.SaveRadios += $rb; $y += 34
    }
    $w.ChooseRadio = New-UiControl -Type RadioButton -Text 'Choose a folder...' -X 0 -Y $y -W 530 -H 30 -Props @{ Tag = '' }
    $p.Controls.Add($w.ChooseRadio); $w.SaveRadios += $w.ChooseRadio
    $w.SaveNote = New-UiControl -Type Label -X 0 -Y ($y + 40) -W 530 -H 60 -Props @{ AutoSize = $false }
    $p.Controls.Add($w.SaveNote)

    # --- page 4: splitting ---------------------------------------------------------------
    # Splitting keeps each file a manageable size to upload and edit, and limits the damage if
    # one file is ever damaged. 30 minutes is the default; the saved choice is pre-selected.
    $p = $w.Pages[3]
    $p.Controls.Add((New-UiControl -Type Label -Text 'Split long recordings into smaller files?' -X 0 -Y 0 -W 530 -H 26))
    $w.SplitRadios = @()
    $y = 36
    foreach ($opt in @(@('Do not split', 0), @('Every 15 minutes', 15), @('Every 30 minutes (recommended)', 30), @('Every 60 minutes', 60))) {
        $rb = New-UiControl -Type RadioButton -Text $opt[0] -X 0 -Y $y -W 400 -H 30 -Props @{ Tag = [int]$opt[1]; Checked = ([int]$opt[1] -eq [int]$settings.SplitMinutes) }
        $p.Controls.Add($rb); $w.SplitRadios += $rb; $y += 36
    }
    if (-not ($w.SplitRadios | Where-Object { $_.Checked })) { $w.SplitRadios[2].Checked = $true }

    # --- page 5: summary -----------------------------------------------------------------
    $w.Summary = New-UiControl -Type Label -X 0 -Y 0 -W 530 -H 200 -Props @{ AutoSize = $false }
    $w.Pages[4].Controls.Add($w.Summary)

    # --- navigation buttons --------------------------------------------------------------
    $w.Back = New-UiControl -Type Button -Text '< Back' -X 250 -Y 420 -W 100 -H 40
    $w.Next = New-UiControl -Type Button -Text 'Next >' -X 360 -Y 420 -W 100 -H 40
    $w.Cancel = New-UiControl -Type Button -Text 'Cancel' -X 470 -Y 420 -W 80 -H 40
    foreach ($c in $w.Back, $w.Next, $w.Cancel) { $w.Form.Controls.Add($c) }

    # --- events --------------------------------------------------------------------------
    # Every handler body runs through Invoke-UiAction so a failure shows a sentence, not a crash.
    $w.FfmpegSetup.Add_Click({ Invoke-UiAction -What 'set up ffmpeg' -Action {
        $path = Invoke-FfmpegSetup -AppDir $script:Wiz.AppDir -ProgressLabel $script:Wiz.FfmpegProgress
        if ($path) { $script:Wiz.FfmpegPath = $path; $script:Wiz.UserFfmpeg = $false; Update-WizardFfmpegPage }
    } })
    $w.FfmpegBrowse.Add_Click({ Invoke-UiAction -What 'choose ffmpeg' -Action {
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Filter = 'ffmpeg.exe|ffmpeg.exe'
        if ($dlg.ShowDialog($script:Wiz.Form) -eq 'OK') { $script:Wiz.FfmpegPath = $dlg.FileName; $script:Wiz.UserFfmpeg = $true; Update-WizardFfmpegPage }
    } })
    $w.CheckButton.Add_Click({ Invoke-UiAction -What 'check the camera' -Action {
        $wz = $script:Wiz
        $typedHost = ConvertTo-CameraHost -Text $wz.HostBox.Text
        if (-not $typedHost) { $wz.CheckResult.Text = 'Please type the camera address first.'; return }
        $wz.Settings.CameraHost = $typedHost
        $wz.Settings.Username = $wz.UserBox.Text.Trim()
        if (-not (Set-WizardAdvanced)) { return }
        # A blank password box keeps the saved one; a typed one replaces it (encrypted by Windows DPAPI).
        if ($wz.PassBox.Text) { $wz.Settings.PasswordProtected = Protect-Secret -Plain $wz.PassBox.Text }
        if (-not $wz.Settings.Username) { $wz.Settings.PasswordProtected = '' }
        $wz.CheckResult.Text = 'Checking...'
        $r = Test-CameraFromSettings -Settings $wz.Settings -FfmpegPath $wz.FfmpegPath
        $wz.CheckResult.Text = if ($r.Ok) { "Camera is working.`r`n$(Format-StreamInfo -Result $r)" } else { $r.Message }
    } })
    $w.AdvancedButton.Add_Click({ Invoke-UiAction -What 'show advanced settings' -Action {
        Show-WizardAdvanced -Show (-not $script:Wiz.AdvancedPanel.Visible)
    } })
    foreach ($rb in $w.SaveRadios) {
        $rb.Add_CheckedChanged({
            param($sender, $e)
            # $sender (the radio button that changed) is passed in explicitly: a nested script
            # block cannot be relied on to see the handler's own parameters.
            Invoke-UiAction -What 'choose the save location' -ArgumentList @($sender) -Action {
                param($radio)
                $wz = $script:Wiz
                if (-not $radio.Checked) { return }
                $base = "$($radio.Tag)"
                if (-not $base) {
                    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
                    $dlg.Description = 'Choose where recordings should be saved'
                    if ($dlg.ShowDialog($wz.Form) -ne 'OK') { return }
                    $base = $dlg.SelectedPath
                }
                $wz.SavePath = Join-Path $base 'Sermons'
                $wz.SaveNote.Text = "Recordings will be saved in:`r`n$($wz.SavePath)"
                $wz.Next.Enabled = $true
            }
        })
    }
    $w.Back.Add_Click({ Select-WizardPage -Index ($script:Wiz.Index - 1) })
    $w.Next.Add_Click({ Invoke-UiAction -What 'continue' -Action {
        $wz = $script:Wiz
        if ($wz.Index -eq 3) { $wz.Settings.SplitMinutes = [int](($wz.SplitRadios | Where-Object { $_.Checked } | Select-Object -First 1).Tag) }
        if ($wz.Index -eq 1 -and -not $wz.CheckResult.Text.StartsWith('Camera is working')) {
            $ans = Show-Message -Owner $wz.Form -Buttons YesNo -Icon Question -Text 'The camera has not been checked successfully. Continue anyway?'
            if ($ans -ne 'Yes') { return }
            $typedHost = ConvertTo-CameraHost -Text $wz.HostBox.Text
            if ($typedHost) { $wz.Settings.CameraHost = $typedHost }
            [void](Set-WizardAdvanced)
        }
        elseif ($wz.Index -eq 1 -and -not (Set-WizardAdvanced)) { return }   # keep any port/path edited after the check
        if ($wz.Index -eq 4) {
            if (Complete-Wizard) { $wz.Result = $true; $wz.Form.Close() }
            return
        }
        Select-WizardPage -Index ($wz.Index + 1)
    } })
    $w.Cancel.Add_Click({ $script:Wiz.Form.Close() })

    # Show page 1 first. Nothing is written to disk until Finish, so Cancel is always safe.
    Update-WizardFfmpegPage
    Select-WizardPage -Index 0
    [void]$w.Form.ShowDialog()
    return [bool]$w.Result
}

function Show-WizardAdvanced {
    <#
    .SYNOPSIS
        Shows or hides the Advanced (port and path) boxes on the wizard's camera page.
    .DESCRIPTION
        The check result text sits in the same place as the Advanced boxes, so it moves down
        while they are showing and back up when they are hidden.
    #>
    param([bool]$Show)
    $w = $script:Wiz
    $w.AdvancedPanel.Visible = $Show
    $w.CheckResult.Location = New-Object System.Drawing.Point(0, $(if ($Show) { 300 } else { 204 }))
    $w.CheckResult.Size = New-Object System.Drawing.Size(530, $(if ($Show) { 40 } else { 120 }))
}

function Set-WizardAdvanced {
    <#
    .SYNOPSIS
        Copies the Advanced port and path boxes into the wizard's settings; $false if the port is invalid.
    .DESCRIPTION
        On an invalid port the Advanced boxes are shown and the problem is written where the
        camera check result goes, so the person sees exactly which box to fix.
    #>
    $w = $script:Wiz
    $adv = Read-AdvancedCameraBoxes -PortText $w.PortBox.Text -PathText $w.PathBox.Text
    if (-not $adv.Ok) {
        Show-WizardAdvanced -Show $true
        $w.CheckResult.Text = $adv.Message
        return $false
    }
    $w.Settings.CameraPort = $adv.Port
    $w.Settings.CameraPath = $adv.Path
    $w.PathBox.Text = $adv.Path
    return $true
}

function Update-WizardFfmpegPage {
    <#
    .SYNOPSIS
        Updates wizard page 1 to show whether ffmpeg is ready, hiding the setup buttons once it is.
    .DESCRIPTION
        The spec asks for the setup button to appear ONLY when ffmpeg is missing, so a PC that
        already has it shows just a green "ffmpeg found" line.
    #>
    $w = $script:Wiz
    $have = [bool]$w.FfmpegPath
    $w.FfmpegLabel.Text = if ($have) { "ffmpeg found:`r`n$($w.FfmpegPath)" } else { 'PulpitCam needs a free video tool called ffmpeg. It is not on this PC yet.' }
    $w.FfmpegLabel.ForeColor = if ($have) { ConvertTo-UiColor '#2E7D32' } else { [System.Drawing.Color]::Black }
    $w.FfmpegSetup.Visible = -not $have
    $w.FfmpegBrowse.Visible = -not $have
    if ($w.Index -eq 0) { $w.Next.Enabled = $have }
}

Export-ModuleMember -Function Get-ButtonState, Show-MainWindow, Show-SetupWizard
