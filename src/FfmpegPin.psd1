# FfmpegPin.psd1 -- the ONE pinned ffmpeg download the app is allowed to install.
#
# WHY A PIN: the setup button downloads a program from the internet and then runs it, so
# it must only ever accept the exact file we chose. Url says where to get it; Sha256 is the
# file's fingerprint. If the downloaded file does not match the fingerprint it is thrown
# away. (A pin proves "this is the file we expected", not that the website is trustworthy.)
#
# !! ACTION NEEDED BEFORE FIRST USE !!
# The build sandbox could not reach the ffmpeg download sites, so Url and Sha256 are left
# EMPTY on purpose. Install-Ffmpeg refuses to run with an empty Sha256, so nothing unsafe
# can happen. To fill them in:
#   1. Pick a release "essentials" build for Windows (for example from gyan.dev or its
#      GitHub mirror, GyanD/codexffmpeg) and copy the direct .zip URL into Url.
#   2. Download it and run:  (Get-FileHash .\the-file.zip -Algorithm SHA256).Hash
#      or copy the hash the publisher lists, and paste it into Sha256.
#   3. Put the version number in Version.
#   4. When you move to a newer ffmpeg, repeat all three steps.
# Until then, the setup wizard also offers "I already have ffmpeg, let me pick it".
@{
    Url     = ''
    Sha256  = ''
    Version = ''
}
