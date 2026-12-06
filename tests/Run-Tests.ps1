# Run-Tests.ps1 -- runs every *.Tests.ps1 under tests/.
#
# WHY: one entry point so "run the tests" is the same command on Windows and in the
# build sandbox. It prefers real Pester 5; if Pester 5 is not installed it falls back
# to the small stand-in runner in tests/support (see MiniPester.ps1 for why it exists).
# Exit code is the number of failed tests, so CI or a script can check it.

param([string]$Path = $PSScriptRoot)

$pester = Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version.Major -ge 5 } | Sort-Object Version -Descending | Select-Object -First 1
if ($pester) {
    # Real Pester 5 found: use it. (Pester 3.4 ships with Windows 10; it is too old for these tests.)
    Import-Module $pester.Path -Force
    $result = Invoke-Pester -Path $Path -Output Detailed -PassThru
    exit $result.FailedCount
}
else {
    Write-Host 'Pester 5 not found; using the stand-in runner (tests/support/MiniPester.ps1).' -ForegroundColor Yellow
    . (Join-Path $PSScriptRoot 'support/MiniPester.ps1')
    $result = Invoke-MiniPester -Path $Path
    exit $result.FailedCount
}
