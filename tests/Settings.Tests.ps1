# Settings.Tests.ps1 -- Task 1: settings persistence and the camera URL.
# WHY these cases: the settings file is what makes a normal Sunday "click, click"; if it
# is ever corrupt the app must still start (with defaults), and the RTSP URL must survive
# any password a church might choose (Review Focus 1) and any way of typing the address
# (Review Focus 5).
$onWindows = ([Environment]::OSVersion.Platform -eq 'Win32NT')

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Settings.psm1') -Force
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("pc-set-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
}
AfterAll { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Get-DefaultSettings' {
    It 'matches the documented defaults' {
        $d = Get-DefaultSettings
        $d.CameraHost | Should -Be ''
        $d.CameraPort | Should -Be 554
        $d.CameraPath | Should -Be '/live/mainstream'
        $d.SplitMinutes | Should -Be 30
        $d.SetupDone | Should -BeFalse
        foreach ($k in 'Username', 'PasswordProtected', 'SaveFolder', 'FfmpegPath') { $d.ContainsKey($k) | Should -BeTrue }
    }
}

Describe 'Save-Settings and Get-Settings' {
    It 'round-trips values and leaves no temp file behind' {
        $p = Join-Path $tmp 'a/settings.json'          # parent folder does not exist yet
        $s = Get-DefaultSettings; $s.CameraHost = '192.168.1.50'; $s.SplitMinutes = 60
        Save-Settings -Path $p -Settings $s
        $back = Get-Settings -Path $p
        $back.CameraHost | Should -Be '192.168.1.50'
        $back.SplitMinutes | Should -Be 60
        @(Get-ChildItem -LiteralPath (Split-Path $p) -Filter '*.tmp') | Should -HaveCount 0
    }
    It 'returns defaults when the file is missing, without creating a .bad file' {
        $p = Join-Path $tmp 'missing.json'
        (Get-Settings -Path $p).SplitMinutes | Should -Be 30
        "$p.bad" | Should -Not -Exist
    }
    It 'returns defaults for a corrupt file and keeps the corrupt copy as .bad' {
        $p = Join-Path $tmp 'corrupt.json'
        Set-Content -LiteralPath $p -Value 'this is { not json'
        (Get-Settings -Path $p).CameraPort | Should -Be 554
        "$p.bad" | Should -Exist
    }
    It 'fills keys missing from an older settings file with defaults' {
        $p = Join-Path $tmp 'partial.json'
        Set-Content -LiteralPath $p -Value '{"CameraHost":"10.0.0.9"}'
        $s = Get-Settings -Path $p
        $s.CameraHost | Should -Be '10.0.0.9'
        $s.SplitMinutes | Should -Be 30
    }
}

Describe 'ConvertTo-CameraHost' {
    It 'normalises the ways people type the camera address' {
        ConvertTo-CameraHost -Text '  192.168.1.50 ' | Should -Be '192.168.1.50'
        ConvertTo-CameraHost -Text 'rtsp://192.168.1.50:554/live/mainstream' | Should -Be '192.168.1.50'
        ConvertTo-CameraHost -Text '192.168.1.50:554' | Should -Be '192.168.1.50'
        ConvertTo-CameraHost -Text '' | Should -Be ''
    }
}

Describe 'ConvertTo-CameraPort' {
    It 'accepts whole numbers from 1 to 65535, ignoring spaces' {
        ConvertTo-CameraPort ' 554 ' | Should -Be 554
        ConvertTo-CameraPort '1' | Should -Be 1
        ConvertTo-CameraPort '65535' | Should -Be 65535
    }
    It 'returns $null for anything that is not a usable port' {
        foreach ($bad in '', 'abc', '0', '65536', '-1', '5.5', '554x', '123456') {
            ConvertTo-CameraPort $bad | Should -BeNullOrEmpty
        }
    }
}

Describe 'ConvertTo-CameraPath' {
    It 'always gives a path that starts with one slash' {
        ConvertTo-CameraPath 'live/ch0' | Should -Be '/live/ch0'
        ConvertTo-CameraPath '  /live/ch0 ' | Should -Be '/live/ch0'
        ConvertTo-CameraPath '' | Should -Be '/'
    }
    It 'keeps only the path when a whole rtsp address was pasted' {
        ConvertTo-CameraPath 'rtsp://192.168.1.50:554/live/ch0' | Should -Be '/live/ch0'
        ConvertTo-CameraPath 'rtsp://192.168.1.50' | Should -Be '/'
    }
}

Describe 'Get-CameraUrl' {
    It 'builds the plain URL when there are no credentials' {
        $s = Get-DefaultSettings; $s.CameraHost = '192.168.1.50'
        Get-CameraUrl -Settings $s | Should -Be 'rtsp://192.168.1.50:554/live/mainstream'
    }
    It 'URL-encodes a password and username containing special characters' {
        $s = Get-DefaultSettings; $s.CameraHost = '192.168.1.50'; $s.Username = 'church'; $s.PasswordProtected = 'x'
        $url = Get-CameraUrl -Settings $s -Unprotect { param($p) 'p@ss:/w#rd' }
        $url | Should -Be 'rtsp://church:p%40ss%3A%2Fw%23rd@192.168.1.50:554/live/mainstream'
    }
}

Describe 'Protect-Secret' {
    It 'refuses to pretend on a platform without DPAPI' -Skip:$onWindows {
        { Protect-Secret -Plain 'x' } | Should -Throw 'NotSupported'
    }
    It 'round-trips on Windows' -Skip:(-not $onWindows) {
        Unprotect-Secret -Protected (Protect-Secret -Plain 'p@ss') | Should -Be 'p@ss'
    }
}

Describe 'Save-Settings on Windows PowerShell 5.1' {
    It 'passes a real null string to File.Replace, not a bare $null (which 5.1 turns into "" and throws "path is not of a legal form")' {
        # This only misbehaves on 5.1, which cannot run in the Linux test environment, so the
        # source itself is checked. [NullString]::Value is the only way to pass a null string.
        $src = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/Settings.psm1') -Raw
        $src | Should -Not -Match 'Replace\(\$tmp, \$Path, \$null\)'
        $src | Should -Match 'NullString'
    }
}
