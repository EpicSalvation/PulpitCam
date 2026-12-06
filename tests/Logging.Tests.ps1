# Logging.Tests.ps1 -- Task 1: the log must be written, rotated, and must NEVER throw.
# WHY the "never throws" test matters: logging is called from inside the recording loop;
# a full disk or a locked log file must not be able to stop a sermon recording.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Logging.psm1') -Force
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("pc-log-" + [guid]::NewGuid().ToString('N'))
}
AfterAll { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Write-Log' {
    It 'appends a line with the level and message to a log file in the directory' {
        Initialize-Log -Directory $tmp
        Write-Log -Level Warn -Message 'camera went away'
        $files = Get-ChildItem -LiteralPath $tmp -Filter 'pulpitcam-*.log'
        $files | Should -HaveCount 1
        $text = Get-Content -LiteralPath $files[0].FullName -Raw
        $text | Should -Match 'Warn'
        $text | Should -Match 'camera went away'
    }
    It 'does not throw when the log directory cannot be created' {
        # A path whose parent is a regular file can never be created as a directory.
        $blocker = Join-Path $tmp 'iam-a-file'
        Set-Content -LiteralPath $blocker -Value 'x'
        { Initialize-Log -Directory (Join-Path $blocker 'logs'); Write-Log -Level Error -Message 'still fine' } | Should -Not -Throw
    }
    It 'masks camera credentials so a password never reaches the log file' {
        $dir = Join-Path $tmp 'mask'
        Initialize-Log -Directory $dir
        Write-Log -Level Info -Message 'opening rtsp://church:s3cret@192.168.1.50:554/live/mainstream now'
        $text = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $dir -Filter 'pulpitcam-*.log')[0].FullName -Raw
        $text | Should -Not -Match 's3cret'
        $text | Should -Match '192\.168\.1\.50'
    }
    It 'removes pulpitcam logs older than KeepDays but leaves other files alone' {
        $dir = Join-Path $tmp 'rotate'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $old = Join-Path $dir 'pulpitcam-2020-01-01.log'
        $other = Join-Path $dir 'precious-recording.mkv'
        Set-Content -LiteralPath $old -Value 'old'
        Set-Content -LiteralPath $other -Value 'keep me'
        (Get-Item -LiteralPath $old).LastWriteTime = (Get-Date).AddDays(-40)
        (Get-Item -LiteralPath $other).LastWriteTime = (Get-Date).AddDays(-400)
        Initialize-Log -Directory $dir -KeepDays 30
        $old | Should -Not -Exist
        $other | Should -Exist
    }
}
