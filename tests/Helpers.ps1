# Helpers.ps1 -- shared test utilities (dot-sourced by test files that need them).
# WHY: several test files need a real, tiny video to feed ffmpeg/ffprobe, and the same
# "is ffmpeg available?" check. Keeping them here avoids copy-pasting them into each file.

function Get-TestFfmpeg {
    # Returns the path of an ffmpeg to test with (from PATH), or $null if none is installed.
    $c = Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $c) { return $null }

    # The app finds ffprobe NEXT TO ffmpeg (they always ship together on Windows). Some Linux
    # machines (like the build sandbox) install them in different folders, so build a small
    # folder of symlinks where they are neighbours. Only needed off Windows.
    $probe = Get-Command ffprobe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $sibling = Join-Path (Split-Path -Parent $c.Source) 'ffprobe'
    if ($probe -and -not (Test-Path -LiteralPath $sibling) -and [Environment]::OSVersion.Platform -ne 'Win32NT') {
        $dir = Join-Path ([IO.Path]::GetTempPath()) 'pulpitcam-test-tools'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        foreach ($pair in @(@('ffmpeg', $c.Source), @('ffprobe', $probe.Source))) {
            $link = Join-Path $dir $pair[0]
            if (-not (Test-Path -LiteralPath $link)) { New-Item -ItemType SymbolicLink -Path $link -Target $pair[1] | Out-Null }
        }
        return (Join-Path $dir 'ffmpeg')
    }
    return $c.Source
}

function Test-PlayableVideo {
    # True when ffprobe can read a video stream out of the file (i.e. the recording is usable).
    param([Parameter(Mandatory = $true)][string]$Path)
    $probe = Join-Path (Split-Path -Parent (Get-TestFfmpeg)) 'ffprobe'
    $out = & $probe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 $Path 2>$null
    return [bool]("$out".Trim())
}

function New-TestVideo {
    # Makes a small synthetic H.264 video (and optionally an AAC audio track) with ffmpeg's
    # built-in test sources, so tests need no sample files checked into the repo.
    param([Parameter(Mandatory = $true)][string]$Path, [int]$Seconds = 3, [switch]$NoAudio)
    $ff = Get-TestFfmpeg
    $a = @('-v', 'error', '-y', '-f', 'lavfi', '-i', "testsrc=duration=${Seconds}:size=320x240:rate=15")
    if (-not $NoAudio) { $a += @('-f', 'lavfi', '-i', "sine=frequency=440:duration=$Seconds") }
    # -g 15 = a keyframe every second at 15 fps. Real cameras also send frequent keyframes,
    # and stream-copy recording can only split a file at a keyframe, so tests need them too.
    $a += @('-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-g', '15', '-keyint_min', '15')
    if (-not $NoAudio) { $a += @('-c:a', 'aac') }
    $a += $Path
    & $ff @a
    if (-not (Test-Path -LiteralPath $Path)) { throw "could not create test video $Path" }
}
