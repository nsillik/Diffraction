#!/usr/bin/env python3
"""Give a built app the next build number, YYYYMMDDNNN, by setting CFBundleVersion in its Info.plist.

Usage:
  python3 -I scripts/stamp-build-number.py <Info.plist> <project folder>

The Diffraction target runs this on every build, before signing. NNN counts the day's builds, in
local time, from 001. Every worktree on this Mac shares the count, which is kept in one file per day
in ~/Library/Application Support/dev.diffraction.build-numbers, or in DIFFRACTION_BUILD_NUMBERS if
it is set.

A build in a linked worktree is numbered 0.YYYYMMDDNNN. Launch Services opens the copy of an app with
the highest number, so a test build would otherwise replace the app the user runs every day, and could
open their real review store.
"""

from __future__ import annotations

import datetime
import fcntl
import os
import plistlib
import sys
import xml.parsers.expat

DEFAULT_FOLDER = "~/Library/Application Support/dev.diffraction.build-numbers"
MAXIMUM = 999


class BuildNumberError(Exception):
    pass


def next_build_number(folder: str, day: datetime.date) -> str:
    """Count one more build on `day`, and return its number. Safe when several builds run at once."""
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, day.strftime("%Y%m%d"))
    # The lock is released when the file closes, even if the build is killed.
    with open(os.open(path, os.O_RDWR | os.O_CREAT, 0o644), "r+b") as file:
        fcntl.flock(file, fcntl.LOCK_EX)
        text = file.read() or b"0"
        if not text.isdigit():
            raise BuildNumberError(f"{path} should hold the day's build count, but holds {text!r}")
        count = int(text) + 1
        if count > MAXIMUM:
            # A fourth digit would sort after every later day's numbers.
            raise BuildNumberError(f"{day} already has {MAXIMUM} builds, the most a build number can count")
        # Always three digits, so a write replaces the whole count.
        file.seek(0)
        file.write(b"%03d" % count)
    return f"{day:%Y%m%d}{count:03}"


def is_linked_worktree(project: str) -> bool:
    """Whether git made this folder with `git worktree add`: its .git is then a file, not a folder."""
    return os.path.isfile(os.path.join(project, ".git"))


def stamp(plist: str, number: str) -> None:
    """Set CFBundleVersion, keeping the plist's format and key order."""
    with open(plist, "rb") as file:
        data = file.read()
    info = plistlib.loads(data)
    info["CFBundleVersion"] = number
    format = plistlib.FMT_BINARY if data.startswith(b"bplist") else plistlib.FMT_XML
    with open(plist, "wb") as file:
        plistlib.dump(info, file, fmt=format, sort_keys=False)


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    plist, project = sys.argv[1:]
    folder = os.environ.get("DIFFRACTION_BUILD_NUMBERS") or os.path.expanduser(DEFAULT_FOLDER)
    try:
        number = next_build_number(folder, datetime.date.today())
        if is_linked_worktree(project):
            number = f"0.{number}"
        stamp(plist, number)
    except (BuildNumberError, OSError, ValueError, xml.parsers.expat.ExpatError) as error:
        # Xcode shows a line that starts with "error:" as a build error.
        sys.exit(f"error: No build number: {error}")
    print(f"Build number {number}")


if __name__ == "__main__":
    main()
