# Camera.Tests.ps1 -- Task 4: the "Check camera" step.
# WHY a local video file stands in for the camera: the check only needs "something ffprobe
# can open", and ffprobe opens a file the same way it opens an rtsp:// address. That lets
# the real probe + still-frame code run here with no camera and no RTSP server.
$hasFfmpeg = [bool](Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue)

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers.ps1')
    Import-Module (Join-Path $PSScriptRoot '../src/Camera.psm1') -Force
    $root = Join-Path ([IO.Path]::GetTempPath()) ("pc-cam-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root | Out-Null
    if (Get-TestFfmpeg) {
        New-TestVideo -Path (Join-Path $root 'av.mp4')
        New-TestVideo -Path (Join-Path $root 'v.mp4') -NoAudio
    }
    Set-Content -LiteralPath (Join-Path $root 'garbage.mp4') -Value 'this is not a video'
}
AfterAll { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Test-CameraStream' {
    It 'passes for video with audio and saves a still frame' -Skip:(-not $hasFfmpeg) {
        $still = Join-Path $root 'still1.jpg'
        $r = Test-CameraStream -FfmpegPath (Get-TestFfmpeg) -Url (Join-Path $root 'av.mp4') -StillPath $still -TimeoutSec 20
        $r.Ok | Should -BeTrue
        $r.Reason | Should -BeNullOrEmpty
        $r.Codec | Should -Be 'h264'
        $r.Width | Should -Be 320
        $r.Height | Should -Be 240
        $r.HasAudio | Should -BeTrue
        $r.StillPath | Should -Be $still
        (Get-Item -LiteralPath $still).Length | Should -BeGreaterThan 0
    }
    It 'passes for video without audio and says there is no audio' -Skip:(-not $hasFfmpeg) {
        $r = Test-CameraStream -FfmpegPath (Get-TestFfmpeg) -Url (Join-Path $root 'v.mp4') -StillPath (Join-Path $root 'still2.jpg') -TimeoutSec 20
        $r.Ok | Should -BeTrue
        $r.HasAudio | Should -BeFalse
    }
    It 'reports NoVideo for something that is not a video' -Skip:(-not $hasFfmpeg) {
        $r = Test-CameraStream -FfmpegPath (Get-TestFfmpeg) -Url (Join-Path $root 'garbage.mp4') -StillPath (Join-Path $root 'still3.jpg') -TimeoutSec 20
        $r.Ok | Should -BeFalse
        $r.Reason | Should -Be 'NoVideo'
    }
    It 'reports Unreachable with a message that names RTSP and the IP address' -Skip:(-not $hasFfmpeg) {
        $r = Test-CameraStream -FfmpegPath (Get-TestFfmpeg) -Url (Join-Path $root 'nothing-here.mp4') -StillPath (Join-Path $root 'still4.jpg') -TimeoutSec 20
        $r.Ok | Should -BeFalse
        $r.Reason | Should -Be 'Unreachable'
        $r.Message | Should -Match 'RTSP'
        $r.Message | Should -Match 'IP address'
    }
    It 'never puts the camera password in its message' -Skip:(-not $hasFfmpeg) {
        $r = Test-CameraStream -FfmpegPath (Get-TestFfmpeg) -Url 'rtsp://church:s3cretPW@127.0.0.1:1/live' -StillPath (Join-Path $root 'still5.jpg') -TimeoutSec 15
        $r.Ok | Should -BeFalse
        $r.Message | Should -Not -Match 's3cretPW'
    }
}

Describe 'ConvertTo-CameraReason' {
    It 'recognises a login problem' { ConvertTo-CameraReason -StderrText 'method DESCRIBE failed: 401 Unauthorized' | Should -Be 'AuthFailed' }
    It 'recognises a timeout' { ConvertTo-CameraReason -StderrText 'Connection timed out' | Should -Be 'Timeout' }
    It 'recognises unreadable data' { ConvertTo-CameraReason -StderrText 'Invalid data found when processing input' | Should -Be 'NoVideo' }
    It 'treats anything else as unreachable' { ConvertTo-CameraReason -StderrText 'Connection refused' | Should -Be 'Unreachable' }
    It 'does not mistake the "timeout=" in a refused-connection message for a timeout' {
        # Real ffmpeg text for a wrong IP or a camera with RTSP turned off.
        ConvertTo-CameraReason -StderrText '[tcp @ 0x1] Connection to tcp://127.0.0.1:9?timeout=0 failed: Connection refused' | Should -Be 'Unreachable'
    }
    It 'still recognises a timeout spelled differently' { ConvertTo-CameraReason -StderrText 'rtsp://x: Operation Timeout' | Should -Be 'Timeout' }
}
