#!/usr/bin/env python3
"""Tests for scripts/vendor-grammars.py that need no network.

Run: python3 -I scripts/tests/test_vendor_grammars.py
"""

from __future__ import annotations

import hashlib
import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "vendor-grammars.py")


def clean_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
               GIT_AUTHOR_NAME="Test", GIT_AUTHOR_EMAIL="test@example.invalid",
               GIT_COMMITTER_NAME="Test", GIT_COMMITTER_EMAIL="test@example.invalid")
    return env


def git(cwd: str, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=clean_env(), check=True,
                          capture_output=True, text=True).stdout.strip()


def make_repo(path: str, filename: str) -> str:
    os.makedirs(path)
    git(path, "init", "-q")
    with open(os.path.join(path, filename), "w") as f:
        f.write(filename + "\n")
    git(path, "add", filename)
    git(path, "commit", "-q", "-m", filename)
    return git(path, "rev-parse", "HEAD")


def load_script():
    spec = importlib.util.spec_from_file_location("vendor_grammars", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def digest(path: str) -> str:
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


class InheritedGitVariables(unittest.TestCase):
    """A git hook runs with GIT_DIR and GIT_INDEX_FILE set, absolute in a linked worktree.
    The script must not pass them on, or its fetches rewrite that repository."""

    def test_fetch_ignores_inherited_git_variables(self):
        with tempfile.TemporaryDirectory() as tmp:
            victim = os.path.join(tmp, "victim")
            victim_head = make_repo(victim, "victim.txt")
            index_before = digest(os.path.join(victim, ".git", "index"))
            upstream = os.path.join(tmp, "upstream")
            commit = make_repo(upstream, "grammar.txt")
            git(upstream, "tag", "v1.0.0")

            inherited = {
                "GIT_DIR": os.path.join(victim, ".git"),
                "GIT_INDEX_FILE": os.path.join(victim, ".git", "index"),
                "GIT_WORK_TREE": victim,
                "GIT_CONFIG_PARAMETERS": "'core.bare'='true'",
            }
            saved = {key: os.environ.get(key) for key in inherited}
            os.environ.update(inherited)
            try:
                script = load_script()
                source = {"name": "upstream", "repository": f"file://{upstream}", "tag": "v1.0.0", "commit": commit}
                checkout = script.fetch_git(source, os.path.join(tmp, "cache"), offline=False)
                script.check_tag(source)
            finally:
                for key, value in saved.items():
                    if value is None:
                        os.environ.pop(key, None)
                    else:
                        os.environ[key] = value

            self.assertEqual(git(checkout, "rev-parse", "HEAD"), commit)
            self.assertTrue(os.path.isfile(os.path.join(checkout, "grammar.txt")))
            self.assertEqual(git(victim, "rev-parse", "HEAD"), victim_head)
            self.assertEqual(digest(os.path.join(victim, ".git", "index")), index_before)
            self.assertFalse(os.path.exists(os.path.join(victim, ".git", "shallow")))
            self.assertEqual(git(victim, "status", "--porcelain"), "")

            leaked = sorted(k for k in script.GIT_ENV if k.startswith("GIT_") and k not in
                            ("GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM", "GIT_TERMINAL_PROMPT"))
            self.assertEqual(leaked, [])


class LicenceFiles(unittest.TestCase):
    def test_unlisted_licence_file_fails(self):
        script = load_script()
        source = {"name": "core", "extraLicenses": [{"path": "lib/src/unicode/LICENSE"}]}
        script.check_listed_license(source, "lib/src/unicode/LICENSE")
        script.check_listed_license(source, "lib/src/parser.c")
        for name in ("lib/src/wasm-stdlib/libc/LICENSE", "src/COPYING", "src/LICENSE.md", "src/NOTICE"):
            with self.assertRaises(script.VendorError, msg=name):
                script.check_listed_license(source, name)


if __name__ == "__main__":
    unittest.main()
