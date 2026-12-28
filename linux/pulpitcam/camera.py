"""camera.py -- the "Check camera" step (port of src/Camera.psm1, design section 7.2a).

WHY IT EXISTS: before anyone presses Start, we want proof that the camera is reachable, that
it is sending video, and that it is sending SOUND (a sermon with no audio is worthless). The
check also grabs one still picture so the volunteer can see it is the right camera pointed at
the right place. Doing this up front means a wrong address never produces an empty recording
file on a Sunday morning.

WHAT IT DOES NOT DO: it never shows live video. Decoding video continuously would cost the
old, cheap PCs this app targets more CPU than recording itself. One still frame costs almost
nothing.

LINUX DIFFERENCE: the still is saved as a small PNG instead of a JPEG, already scaled to the
window's picture size. Tkinter can display PNG by itself (Tk 8.6) but not JPEG, and scaling
in ffmpeg means no image library (Pillow) has to be installed.
"""

import json
import os
import re
from collections import namedtuple

from .applog import write_log
from .ffmpeg_tools import get_ffprobe_path
from .proc import run_tool

# Same fields as the Windows result object, so the window can show it without special cases.
CameraResult = namedtuple("CameraResult", "ok reason message codec width height has_audio still_path")

# The picture box in the main window is 288x162 (16:9); the still is made to fit inside it.
STILL_WIDTH, STILL_HEIGHT = 288, 162


def to_camera_reason(stderr_text):
    """Turns ffprobe/ffmpeg error text into one of a few simple reason codes.

    The tools' own messages are technical and vary between versions. The window needs only a
    handful of categories, each with a plain-language message: AuthFailed, Timeout, NoVideo, or
    Unreachable (the default, because "can't reach it" is the most likely cause of anything
    unexpected). Order matters: an auth failure often ALSO mentions the connection.
    """
    t = stderr_text or ""
    if re.search(r"401|403|Unauthorized|Forbidden", t):
        return "AuthFailed"
    # Checked BEFORE the timeout test on purpose: ffmpeg's refusal message quotes the URL it tried,
    # "Connection to tcp://10.0.0.5:554?timeout=0 failed: Connection refused", and that
    # "timeout=" would otherwise be read as a timeout. Refused/no route means "can't reach it".
    if re.search(r"Connection refused|No route to host|Network is unreachable|Name or service not known", t):
        return "Unreachable"
    # "timeout" only as a word on its own, never as the "timeout=" URL option mentioned above.
    if re.search(r"timed out|\btimeout\b(?!=)", t, re.IGNORECASE):
        return "Timeout"
    if re.search(r"Invalid data found|moov atom not found|could not find codec", t):
        return "NoVideo"
    return "Unreachable"


def get_camera_message(reason):
    """Returns the plain-language sentence (plus one thing to try) for a reason code.

    Every message names a likely fix, because the person reading it is a volunteer, not a
    technician. None of them include the camera address, so a password inside it can never
    leak onto the screen. Wording is identical to the Windows version on purpose: a church
    with both kinds of PC gets the same instructions from both.
    """
    if reason == "AuthFailed":
        return "The camera did not accept the username or password. Check them in PulpitCam's settings and in the NearStream app."
    if reason == "Timeout":
        return "The camera did not answer in time. Check that it is on and in range of the Wi-Fi, and that the IP address is right."
    if reason == "NoVideo":
        return "Connected, but no usable video came through. In the NearStream app, make sure the RTSP stream is turned on."
    return ("Can't reach the camera. Is it on and on the same Wi-Fi? Make sure the RTSP stream is turned on in the "
            "NearStream app, and check the camera's IP address - it may have changed.")


def _fail(reason, detail):
    # The technical detail goes to the log (credentials masked there); the screen gets the plain message.
    write_log("Camera check failed ({}): {}".format(reason, detail), "Warn")
    return CameraResult(False, reason, get_camera_message(reason), "", 0, 0, False, "")


def test_camera_stream(ffmpeg_path, url, still_path, timeout_sec=10):
    """Opens the camera stream briefly, reports what is in it, and saves one still picture.

    Step 1 asks ffprobe what streams exist (video codec, size, whether audio is present).
    Step 2 asks ffmpeg for a single frame, saved as a PNG at still_path. Both steps have a hard
    time limit so a camera that connects and then goes silent cannot hang the check. url may be
    an rtsp:// address or, for tests, a local video file.
    """
    # RTSP over TCP is far more reliable than UDP on busy Wi-Fi; it only applies to rtsp:// inputs.
    source = ["-i", url]
    if url.startswith("rtsp://"):
        source = ["-rtsp_transport", "tcp"] + source

    # --- Step 1: what is in the stream?
    probe = run_tool(get_ffprobe_path(ffmpeg_path), ["-v", "error", "-show_streams", "-of", "json"] + source,
                     timeout_sec=timeout_sec)
    if probe.timed_out:
        return _fail("Timeout", "ffprobe timed out")
    if probe.exit_code != 0:
        return _fail(to_camera_reason(probe.stderr), probe.stderr.strip())
    try:
        streams = json.loads(probe.stdout).get("streams", [])
    except ValueError:
        return _fail("NoVideo", "ffprobe output was not readable")
    video = next((s for s in streams if s.get("codec_type") == "video"), None)
    if not video:
        return _fail("NoVideo", "no video stream present")
    has_audio = any(s.get("codec_type") == "audio" for s in streams)

    # --- Step 2: one still frame, so a human can confirm it is the right camera.
    try:
        os.remove(still_path)  # never show the PREVIOUS check's picture by mistake
    except OSError:
        pass
    # force_original_aspect_ratio=decrease fits the picture inside the box without stretching;
    # the second scale rounds to even sizes, which some ffmpeg builds' PNG path insists on.
    fit = "scale={}:{}:force_original_aspect_ratio=decrease,scale=trunc(iw/2)*2:trunc(ih/2)*2".format(
        STILL_WIDTH, STILL_HEIGHT)
    still = run_tool(ffmpeg_path, ["-v", "error", "-y"] + source +
                     ["-frames:v", "1", "-an", "-vf", fit, "-update", "1", still_path],
                     timeout_sec=timeout_sec)
    if still.timed_out or still.exit_code != 0 or not os.path.isfile(still_path) or os.path.getsize(still_path) == 0:
        return _fail("NoVideo", "could not decode a picture: {}".format(still.stderr.strip()))

    return CameraResult(True, "", "Camera is working.", str(video.get("codec_name", "")),
                        int(video.get("width") or 0), int(video.get("height") or 0), has_audio, still_path)


def format_stream_info(result):
    """One-line report shown under the picture, e.g. "H264 video, 1920x1080, with sound".

    Lets a tech person confirm at a glance that the stream is the one they expect (and that
    the microphone is actually in it).
    """
    sound = "with sound" if result.has_audio else "NO SOUND found"
    return "{} video, {}x{}, {}".format(result.codec.upper(), result.width, result.height, sound)
