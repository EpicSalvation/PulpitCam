"""test_files.py -- moving recordings to the save folder, and finding cloud folders.

Mirrors tests/Mover.Tests.ps1 and tests/CloudFolders.Tests.ps1. The mover tests protect the
golden rule: a recording is never lost and never overwrites a different file.
"""

import errno
import os
import unittest
from unittest import mock

import helpers  # noqa: F401  (sets sys.path)
from helpers import make_temp_dir

from pulpitcam import cloud_folders, mover


def _write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


class MoverTests(unittest.TestCase):
    def setUp(self):
        root = make_temp_dir(self)
        self.staging = os.path.join(root, "staging")
        self.dest = os.path.join(root, "OneDrive - Primera Iglesia", "Sermons")   # spaces and accents on purpose

    def test_moves_files_and_creates_destination(self):
        _write(os.path.join(self.staging, "a_part01.mkv"), b"one")
        _write(os.path.join(self.staging, "notes.txt"), b"not a recording")
        results = mover.move_finished_parts(self.staging, self.dest)
        self.assertEqual([r.moved for r in results], [True])
        self.assertEqual(os.listdir(self.dest), ["a_part01.mkv"])
        self.assertEqual(sorted(os.listdir(self.staging)), ["notes.txt"])

    def test_excluded_file_is_left_alone(self):
        _write(os.path.join(self.staging, "a_part01.mkv"), b"1")
        _write(os.path.join(self.staging, "a_part02.mkv"), b"2")
        mover.move_finished_parts(self.staging, self.dest, exclude_names={"a_part02.mkv"})
        self.assertEqual(os.listdir(self.staging), ["a_part02.mkv"])

    def test_never_overwrites_a_different_file(self):
        _write(os.path.join(self.dest, "a_part01.mkv"), b"older recording")
        _write(os.path.join(self.staging, "a_part01.mkv"), b"new")
        mover.move_finished_parts(self.staging, self.dest)
        self.assertEqual(sorted(os.listdir(self.dest)), ["a_part01-1.mkv", "a_part01.mkv"])
        with open(os.path.join(self.dest, "a_part01.mkv"), "rb") as f:
            self.assertEqual(f.read(), b"older recording")

    def test_identical_file_already_there_is_not_duplicated(self):
        # An earlier move copied the file but crashed before deleting the staging copy.
        _write(os.path.join(self.dest, "a_part01.mkv"), b"same")
        _write(os.path.join(self.staging, "a_part01.mkv"), b"same")
        self.assertTrue(mover.move_finished_parts(self.staging, self.dest)[0].moved)
        self.assertEqual(os.listdir(self.dest), ["a_part01.mkv"])
        self.assertEqual(os.listdir(self.staging), [])

    def test_copy_fallback_when_hard_links_are_impossible(self):
        # Simulates a different filesystem (USB disk, network share): os.link fails with EXDEV.
        _write(os.path.join(self.staging, "a_part01.mkv"), b"x" * 100000)
        with mock.patch("pulpitcam.mover.os.link", side_effect=OSError(errno.EXDEV, "cross-device")):
            r = mover.move_finished_parts(self.staging, self.dest)[0]
        self.assertTrue(r.moved, r.error)
        self.assertEqual(os.listdir(self.dest), ["a_part01.mkv"])   # no .partial left behind
        self.assertEqual(os.path.getsize(os.path.join(self.dest, "a_part01.mkv")), 100000)

    def test_unwritable_destination_keeps_the_file_in_staging(self):
        _write(os.path.join(self.staging, "a_part01.mkv"), b"precious")
        blocker = os.path.join(os.path.dirname(self.dest), "file-not-folder")
        _write(blocker, b"")
        r = mover.move_finished_parts(self.staging, os.path.join(blocker, "Sermons"), retry_delay_ms=1)[0]
        self.assertFalse(r.moved)
        self.assertEqual(os.listdir(self.staging), ["a_part01.mkv"])

    def test_no_destination_moves_nothing(self):
        _write(os.path.join(self.staging, "a_part01.mkv"), b"1")
        self.assertEqual(mover.move_finished_parts(self.staging, ""), [])
        self.assertEqual(os.listdir(self.staging), ["a_part01.mkv"])


class CloudFolderTests(unittest.TestCase):
    def _probe(self, home, existing, files=None, dirs=None):
        files = files or {}
        dirs = dirs or {}
        return {
            "home": lambda: home,
            "config_home": lambda: home + "/.config",
            "exists": lambda p: os.path.normpath(p) in existing,
            "read_text": lambda p: files.get(p),
            "list_dir": lambda p: dirs.get(p, []),
        }

    def test_finds_providers_and_lists_each_folder_once(self):
        home = "/home/pat"
        existing = {"/home/pat/Dropbox", "/data/Nextcloud Church", "/home/pat/OneDrive",
                    "/home/pat/Insync/pat@church.org/Google Drive", "/home/pat/pCloudDrive"}
        files = {
            "/home/pat/.dropbox/info.json": '{"personal": {"path": "/home/pat/Dropbox"}}',
            "/home/pat/.config/Nextcloud/nextcloud.cfg": "[Accounts]\n0\\Folders\\1\\localPath=/data/Nextcloud Church/\n",
            "/home/pat/.config/onedrive/config": '# sync_dir = "~/Other"\n',
        }
        dirs = {"/home/pat/Insync": ["pat@church.org"], "/home/pat/Insync/pat@church.org": ["Google Drive", "Trash"]}
        found = cloud_folders.get_cloud_folders(self._probe(home, existing, files, dirs))
        self.assertEqual(found, [
            ("Dropbox", "/home/pat/Dropbox"),
            ("Nextcloud", "/data/Nextcloud Church"),
            ("OneDrive", "/home/pat/OneDrive"),
            ("Google Drive (pat@church.org)", "/home/pat/Insync/pat@church.org/Google Drive"),
            ("pCloud", "/home/pat/pCloudDrive"),
        ])

    def test_broken_provider_file_does_not_hide_the_others(self):
        found = cloud_folders.get_cloud_folders(self._probe(
            "/home/pat", {"/home/pat/Box"}, {"/home/pat/.dropbox/info.json": "{broken"}))
        self.assertEqual(found, [("Box", "/home/pat/Box")])


if __name__ == "__main__":
    unittest.main()
