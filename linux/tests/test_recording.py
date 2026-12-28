"""test_recording.py -- the camera check and the headless recorder, against a fake "camera".

WHY a looping local video stands in for the camera: ffmpeg treats "-re -stream_loop -1 -i file"
like a live source that never ends, so the real start, stop, split and recovery code runs here
with no camera. These are the tests that protect the sermon recording itself. They mirror
tests/Camera.Tests.ps1 and tests/Recorder.Tests.ps1 of the Windows version.
"""

import os
import shutil
import stat
import time
import unittest

import helpers
from helpers import HAS_FFMPEG, LIVE_INPUT_ARGS, is_playable, make_temp_dir, make_test_video, mkvs, tick_until

from pulpitcam import camera, ffmpeg_tools, recorder
from pulpitcam.recorder import RecorderSession, Sample

needs_ffmpeg = unittest.skipUnless(HAS_FFMPEG, "ffmpeg/ffprobe not installed")


class PureRecorderTests(unittest.TestCase):
    def test_arguments_are_a_stream_copy_segment_recording_in_order(self):
        a = recorder.new_ffmpeg_arguments("rtsp://10.0.0.5:554/live/mainstream", "/st", "2026-12-01_0930", 30, 1, ["-re"])
        i = a.index
        self.assertEqual(a[i("-rtsp_transport") + 1], "tcp")
        self.assertTrue(i("-rtsp_transport") < i("-re") < i("-i") < i("-map"))
        self.assertEqual(a[i("-i") + 1], "rtsp://10.0.0.5:554/live/mainstream")
        for opt, want in (("-map", "0"), ("-c", "copy"), ("-f", "segment"), ("-segment_format", "matroska"),
                          ("-reset_timestamps", "1"), ("-segment_start_number", "1"), ("-segment_time", "1800")):
            self.assertEqual(a[i(opt) + 1], want, opt)
        self.assertEqual(a[-1], "/st/2026-12-01_0930_part%02d.mkv")
        # Deliberately absent: it would break ffmpeg older than 4.4 (see new_ffmpeg_arguments).
        self.assertNotIn("-stats_period", a)

    def test_no_rtsp_transport_for_files_and_12h_for_no_split(self):
        a = recorder.new_ffmpeg_arguments("/x/y.mp4", "/st", "p", 0, 3)
        self.assertNotIn("-rtsp_transport", a)
        self.assertEqual(a[a.index("-segment_time") + 1], "43200")
        self.assertEqual(a[a.index("-segment_start_number") + 1], "3")

    def test_prefix_avoids_a_name_already_in_staging(self):
        from datetime import datetime
        d = make_temp_dir(self)
        now = datetime(2026, 12, 1, 9, 30)
        self.assertEqual(recorder.new_recording_prefix(d, now), "2026-12-01_0930")
        open(os.path.join(d, "2026-12-01_0930_part01.mkv"), "w").close()
        self.assertEqual(recorder.new_recording_prefix(d, now), "2026-12-01_0930b")

    def test_stall_detection_looks_at_the_end_of_the_history(self):
        self.assertFalse(recorder.test_part_stalled([], 100))
        grew = [Sample(0, 1), Sample(10, 2), Sample(20, 2), Sample(30, 2)]
        self.assertFalse(recorder.test_part_stalled(grew, 24, 15))   # flat since t=10, only 14 s
        self.assertTrue(recorder.test_part_stalled(grew, 25, 15))

    def test_camera_reasons(self):
        self.assertEqual(camera.to_camera_reason("method DESCRIBE failed: 401 Unauthorized"), "AuthFailed")
        self.assertEqual(camera.to_camera_reason("Connection timed out"), "Timeout")
        self.assertEqual(camera.to_camera_reason("Invalid data found when processing input"), "NoVideo")
        self.assertEqual(camera.to_camera_reason("Connection refused"), "Unreachable")
        # Real ffmpeg text: the URL in it contains "timeout=0", which must NOT count as a timeout.
        self.assertEqual(camera.to_camera_reason(
            "[tcp @ 0x1] Connection to tcp://127.0.0.1:9?timeout=0 failed: Connection refused"), "Unreachable")
        self.assertEqual(camera.to_camera_reason("rtsp://x: Operation Timeout"), "Timeout")

    def test_ffmpeg_install_hint_by_distribution(self):
        self.assertEqual(ffmpeg_tools.install_hint({"ID": "linuxmint", "ID_LIKE": "ubuntu debian"}), "sudo apt install ffmpeg")
        self.assertIn("dnf", ffmpeg_tools.install_hint({"ID": "fedora"}))
        self.assertEqual(ffmpeg_tools.install_hint({"ID": "endeavouros", "ID_LIKE": "arch"}), "sudo pacman -S ffmpeg")
        self.assertTrue(ffmpeg_tools.is_version_too_old((3, 4)))
        self.assertFalse(ffmpeg_tools.is_version_too_old(None))


