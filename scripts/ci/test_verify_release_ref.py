#!/usr/bin/env python3
"""Contract tests for the release dispatch guard.

Run from the repository root:
    python3 -m unittest scripts/ci/test_verify_release_ref.py
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import verify_release_ref as guard

SHA = "a" * 40
OTHER = "b" * 40


def verify(**overrides):
    facts = {
        "event": "workflow_dispatch",
        "ref": "refs/tags/v0.9.0",
        "sha": SHA,
        "head": SHA,
        "publish": True,
        "version_file": "0.9.0\n",
        "release_version": "0.9.0",
        "release_commit": SHA,
        "darwin_tag": "v0.9.0",
        "require_darwin_tag": True,
        "tag_commit": SHA,
        "darwin_tag_commit": SHA,
    }
    facts.update(overrides)
    return guard.verify(**facts)


class ReleaseGuardTest(unittest.TestCase):
    def test_matching_dispatch_publishes(self):
        self.assertEqual(verify(), ("0.9.0", SHA, True))

    def test_version_divergence_fails(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "does not match VERSION"):
            verify(release_version="0.8.0")

    def test_commit_divergence_fails(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "release_commit"):
            verify(release_commit=OTHER)

    def test_short_commit_fails(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "full"):
            verify(release_commit=SHA[:7])

    def test_manual_publish_requires_version_and_commit(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "release_version"):
            verify(release_version="")
        with self.assertRaisesRegex(guard.ReleaseGuardError, "release_commit"):
            verify(release_commit="")

    def test_dry_run_needs_no_version_or_commit(self):
        version, commit, publish = verify(
            publish=False,
            ref="refs/heads/main",
            release_version="",
            release_commit="",
            darwin_tag="",
            require_darwin_tag=False,
            tag_commit=None,
            darwin_tag_commit=None,
        )
        self.assertEqual((version, commit, publish), ("0.9.0", SHA, False))

    def test_dry_run_still_rejects_supplied_divergence(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "does not match VERSION"):
            verify(publish=False, release_version="1.0.0")
        with self.assertRaisesRegex(guard.ReleaseGuardError, "release_commit"):
            verify(publish=False, release_commit=OTHER)

    def test_tag_version_divergence_fails(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "tag v0.8.0"):
            verify(ref="refs/tags/v0.8.0", release_version="", release_commit="")

    def test_tag_commit_divergence_fails(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "points at"):
            verify(tag_commit=OTHER)

    def test_darwin_tag_from_another_commit_fails(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "darwin_tag"):
            verify(darwin_tag_commit=OTHER)

    def test_darwin_tag_from_another_version_fails(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "darwin_tag"):
            verify(darwin_tag="v0.8.0")

    def test_missing_darwin_tag_fails_when_publishing(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "darwin_tag"):
            verify(darwin_tag="", darwin_tag_commit=None)

    def test_release_event_is_a_publish(self):
        _, _, publish = verify(
            event="release",
            publish=False,
            release_version="",
            release_commit="",
        )
        self.assertTrue(publish)

    def test_dispatch_on_tag_without_publish_is_a_dry_run(self):
        _, _, publish = verify(publish=False)
        self.assertFalse(publish)

    def test_checked_out_tree_divergence_fails_when_publishing(self):
        with self.assertRaisesRegex(guard.ReleaseGuardError, "checked-out"):
            verify(head=OTHER, release_commit="")


if __name__ == "__main__":
    unittest.main()
