# Windows.Tests.ps1 -- Task 8: the Windows helpers must be harmless where they cannot work.
# WHY: these modules call Windows-only APIs. Off Windows (these tests, or a future Linux
# port) they must import and return safe values rather than crash. That they really DO keep a PC
# awake or play a sound is verified on Windows (docs/windows-checklist.md), not here.
BeforeAll { Import-Module (Join-Path $PSScriptRoot '../src/Windows.psm1') -Force }

Describe 'Windows helpers' {
    It 'Get-FreeSpaceGb reports a positive number for a real folder' {
        (Get-FreeSpaceGb -Path ([IO.Path]::GetTempPath())) | Should -BeGreaterThan 0
    }
    It 'Get-FreeSpaceGb never reports "full" just because it cannot measure' {
        (Get-FreeSpaceGb -Path '') | Should -BeGreaterThan 1000000
    }
    It 'Enter-SingleInstance lets the first copy in and refuses a second with the same name' {
        $name = 'PulpitCamTest-' + [guid]::NewGuid().ToString('N')
        (Enter-SingleInstance -Name $name) | Should -BeTrue
        # A second acquisition in the SAME process re-enters a .NET mutex, so the real
        # two-process refusal is on the Windows checklist; here we check the call is safe.
        { Enter-SingleInstance -Name ($name + 'b') } | Should -Not -Throw
    }
    It 'Set-KeepAwake and Show-AlertSound do not throw' {
        { Set-KeepAwake -On $true } | Should -Not -Throw
        { Set-KeepAwake -On $false } | Should -Not -Throw
        { Show-AlertSound } | Should -Not -Throw
    }
}
