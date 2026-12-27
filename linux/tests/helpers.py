"""helpers.py -- shared test utilities (counterpart of ../../tests/Helpers.ps1).

WHY: several test files need a real, tiny video to feed ffmpeg/ffprobe, and the same "is ffmpeg
available?" check. Keeping them here avoids copy-pasting them into each file.

Tests that need ffmpeg are SKIPPED (not failed) when it is missing, so the pure-logic tests can
still run anywhere; but on the machine that will record, install ffmpeg and run them all.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import time

# Make `import pulpitcam` work when the tests are run from any folder.
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

# Send the app's log to a throwaway folder for the whole test run, so test output is not
# flooded with log lines and no test ever writes into the real ~/.local/share/pulpitcam.
from pulpitcam import applog  # noqa: E402  (needs the sys.path line above)
TEST_LOG_DIR = tempfile.mkdtemp(prefix="pulpitcam-test-logs-")
applog.initialize_log(TEST_LOG_DIR)

FFMPEG = shutil.which("ffmpeg")
FFPROBE = shutil.which("ffprobe")
HAS_FFMPEG = bool(FFMPEG and FFPROBE)

# Makes a file behave like a never-ending live feed: read at real-time speed, loop forever.
LIVE_INPUT_ARGS = ["-re", "-stream_loop", "-1"]


def make_temp_dir(test_case, prefix="pulpitcam-test-"):
    """A fresh temporary folder that is deleted when the test finishes."""
    d = tempfile.mkdtemp(prefix=prefix)
    test_case.addCleanup(shutil.rmtree, d, True)
    return d


def make_test_video(path, seconds=6, audio=True, camera_bitrate=False):
    """Makes a synthetic H.264 (+ AAC) video with ffmpeg's built-in test sources.

    -g 15 = a keyframe every second at 15 fps. Real cameras also send frequent keyframes, and
    stream-copy recording can only split a file at a keyframe, so tests need them too.

    The default is tiny (320x240, ~16 KB/s) so tests are fast. camera_bitrate=True makes a
    720p, 4 Mbit/s video instead, like a real camera. It matters for tests about what survives
    an abrupt end: ffmpeg writes to disk in 256 KB blocks, which a real camera fills in half a
    second but the tiny video takes ~16 seconds to fill, so a tiny-video test would wrongly
    report that everything was lost.
    """
    size, rate = ("1280x720", 30) if camera_bitrate else ("320x240", 15)
    a = [FFMPEG, "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=duration={}:size={}:rate={}".format(seconds, size, rate)]
    if audio:
        a += ["-f", "lavfi", "-i", "sine=frequency=440:duration={}".format(seconds)]
    a += ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", str(rate), "-keyint_min", str(rate)]
    if camera_bitrate:
        a += ["-preset", "ultrafast", "-b:v", "4M", "-minrate", "4M", "-maxrate", "4M", "-bufsize", "2M"]
    if audio:
        a += ["-c:a", "aac"]
    a.append(path)
    subprocess.run(a, check=True, timeout=60)


def is_playable(path):
    """True when ffprobe can read a video stream out of the file (the recording is usable)."""
    out = subprocess.run([FFPROBE, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name",
                          "-of", "csv=p=0", path], capture_output=True, text=True, timeout=30).stdout
    return bool(out.strip())


def mkvs(folder):
    try:
        return sorted(n for n in os.listdir(folder) if n.endswith(".mkv"))
    except OSError:
        return []


def tick_until(session, condition, timeout_sec):
    """Calls session.tick() about every 0.5 s until condition() is true or time runs out.

    Returns the list of states seen, so a test can check the recorder went THROUGH a state
    (for example Reconnecting on the way to CameraLost).
    """
    seen = []
    deadline = time.monotonic() + timeout_sec
    while time.monotonic() < deadline:
        state = session.tick()
        if not seen or seen[-1] != state:
            seen.append(state)
        if condition():
            break
        time.sleep(0.5)
    return seen


def count_video_packets(path):
    """How many video frames ffprobe can read from a file, even one that was cut off (no trailer)."""
    out = subprocess.run([FFPROBE, "-v", "error", "-select_streams", "v:0", "-count_packets", "-show_entries",
                          "stream=nb_read_packets", "-of", "csv=p=0", path], capture_output=True, text=True, timeout=60).stdout
    try:
        return int(out.strip().split(",")[0])
    except ValueError:
        return 0