def _fake_program(folder, name, body):
    """Writes a small shell script that pretends to be ffmpeg (for failure cases)."""
    path = os.path.join(folder, name)
    with open(path, "w") as f:
        f.write("#!/bin/sh\n" + body + "\n")
    os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
    return path


@needs_ffmpeg
class CameraCheckTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = helpers.tempfile.mkdtemp(prefix="pulpitcam-cam-")
        cls.with_audio = os.path.join(cls.root, "with audio.mp4")
        cls.no_audio = os.path.join(cls.root, "no-audio.mp4")
        make_test_video(cls.with_audio, 2, audio=True)
        make_test_video(cls.no_audio, 2, audio=False)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root, True)

    def test_good_stream_reports_codec_size_sound_and_a_small_png(self):
        still = os.path.join(self.root, "still.png")
        r = camera.test_camera_stream(helpers.FFMPEG, self.with_audio, still)
        self.assertTrue(r.ok, r.message)
        self.assertEqual((r.codec, r.width, r.height, r.has_audio), ("h264", 320, 240, True))
        with open(still, "rb") as f:
            self.assertEqual(f.read(8), b"\x89PNG\r\n\x1a\n")   # PNG, so Tk can show it without Pillow
        self.assertEqual(camera.format_stream_info(r), "H264 video, 320x240, with sound")

    def test_reports_missing_sound(self):
        r = camera.test_camera_stream(helpers.FFMPEG, self.no_audio, os.path.join(self.root, "s2.png"))
        self.assertTrue(r.ok)
        self.assertIn("NO SOUND", camera.format_stream_info(r))

    def test_unreachable_camera_fails_with_a_plain_message(self):
        # Port 9 on localhost: nothing listens, so the connection is refused at once.
        r = camera.test_camera_stream(helpers.FFMPEG, "rtsp://127.0.0.1:9/live", os.path.join(self.root, "s3.png"), 10)
        self.assertFalse(r.ok)
        self.assertIn("Can't reach the camera", r.message)
        self.assertNotIn("127.0.0.1", r.message)   # the address (and any password in it) never reaches the screen

    def test_hung_camera_is_cut_off_by_the_time_limit(self):
        folder = make_temp_dir(self)
        _fake_program(folder, "ffmpeg", "sleep 30")
        _fake_program(folder, "ffprobe", "sleep 30")
        started = time.monotonic()
        r = camera.test_camera_stream(os.path.join(folder, "ffmpeg"), "rtsp://x/y", os.path.join(folder, "s.png"), 2)
        self.assertLess(time.monotonic() - started, 10)
        self.assertEqual(r.reason, "Timeout")


