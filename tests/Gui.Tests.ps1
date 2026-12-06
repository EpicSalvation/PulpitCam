# Gui.Tests.ps1 -- Task 8: the only GUI logic that can run off Windows.
# WHY only Get-ButtonState: it decides what the one big button says and does, which is the
# whole volunteer experience ("click once to check, once to start, once to stop"). Keeping that
# decision in a pure function means it is unit-tested here, while the WinForms layer on top of it
# stays thin and is covered by docs/windows-checklist.md on a real Windows PC.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Gui.psm1') -Force
    # Builds the AppState hashtable with sensible "everything fine" defaults, overridden per test.
    function New-AppState([hashtable]$Over = @{}) {
        $s = @{ FfmpegPresent = $true; SetupDone = $true; CameraChecked = $false; RecorderState = 'Idle' }
        foreach ($k in $Over.Keys) { $s[$k] = $Over[$k] }
        return $s
    }
}

Describe 'Get-ButtonState' {
    It 'offers setup when ffmpeg is missing, whatever else is true' {
        $b = Get-ButtonState -AppState (New-AppState @{ FfmpegPresent = $false; CameraChecked = $true })
        $b.Action | Should -Be 'Setup'
        $b.Enabled | Should -BeTrue
    }
    It 'offers setup when the first-run wizard has not been completed' {
        (Get-ButtonState -AppState (New-AppState @{ SetupDone = $false })).Action | Should -Be 'Setup'
    }
    It 'says "Check camera" in blue before the camera has been checked' {
        $b = Get-ButtonState -AppState (New-AppState)
        $b.Action | Should -Be 'Check'
        $b.Text | Should -Be 'Check camera'
        $b.Color | Should -Be '#1565C0'
    }
    It 'turns into a green "Start recording" once the check passed' {
        $b = Get-ButtonState -AppState (New-AppState @{ CameraChecked = $true })
        $b.Action | Should -Be 'Start'
        $b.Text | Should -Be 'Start recording'
        $b.Color | Should -Be '#2E7D32'
    }
    It 'is a red "Stop recording" in every state where recording is wanted' {
        foreach ($st in 'Recording', 'Reconnecting', 'CameraLost') {
            $b = Get-ButtonState -AppState (New-AppState @{ CameraChecked = $true; RecorderState = $st })
            $b.Action | Should -Be 'Stop'
            $b.Text | Should -Be 'Stop recording'
            $b.Color | Should -Be '#C62828'
            $b.Enabled | Should -BeTrue
        }
    }
    It 'goes back to "Check camera" after a recording has stopped, even if the old check passed' {
        $b = Get-ButtonState -AppState (New-AppState @{ CameraChecked = $true; RecorderState = 'Stopped' })
        $b.Action | Should -Be 'Check'
    }
    It 'is disabled while a stop is in progress' {
        $b = Get-ButtonState -AppState (New-AppState @{ RecorderState = 'Stopping' })
        $b.Action | Should -Be 'Busy'
        $b.Enabled | Should -BeFalse
    }
}

Describe 'Main window size' {
    It 'fits on a 1366x768 laptop screen (the usual size of the cheap, old PCs this targets)' {
        # WinForms cannot run off Windows, so this reads the layout number from the source.
        # 768 px of screen minus the taskbar (~40) and title bar (~31) leaves ~690; stay under 700.
        $src = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/Gui.psm1') -Raw
        $m = [regex]::Match($src, "New-UiControl -Type Form -Text 'PulpitCam' -W \d+ -H (\d+)")
        $m.Success | Should -BeTrue
        (([int]$m.Groups[1].Value) -lt 700) | Should -BeTrue
    }
}
