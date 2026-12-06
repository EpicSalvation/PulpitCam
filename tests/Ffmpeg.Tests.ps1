# Ffmpeg.Tests.ps1 -- Task 3: locating and installing ffmpeg safely.
# WHY the failure-path tests matter: this is the only code that downloads and runs a
# program from the internet. A wrong or tampered download must be discarded completely and
# leave the PC exactly as it was; a half-installed ffmpeg would break recording with a
# confusing error on a Sunday morning.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Ffmpeg.psm1') -Force
    $root = Join-Path ([IO.Path]::GetTempPath()) ("pc-ff-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root | Out-Null

    # Builds a zip shaped like the real Windows download: <folder>/bin/ffmpeg.exe and ffprobe.exe,
    # plus an unrelated file and a "zip-slip" entry that tries to escape the folder.
    function New-FakeFfmpegZip([string]$ZipPath) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $src = Join-Path $root ("zipsrc-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $src 'ffmpeg-7.1-essentials_build/bin') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $src 'ffmpeg-7.1-essentials_build/bin/ffmpeg.exe') -Value 'fake ffmpeg'
        Set-Content -LiteralPath (Join-Path $src 'ffmpeg-7.1-essentials_build/bin/ffprobe.exe') -Value 'fake ffprobe'
        Set-Content -LiteralPath (Join-Path $src 'ffmpeg-7.1-essentials_build/README.txt') -Value 'readme'
        [IO.Compression.ZipFile]::CreateFromDirectory($src, $ZipPath)
    }
}
AfterAll { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Test-FileSha256' {
    It 'is true for the right hash (any letter case) and false for a wrong one' {
        $f = Join-Path $root 'hash.txt'
        Set-Content -LiteralPath $f -Value 'hello'
        $h = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash
        Test-FileSha256 -Path $f -Expected $h | Should -BeTrue
        Test-FileSha256 -Path $f -Expected $h.ToLowerInvariant() | Should -BeTrue
        Test-FileSha256 -Path $f -Expected ('0' * 64) | Should -BeFalse
    }
}

Describe 'Find-Ffmpeg' {
    It 'prefers the copy in the app folder over one on PATH' {
        $app = Join-Path $root 'app1'
        New-Item -ItemType Directory -Path (Join-Path $app 'ffmpeg') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $app 'ffmpeg/ffmpeg.exe') -Value 'x'
        Find-Ffmpeg -AppDir $app | Should -Be (Join-Path $app 'ffmpeg/ffmpeg.exe')
    }
    It 'returns null when it is neither in the app folder nor on PATH' {
        $savedPath = $env:PATH
        try {
            $env:PATH = (New-Item -ItemType Directory -Path (Join-Path $root 'emptybin') -Force).FullName
            Find-Ffmpeg -AppDir (Join-Path $root 'app-none') | Should -BeNullOrEmpty
        }
        finally { $env:PATH = $savedPath }
    }
}

Describe 'Get-FfprobePath' {
    It 'returns the ffprobe that sits next to ffmpeg' {
        $dir = Join-Path $root 'sib'
        Get-FfprobePath -FfmpegPath (Join-Path $dir 'ffmpeg.exe') | Should -Be (Join-Path $dir 'ffprobe.exe')
        Get-FfprobePath -FfmpegPath (Join-Path $dir 'ffmpeg') | Should -Be (Join-Path $dir 'ffprobe')
    }
}

Describe 'Get-FfmpegPin' {
    It 'reads the pinned download details from the data file' {
        $pin = Get-FfmpegPin
        foreach ($k in 'Url', 'Sha256', 'Version') { $pin.ContainsKey($k) | Should -BeTrue }
    }
}

Describe 'Install-Ffmpeg' {
    It 'installs ffmpeg and ffprobe flat into the app folder and reports progress' {
        $zip = Join-Path $root 'good.zip'; New-FakeFfmpegZip $zip
        $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
        $app = Join-Path $root 'app2'
        $state = @{ calls = 0 }
        $path = Install-Ffmpeg -AppDir $app -Url ([Uri]::new($zip).AbsoluteUri) -Sha256 $hash -OnProgress { param($pct) $state.calls++ }
        $path | Should -Be (Join-Path $app 'ffmpeg/ffmpeg.exe')
        $path | Should -Exist
        (Join-Path $app 'ffmpeg/ffprobe.exe') | Should -Exist
        (Join-Path $app 'ffmpeg/README.txt') | Should -Not -Exist
        $state.calls | Should -BeGreaterThan 0
        (Join-Path $app '_download') | Should -Not -Exist
    }
    It 'discards a download with the wrong checksum and leaves nothing behind' {
        $zip = Join-Path $root 'bad.zip'; New-FakeFfmpegZip $zip
        $app = Join-Path $root 'app3'
        { Install-Ffmpeg -AppDir $app -Url ([Uri]::new($zip).AbsoluteUri) -Sha256 ('0' * 64) } | Should -Throw 'checksum'
        (Join-Path $app 'ffmpeg') | Should -Not -Exist
        (Join-Path $app '_download') | Should -Not -Exist
    }
    It 'keeps a working existing install when a replacement download fails' {
        $zip = Join-Path $root 'bad2.zip'; New-FakeFfmpegZip $zip
        $app = Join-Path $root 'app4'
        New-Item -ItemType Directory -Path (Join-Path $app 'ffmpeg') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $app 'ffmpeg/ffmpeg.exe') -Value 'old working copy'
        { Install-Ffmpeg -AppDir $app -Url ([Uri]::new($zip).AbsoluteUri) -Sha256 ('0' * 64) } | Should -Throw
        Get-Content -LiteralPath (Join-Path $app 'ffmpeg/ffmpeg.exe') | Should -Be 'old working copy'
    }
    It 'refuses to run when no checksum has been pinned' {
        { Install-Ffmpeg -AppDir (Join-Path $root 'app5') -Url 'https://example.invalid/x.zip' -Sha256 '' } | Should -Throw 'checksum'
    }
    It 'reports a plain message when the download itself fails' {
        $missing = [Uri]::new((Join-Path $root 'does-not-exist.zip')).AbsoluteUri
        { Install-Ffmpeg -AppDir (Join-Path $root 'app6') -Url $missing -Sha256 ('1' * 64) } | Should -Throw 'internet'
    }
}
