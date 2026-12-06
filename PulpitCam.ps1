# PulpitCam.ps1 -- the program's entry point. Double-click PulpitCam.cmd to run it.
#
# WHAT THIS FILE DOES, in order:
#   1. makes any unexpected error visible (see the try/catch at the bottom),
#   2. starts the log file,
#   3. refuses to run a second copy,
#   4. loads the modules in src\,
#   5. runs the first-time setup wizard if setup was never finished,
#   6. shows the main window.
# All real work lives in the modules; this file only wires them together, so it stays short.
#
# WHY SO MUCH CARE ABOUT ERRORS: PulpitCam.cmd starts PowerShell with its console window HIDDEN.
# If something went wrong here and nobody told the volunteer, it would look as though
# double-clicking the icon simply did nothing. Hence the message box at the bottom.

# Stop on the first error instead of carrying on in a half-working state. Combined with the
# try/catch below, every failure becomes one clear message plus a log entry.
$ErrorActionPreference = 'Stop'

# Where everything lives. The program folder ($PSScriptRoot) holds the code and the downloaded
# ffmpeg; per-user data (settings, logs, the staging folder) goes under LocalApplicationData
# because that folder is always writable, even on a locked-down church PC.
$appDir = $PSScriptRoot
$dataDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'PulpitCam'
$logDir = Join-Path $dataDir 'logs'
$settingsPath = Join-Path $dataDir 'settings.json'

try {
    # Windows Forms must be loaded and "visual styles" switched on BEFORE any window exists,
    # otherwise buttons look like Windows 95. This is also what makes the message boxes below work.
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    # The modules are imported by file path (not by name) so the program works from any
    # folder it was copied to, with nothing installed in the system.
    $src = Join-Path $appDir 'src'
    foreach ($m in 'Logging', 'Settings', 'Windows') {
        Import-Module (Join-Path $src "$m.psm1") -Force -DisableNameChecking
    }

    # Logging first, so anything that fails afterwards leaves a trace for the tech person.
    Initialize-Log -Directory $logDir
    Write-Log -Level Info -Message "PulpitCam starting (PowerShell $($PSVersionTable.PSVersion))."

    # One copy at a time: two copies would fight over the camera and the staging folder.
    if (-not (Enter-SingleInstance -Name 'PulpitCam')) {
        [void][System.Windows.Forms.MessageBox]::Show(
            'PulpitCam is already open. Look for its window on the taskbar.',
            'PulpitCam', 'OK', 'Information')
        return
    }

    # The GUI module imports all the others (recorder, camera, mover...).
    Import-Module (Join-Path $src 'Gui.psm1') -Force -DisableNameChecking

    # First run: guide the tech person through setup. If they cancel, there is nothing useful
    # to show, so exit quietly; setup will be offered again next time.
    $settings = Get-Settings -Path $settingsPath
    if (-not $settings.SetupDone) {
        if (-not (Show-SetupWizard -AppDir $appDir -SettingsPath $settingsPath)) {
            Write-Log -Level Info -Message 'Setup was cancelled.'
            return
        }
    }

    Show-MainWindow -AppDir $appDir -SettingsPath $settingsPath
    Write-Log -Level Info -Message 'PulpitCam closed normally.'
}
catch {
    # Last line of defence. Log the technical detail; show the volunteer one plain sentence.
    $detail = $_ | Out-String
    try { Write-Log -Level Error -Message "Unhandled error: $detail" } catch { }
    try {
        [void][System.Windows.Forms.MessageBox]::Show(
            "PulpitCam hit a problem and could not continue.`n`nDetails are in:`n$logDir`n`n$($_.Exception.Message)",
            'PulpitCam', 'OK', 'Error')
    }
    catch { }
    exit 1
}
