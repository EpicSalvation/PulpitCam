# Mover.Tests.ps1 -- Task 5: moving finished recordings from local staging to the cloud folder.
# WHY: this is the code that decides whether a sermon survives. The tests are mostly about
# what must NOT happen: no file lost when the destination is missing (Review Focus 3), no
# file overwritten when names collide, no staging copy removed before the copy is verified.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Mover.psm1') -Force
    $root = Join-Path ([IO.Path]::GetTempPath()) ("pc-mv-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root | Out-Null

    # Makes a fresh staging folder holding the named .mkv files, each containing its own name as content.
    function New-Staging([string]$Case, [string[]]$Names) {
        $dir = Join-Path $root "$Case-staging"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        foreach ($n in $Names) { Set-Content -LiteralPath (Join-Path $dir $n) -Value "content of $n" }
        return $dir
    }
}
AfterAll { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Move-FinishedParts' {
    It 'copies, verifies, and only then removes the staging file, creating the destination' {
        $stage = New-Staging 'a' @('p1.mkv')
        $dest = Join-Path $root 'a-dest/Sermons'
        $r = @(Move-FinishedParts -StagingDir $stage -DestinationDir $dest)
        $r | Should -HaveCount 1
        $r[0].Moved | Should -BeTrue
        (Get-Content -LiteralPath (Join-Path $dest 'p1.mkv')) | Should -Be 'content of p1.mkv'
        (Join-Path $stage 'p1.mkv') | Should -Not -Exist
        @(Get-ChildItem -LiteralPath $dest -Filter '*.partial') | Should -HaveCount 0
    }
    It 'leaves excluded names (the file still being written) untouched' {
        $stage = New-Staging 'b' @('done.mkv', 'growing.mkv')
        $dest = Join-Path $root 'b-dest'
        $r = @(Move-FinishedParts -StagingDir $stage -DestinationDir $dest -ExcludeNames @('growing.mkv'))
        $r | Should -HaveCount 1
        (Join-Path $stage 'growing.mkv') | Should -Exist
        (Join-Path $dest 'growing.mkv') | Should -Not -Exist
        (Join-Path $dest 'done.mkv') | Should -Exist
    }
    It 'keeps everything in staging, without throwing, when the destination cannot be used' {
        $stage = New-Staging 'c' @('p1.mkv', 'p2.mkv')
        $blocker = Join-Path $root 'c-blocker'
        Set-Content -LiteralPath $blocker -Value 'i am a file, not a folder'
        $r = @(Move-FinishedParts -StagingDir $stage -DestinationDir (Join-Path $blocker 'Sermons') -RetryCount 1 -RetryDelayMs 10)
        $r | Should -HaveCount 2
        ($r | Where-Object { $_.Moved }) | Should -BeNullOrEmpty
        $r[0].Error | Should -Not -BeNullOrEmpty
        (Join-Path $stage 'p1.mkv') | Should -Exist
        (Join-Path $stage 'p2.mkv') | Should -Exist
    }
    It 'moves the earlier leftovers on a later call once the destination works' {
        $stage = New-Staging 'd' @('p1.mkv')
        $blocker = Join-Path $root 'd-blocker'
        Set-Content -LiteralPath $blocker -Value 'x'
        [void](Move-FinishedParts -StagingDir $stage -DestinationDir (Join-Path $blocker 'S') -RetryCount 1 -RetryDelayMs 10)
        $dest = Join-Path $root 'd-dest'
        $r = @(Move-FinishedParts -StagingDir $stage -DestinationDir $dest)
        $r[0].Moved | Should -BeTrue
        (Join-Path $dest 'p1.mkv') | Should -Exist
    }
    It 'never overwrites a different file that already has the same name' {
        $stage = New-Staging 'e' @('p1.mkv')
        $dest = Join-Path $root 'e-dest'
        New-Item -ItemType Directory -Path $dest | Out-Null
        Set-Content -LiteralPath (Join-Path $dest 'p1.mkv') -Value 'an older, different recording'
        $r = @(Move-FinishedParts -StagingDir $stage -DestinationDir $dest)
        $r[0].Moved | Should -BeTrue
        (Get-Content -LiteralPath (Join-Path $dest 'p1.mkv')) | Should -Be 'an older, different recording'
        @(Get-ChildItem -LiteralPath $dest -Filter '*.mkv') | Should -HaveCount 2
    }
    It 'retries a file that is locked, then reports it and keeps the staging copy' -Skip:([Environment]::OSVersion.Platform -ne 'Win32NT') {
        # Windows-only: Linux does not enforce exclusive file locks between handles the same way.
        $stage = New-Staging 'lock' @('p1.mkv')
        $lock = [System.IO.File]::Open((Join-Path $stage 'p1.mkv'), 'Open', 'Read', 'None')
        try {
            $r = @(Move-FinishedParts -StagingDir $stage -DestinationDir (Join-Path $root 'lock-dest') -RetryCount 2 -RetryDelayMs 50)
            $r[0].Moved | Should -BeFalse
            (Join-Path $stage 'p1.mkv') | Should -Exist
        }
        finally { $lock.Dispose() }
    }
    It 'treats an identical copy that is already there as done' {
        $stage = New-Staging 'f' @('p1.mkv')
        $dest = Join-Path $root 'f-dest'
        New-Item -ItemType Directory -Path $dest | Out-Null
        Copy-Item -LiteralPath (Join-Path $stage 'p1.mkv') -Destination (Join-Path $dest 'p1.mkv')
        $r = @(Move-FinishedParts -StagingDir $stage -DestinationDir $dest)
        $r[0].Moved | Should -BeTrue
        @(Get-ChildItem -LiteralPath $dest -Filter '*.mkv') | Should -HaveCount 1
        (Join-Path $stage 'p1.mkv') | Should -Not -Exist
    }
    It 'reports a missing staging folder as an empty result, not an error' {
        @(Move-FinishedParts -StagingDir (Join-Path $root 'no-such-staging') -DestinationDir (Join-Path $root 'g-dest')) | Should -HaveCount 0
    }
}

Describe 'Get-LeftoverParts' {
    It 'lists .mkv files left in staging and ignores everything else' {
        $stage = New-Staging 'h' @('a.mkv', 'b.mkv')
        Set-Content -LiteralPath (Join-Path $stage 'notes.txt') -Value 'x'
        @(Get-LeftoverParts -StagingDir $stage) | Should -HaveCount 2
        @(Get-LeftoverParts -StagingDir (Join-Path $root 'nope')) | Should -HaveCount 0
    }
}
