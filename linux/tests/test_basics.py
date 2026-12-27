"""test_basics.py -- logging, settings, password storage and the window's pure decisions.

These need no ffmpeg and no display, so they run anywhere. They mirror tests/Logging.Tests.ps1,
tests/Settings.Tests.ps1 and tests/Gui.Tests.ps1 of the Windows version.
"""

import json
import os
import stat
import time
import unittest

import helpers  # sets sys.path and the test log folder
from helpers import make_temp_dir

from pulpitcam import applog, secrets_store, settings, ui_logic


class LoggingTests(unittest.TestCase):
    def tearDown(self):
        # These tests repoint the log; put it back on the shared test log folder afterwards.
        applog.initialize_log(helpers.TEST_LOG_DIR)

    def test_masks_camera_credentials(self):
        self.assertEqual(applog.mask_credentials("open rtsp://admin:p%40ss@10.0.0.5:554/live failed"),
                         "open rtsp://***@10.0.0.5:554/live failed")
        # No login: nothing to mask, and a path must never be swallowed.
        self.assertEqual(applog.mask_credentials("rtsp://10.0.0.5/a@b"), "rtsp://10.0.0.5/a@b")

    def test_writes_masked_line_to_daily_file(self):
        d = make_temp_dir(self)
        applog.initialize_log(d)
        applog.write_log("rtsp://u:secret@cam/x", "Warn")
        with open(applog.get_log_file(), encoding="utf-8") as f:
            text = f.read()
        self.assertIn("[Warn] rtsp://***@cam/x", text)
        self.assertNotIn("secret", text)

    def test_rotation_only_removes_old_pulpitcam_logs(self):
        d = make_temp_dir(self)
        old = time.time() - 40 * 86400
        for name in ("pulpitcam-2020-01-01.log", "sermon.mkv", "other.log"):
            path = os.path.join(d, name)
            open(path, "w").close()
            os.utime(path, (old, old))
        applog.initialize_log(d)
        self.assertEqual(sorted(os.listdir(d)), ["other.log", "sermon.mkv"])

    def test_never_raises_when_log_is_unwritable(self):
        applog._log_file = "/nonexistent-folder/x.log"
        try:
            applog.write_log("still fine")  # must not raise
        finally:
            applog._log_file = None


class SettingsTests(unittest.TestCase):
    def test_missing_file_gives_defaults(self):
        s = settings.get_settings(os.path.join(make_temp_dir(self), "settings.json"))
        self.assertEqual(s, settings.get_default_settings())
        self.assertEqual(s["CameraPort"], 554)
        self.assertEqual(s["SplitMinutes"], 30)

    def test_round_trip_and_unknown_keys_ignored(self):
        path = os.path.join(make_temp_dir(self), "sub", "settings.json")
        s = settings.get_default_settings()
        s["CameraHost"] = "192.168.1.50"
        settings.save_settings(path, s)
        with open(path) as f:
            raw = json.load(f)
        raw["Evil"] = 1
        with open(path, "w") as f:
            json.dump(raw, f)
        loaded = settings.get_settings(path)
        self.assertEqual(loaded["CameraHost"], "192.168.1.50")
        self.assertNotIn("Evil", loaded)
        self.assertFalse(os.path.exists(path + ".tmp"))

    def test_corrupt_file_is_kept_as_bad_and_defaults_used(self):
        path = os.path.join(make_temp_dir(self), "settings.json")
        with open(path, "w") as f:
            f.write("{ not json")
        self.assertEqual(settings.get_settings(path), settings.get_default_settings())
        self.assertTrue(os.path.exists(path + ".bad"))

    def test_camera_host_cleanup(self):
        for typed, want in (("  192.168.1.50 ", "192.168.1.50"), ("rtsp://u:p@10.0.0.5:554/live/mainstream", "10.0.0.5"),
                            ("10.0.0.5:8554", "10.0.0.5"), ("", "")):
            self.assertEqual(settings.to_camera_host(typed), want)

    def test_camera_port_and_path(self):
        self.assertEqual(settings.to_camera_port(" 554 "), 554)
        for bad in ("abc", "0", "65536", "", "-1", "5.5"):
            self.assertIsNone(settings.to_camera_port(bad))
        self.assertEqual(settings.to_camera_path("live/ch0"), "/live/ch0")
        self.assertEqual(settings.to_camera_path("rtsp://1.2.3.4:554/live/ch0"), "/live/ch0")

    def test_camera_url_encodes_login(self):
        s = settings.get_default_settings()
        s.update(CameraHost="10.0.0.5", Username="ad min")
        self.assertEqual(settings.get_camera_url(s, "p@ss:/#%"), "rtsp://ad%20min:p%40ss%3A%2F%23%25@10.0.0.5:554/live/mainstream")
        s["Username"] = ""
        self.assertEqual(settings.get_camera_url(s, "ignored"), "rtsp://10.0.0.5:554/live/mainstream")