@needs_ffmpeg
class RecorderSessionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = helpers.tempfile.mkdtemp(prefix="pulpitcam-rec-")
        cls.source = os.path.join(cls.root, "source.mp4")
        make_test_video(cls.source, 6)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root, True)

    def config(self, case, **extra):
        cfg = {"ffmpeg_path": helpers.FFMPEG, "url": self.source, "input_arguments": LIVE_INPUT_ARGS,
               "staging_dir": os.path.join(self.root, case, "staging"), "destination_dir": os.path.join(self.root, case, "dest"),
               "split_minutes": 0}
        cfg.update(extra)
        return cfg

    def test_records_stops_cleanly_and_delivers_a_playable_file(self):
        s = RecorderSession(self.config("basic"))
        s.start()
        self.assertEqual(s.state, "Recording")
        time.sleep(4)
        started = time.monotonic()
        s.stop()
        self.assertLess(time.monotonic() - started, 15)
        self.assertEqual(s.state, "Stopped")
        files = mkvs(s.config["destination_dir"])
        self.assertTrue(files)
        self.assertTrue(is_playable(os.path.join(s.config["destination_dir"], files[0])))
        self.assertEqual(mkvs(s.config["staging_dir"]), [])

    def test_folders_with_spaces_and_accents(self):
        base = os.path.join(self.root, "José Núñez", "OneDrive - First Church")
        s = RecorderSession(self.config("accents", staging_dir=os.path.join(base, "staging"),
                                        destination_dir=os.path.join(base, "Sermons")))
        s.start()
        time.sleep(3)
        s.stop()
        files = mkvs(os.path.join(base, "Sermons"))
        self.assertTrue(files)
        self.assertTrue(is_playable(os.path.join(base, "Sermons", files[0])))

    def test_splits_into_numbered_parts(self):
        s = RecorderSession(self.config("split", segment_seconds_override=2))
        s.start()
        time.sleep(6)
        s.stop()
        files = mkvs(s.config["destination_dir"])
        self.assertGreater(len(files), 1)
        self.assertTrue(any(f.endswith("_part01.mkv") for f in files))
        self.assertTrue(any(f.endswith("_part02.mkv") for f in files))

    def test_status_reports_state_and_current_file(self):
        s = RecorderSession(self.config("status"))
        s.start()
        time.sleep(2)
        st = s.status()
        self.assertEqual(st.state, "Recording")
        self.assertGreater(st.elapsed, 1)
        self.assertTrue(st.current_file.endswith("_part01.mkv"), st.current_file)
        s.stop()

    def test_moves_finished_parts_while_recording_but_never_the_newest(self):
        s = RecorderSession(self.config("moving", segment_seconds_override=2))
        s.start()
        tick_until(s, lambda: len(mkvs(s.config["destination_dir"])) >= 1, 25)
        self.assertEqual(s.state, "Recording")
        dest, stage = mkvs(s.config["destination_dir"]), mkvs(s.config["staging_dir"])
        self.assertTrue(dest)
        self.assertTrue(stage)                      # the part being written is still in staging
        self.assertFalse(set(dest) & set(stage))
        s.stop()

    def test_restarts_after_ffmpeg_dies_and_continues_numbering(self):
        s = RecorderSession(self.config("restart", retry_seconds=1))
        s.start()
        tick_until(s, lambda: s.pump and s.pump.out_time_us() > 0, 10)
        time.sleep(2)
        s.process.kill()                             # the "Wi-Fi drop"
        seen = tick_until(s, lambda: s.state == "Recording" and s.next_part >= 2 and s.pump.out_time_us() > 0, 20)
        self.assertIn("Reconnecting", seen)
        self.assertEqual(s.state, "Recording")
        time.sleep(2)
        s.stop()
        files = mkvs(s.config["destination_dir"])
        self.assertTrue(any(f.endswith("_part01.mkv") for f in files), files)
        self.assertTrue(any(f.endswith("_part02.mkv") for f in files), files)

    def test_stall_watchdog_restarts_a_silent_ffmpeg(self):
        # A "camera" that connects and then sends nothing: a fake ffmpeg that just sleeps.
        fake = _fake_program(make_temp_dir(self), "ffmpeg", "sleep 60")
        s = RecorderSession(self.config("stall", ffmpeg_path=fake, input_arguments=(), stall_seconds=2, retry_seconds=1))
        s.start()
        first = s.process
        tick_until(s, lambda: s.process is not None and s.process is not first, 15)
        self.assertIsNot(s.process, first)
        self.assertTrue(any("No new video" in e.text for e in s.events))
        s.stop()

    def test_camera_lost_banner_and_stop_still_works(self):
        s = RecorderSession(self.config("lost", url=os.path.join(self.root, "no-such-camera.mp4"), input_arguments=(),
                                        retry_seconds=1, lost_banner_seconds=1))
        s.start()
        seen = tick_until(s, lambda: s.state == "CameraLost", 20)
        self.assertIn("Reconnecting", seen)
        self.assertEqual(s.status().banner, "CAMERA LOST - NOT RECORDING")
        started = time.monotonic()
        s.stop()
        self.assertLess(time.monotonic() - started, 15)
        self.assertEqual(s.state, "Stopped")

    def test_explains_an_ffmpeg_that_rejects_our_options(self):
        fake = _fake_program(make_temp_dir(self), "ffmpeg", "echo \"Unrecognized option 'progress'.\" >&2; exit 1")
        s = RecorderSession(self.config("oldff", ffmpeg_path=fake, url="rtsp://10.255.255.1/x", input_arguments=(), retry_seconds=1))
        s.start()
        tick_until(s, lambda: "too old" in s.status().banner, 15)
        self.assertIn("too old", s.status().banner)
        s.stop()

    def test_low_disk_warns_then_stops_cleanly(self):
        free = {"gb": 3}
        s = RecorderSession(self.config("disk", get_free_gb=lambda _p: free["gb"]))
        s.start()
        time.sleep(2)
        s.tick()
        self.assertEqual(s.state, "Recording")
        self.assertEqual(len(s.warnings), 1)
        self.assertIn("Low disk space", s.warnings[0])
        free["gb"] = 0.5
        s.last_disk_check_at = None                 # force the next tick to re-check instead of waiting 10 s
        self.assertEqual(s.tick(), "Stopped")
        self.assertEqual(s.status().banner, "Disk full - recording stopped")
        self.assertTrue(mkvs(s.config["destination_dir"]))

    def test_orphaned_ffmpeg_is_stopped_if_pulpitcam_dies(self):
        """If PulpitCam is killed outright, ffmpeg must stop too, keeping what it recorded.

        A child Python process runs a real recorder and is killed with SIGKILL (no chance to
        clean up). PR_SET_PDEATHSIG must make ffmpeg exit instead of recording unsupervised.
        Uses a camera-like bitrate (see helpers.make_test_video for why that matters) and
        asserts that nearly all frames survived: ffmpeg usually finishes the file perfectly,
        but sometimes gets the signal twice and skips the trailer (see system.die_with_parent);
        either way only the last fraction of a second may be missing.
        """
        import signal
        import subprocess
        import sys
        source = os.path.join(self.root, "camera-like.mp4")
        if not os.path.exists(source):
            make_test_video(source, 6, camera_bitrate=True)
        staging = os.path.join(self.root, "orphan", "staging")
        script = ("import sys, time; sys.path.insert(0, {pkg!r});"
                  "from pulpitcam.recorder import RecorderSession;"
                  "s = RecorderSession({{'ffmpeg_path': {ff!r}, 'url': {src!r}, 'input_arguments': {live!r},"
                  " 'staging_dir': {st!r}, 'destination_dir': ''}});"
                  "s.start(); print(s.process.pid, flush=True); time.sleep(60)").format(
            pkg=os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ff=helpers.FFMPEG, src=source,
            live=LIVE_INPUT_ARGS, st=staging)
        child = subprocess.Popen([sys.executable, "-c", script], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        ffmpeg_pid = int(child.stdout.readline())
        recorded_for = 6
        time.sleep(recorded_for)
        child.send_signal(signal.SIGKILL)
        child.wait()
        child.stdout.close()

        def running():
            # A process that has exited but not yet been reaped by init shows state "Z" (zombie).
            try:
                with open("/proc/{}/stat".format(ffmpeg_pid)) as f:
                    return f.read().rsplit(")", 1)[1].split()[0] != "Z"
            except OSError:
                return False
        deadline = time.monotonic() + 15
        while running() and time.monotonic() < deadline:
            time.sleep(0.2)
        still_running = running()
        if still_running:
            os.kill(ffmpeg_pid, signal.SIGKILL)   # clean up before failing
        self.assertFalse(still_running, "ffmpeg kept running after PulpitCam died")

        files = mkvs(staging)
        self.assertEqual(len(files), 1, files)
        frames = helpers.count_video_packets(os.path.join(staging, files[0]))
        # 30 frames per second; allow ~1.5 s for startup and the unflushed tail.
        self.assertGreaterEqual(frames, (recorded_for - 1.5) * 30, "only {} frames survived".format(frames))

if __name__ == "__main__":
    unittest.main()
