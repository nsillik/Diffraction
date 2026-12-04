#!/usr/bin/env python3
"""Tests for scripts/stamp-build-number.py. They count in temporary folders, never the shared one.

Run: python3 -I scripts/tests/test_stamp_build_number.py
"""

from __future__ import annotations

import datetime
import importlib.util
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "stamp-build-number.py")

spec = importlib.util.spec_from_file_location("stamp_build_number", SCRIPT)
script = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(script)

DAY = datetime.date(2026, 11, 19)


class StampBuildNumberTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = temporary.name
        self.folder = os.path.join(self.root, "counters")
        self.plist = os.path.join(self.root, "Info.plist")

    def write_plist(self, format: plistlib.PlistFormat) -> None:
        with open(self.plist, "wb") as file:
            plistlib.dump({"CFBundleVersion": "1", "CFBundleName": "Diffraction"}, file, fmt=format, sort_keys=False)

    def read_plist(self) -> dict:
        with open(self.plist, "rb") as file:
            return plistlib.load(file)

    def start(self, plist: str) -> subprocess.Popen:
        return subprocess.Popen([sys.executable, "-I", SCRIPT, plist, self.root],
                                env={**os.environ, "DIFFRACTION_BUILD_NUMBERS": self.folder},
                                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)

    def test_counts_the_days_builds_from_one(self) -> None:
        numbers = [script.next_build_number(self.folder, DAY) for _ in range(4)]
        self.assertEqual(numbers, ["20261119001", "20261119002", "20261119003", "20261119004"])

    def test_each_day_has_its_own_count(self) -> None:
        script.next_build_number(self.folder, DAY)
        next_day = DAY + datetime.timedelta(days=1)
        self.assertEqual(script.next_build_number(self.folder, next_day), "20261120001")
        # The local date can go back, such as after flying west. The count goes on, so no number repeats.
        self.assertEqual(script.next_build_number(self.folder, DAY), "20261119002")

    def test_fails_past_999_builds(self) -> None:
        os.makedirs(self.folder)
        with open(os.path.join(self.folder, "20261119"), "w") as file:
            file.write("998")
        self.assertEqual(script.next_build_number(self.folder, DAY), "20261119999")
        for _ in range(2):
            with self.assertRaisesRegex(script.BuildNumberError, "already has 999 builds"):
                script.next_build_number(self.folder, DAY)

    def test_a_damaged_count_is_an_error(self) -> None:
        os.makedirs(self.folder)
        for damaged in (b"abc", b"\xff\xfe"):
            with open(os.path.join(self.folder, "20261119"), "wb") as file:
                file.write(damaged)
            with self.assertRaisesRegex(script.BuildNumberError, "should hold the day's build count"):
                script.next_build_number(self.folder, DAY)

    def test_stamping_keeps_the_format_and_the_other_keys(self) -> None:
        for format in (plistlib.FMT_XML, plistlib.FMT_BINARY):
            self.write_plist(format)
            script.stamp(self.plist, "20261119004")
            self.assertEqual(list(self.read_plist().items()),
                             [("CFBundleVersion", "20261119004"), ("CFBundleName", "Diffraction")])
            with open(self.plist, "rb") as file:
                self.assertEqual(file.read().startswith(b"bplist"), format == plistlib.FMT_BINARY)

    def test_builds_at_once_get_different_numbers(self) -> None:
        self.write_plist(plistlib.FMT_XML)
        plists = [shutil.copy(self.plist, os.path.join(self.root, f"{index}.plist")) for index in range(20)]
        for run in [self.start(plist) for plist in plists]:
            self.assertEqual((run.communicate()[1], run.returncode), ("", 0))
        numbers = set()
        for plist in plists:
            with open(plist, "rb") as file:
                numbers.add(plistlib.load(file)["CFBundleVersion"])
        self.assertEqual(len(numbers), len(plists))

    def test_a_linked_worktrees_builds_sort_below_the_main_checkouts(self) -> None:
        git = os.path.join(self.root, ".git")
        os.mkdir(git)
        self.assertRegex(self.stamped_number(), r"^\d{8}001$")
        os.rmdir(git)
        with open(git, "w") as file:
            file.write("gitdir: /elsewhere/.git/worktrees/name\n")
        self.assertRegex(self.stamped_number(), r"^0\.\d{8}002$")

    def stamped_number(self) -> str:
        self.write_plist(plistlib.FMT_XML)
        run = self.start(self.plist)
        self.assertEqual((run.communicate()[1], run.returncode), ("", 0))
        return self.read_plist()["CFBundleVersion"]

    def test_a_failure_is_a_build_error(self) -> None:
        malformed = os.path.join(self.root, "malformed.plist")
        with open(malformed, "w") as file:
            file.write('<?xml version="1.0"?><plist><dict>')
        for plist in (os.path.join(self.root, "missing.plist"), malformed):
            run = self.start(plist)
            errors = run.communicate()[1]
            self.assertEqual(run.returncode, 1)
            self.assertTrue(errors.startswith("error: No build number: "), errors)


if __name__ == "__main__":
    unittest.main()