class SecretsTests(unittest.TestCase):
    def test_password_file_is_owner_only_and_can_be_cleared(self):
        d = os.path.join(make_temp_dir(self), "cfg")
        secrets_store.save_password("s3cret", d)
        path = os.path.join(d, "camera-password")
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(d).st_mode), 0o700)
        self.assertEqual(secrets_store.load_password(d), "s3cret")
        secrets_store.save_password("", d)
        self.assertFalse(secrets_store.has_password(d))
        self.assertEqual(secrets_store.load_password(d), "")


class SingleInstanceTests(unittest.TestCase):
    def test_second_copy_is_refused_and_lock_is_released_with_the_file(self):
        from pulpitcam import system
        d = make_temp_dir(self)
        self.assertTrue(system.enter_single_instance(d, "t"))
        # flock() locks belong to an open file, so a second open (as a second copy would do) conflicts.
        self.assertFalse(system.enter_single_instance(d, "t"))
        system._instance_lock_file.close()   # what the kernel does when the first copy exits
        system._instance_lock_file = None
        self.assertTrue(system.enter_single_instance(d, "t"))
        system._instance_lock_file.close()
        system._instance_lock_file = None


class ButtonStateTests(unittest.TestCase):
    def test_volunteer_flow(self):
        self.assertEqual(ui_logic.get_button_state(True, True, False, "Idle").action, "Check")
        self.assertEqual(ui_logic.get_button_state(True, True, True, "Idle").action, "Start")
        for st in ("Recording", "Reconnecting", "CameraLost"):
            b = ui_logic.get_button_state(True, True, True, st)
            self.assertEqual((b.text, b.action), ("Stop recording", "Stop"))
        self.assertFalse(ui_logic.get_button_state(True, True, True, "Stopping").enabled)
        # After a stop, an old successful check no longer counts.
        self.assertEqual(ui_logic.get_button_state(True, True, True, "Stopped").action, "Check")

    def test_stop_wins_over_missing_setup(self):
        # Nothing may turn the Stop button into something else mid-sermon.
        self.assertEqual(ui_logic.get_button_state(False, False, False, "Recording").action, "Stop")

    def test_setup_needed(self):
        self.assertEqual(ui_logic.get_button_state(False, True, False, "Idle").text, "Set up ffmpeg")
        self.assertEqual(ui_logic.get_button_state(True, False, False, "Idle").text, "Finish setup")

    def test_advanced_boxes_and_formatting(self):
        self.assertFalse(ui_logic.read_advanced_camera_boxes("abc", "/x").ok)
        r = ui_logic.read_advanced_camera_boxes("8554", "live")
        self.assertEqual((r.ok, r.port, r.path), (True, 8554, "/live"))
        self.assertEqual(ui_logic.format_elapsed(90061), "Elapsed: 25:01:01")
        self.assertIn("a new file every 30 minutes", ui_logic.wizard_summary(settings.get_default_settings(), "/x"))


if __name__ == "__main__":
    unittest.main()
