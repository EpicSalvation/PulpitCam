# Proc.Tests.ps1 -- shared "run a program" helper used by the camera check and the recorder.
# WHY these cases: Review Focus 2 -- church PCs have user and folder names with spaces and
# accents ("OneDrive - First Church", "José"). Windows PowerShell 5.1 builds a program's
# command line as ONE string, so every argument must be quoted correctly by us. The tests
# prove it with a real ffmpeg writing into such a folder.
$hasFfmpeg = [bool](Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue)

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    Import-Module (Join-Path $PSScriptRoot '../src/Proc.psm1') -Force
    $root = Join-Path ([IO.Path]::GetTempPath()) ("pc-proc-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root | Out-Null
}
AfterAll { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'ConvertTo-ArgumentString' {
    It 'leaves plain arguments alone and quotes ones with spaces' {
        ConvertTo-ArgumentString -Arguments @('-i', 'a b', 'plain') | Should -Be '-i "a b" plain'
    }
    It 'escapes embedded quotes and quotes empty arguments' {
        ConvertTo-ArgumentString -Arguments @('say "hi"', '') | Should -Be '"say \"hi\"" ""'
    }
    It 'doubles backslashes that would otherwise escape the closing quote' {
        ConvertTo-ArgumentString -Arguments @('C:\My Folder\') | Should -Be '"C:\My Folder\\"'
        ConvertTo-ArgumentString -Arguments @('C:\plain\') | Should -Be 'C:\plain\'
    }
}

Describe 'Invoke-Tool' {
    It 'captures output and the exit code' -Skip:(-not $hasFfmpeg) {
        $r = Invoke-Tool -Path (Get-TestFfmpeg) -Arguments @('-version') -TimeoutSec 20
        $r.ExitCode | Should -Be 0
        $r.TimedOut | Should -BeFalse
        $r.StdOut | Should -Match 'ffmpeg version'
    }
    It 'passes a folder and file name with spaces and accents as single arguments' -Skip:(-not $hasFfmpeg) {
        $dir = Join-Path $root 'OneDrive - First Church José'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $out = Join-Path $dir 'sermon part 01.mp4'
        $r = Invoke-Tool -Path (Get-TestFfmpeg) -Arguments @('-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc=duration=1:size=64x64:rate=5', $out) -TimeoutSec 30
        $r.ExitCode | Should -Be 0
        $out | Should -Exist
    }
    It 'kills a program that outlives the timeout and says so' -Skip:(-not $hasFfmpeg) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-Tool -Path (Get-TestFfmpeg) -Arguments @('-v', 'error', '-re', '-f', 'lavfi', '-i', 'testsrc=size=64x64:rate=5', '-f', 'null', '-') -TimeoutSec 2
        $sw.Stop()
        $r.TimedOut | Should -BeTrue
        $sw.Elapsed.TotalSeconds | Should -BeLike '*'      # it returned at all
        ($sw.Elapsed.TotalSeconds -lt 15) | Should -BeTrue
    }
}
