"""Tests for the release cache content manifest.

Run from the repository root:
    python3 -m unittest scripts.ci.test_cache_manifest
or:
    python3 scripts/ci/test_cache_manifest.py
"""

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import cache_manifest


class CacheManifestTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "include").mkdir()
        (self.root / "include" / "lua.h").write_text("#define LUA 1\n")
        (self.root / "liblua.so").write_bytes(b"\x7fELF fake")

    def tearDown(self):
        self.tmp.cleanup()

    def test_write_then_verify_round_trip(self):
        self.assertEqual(cache_manifest.write_manifest(self.root), 2)
        self.assertEqual(cache_manifest.verify_manifest(self.root), 2)

    def test_missing_manifest_is_refused(self):
        with self.assertRaisesRegex(ValueError, "no .aither-cache-manifest"):
            cache_manifest.verify_manifest(self.root)

    def test_changed_file_is_refused(self):
        cache_manifest.write_manifest(self.root)
        (self.root / "liblua.so").write_bytes(b"\x7fELF tampered")
        with self.assertRaisesRegex(ValueError, "changed liblua.so"):
            cache_manifest.verify_manifest(self.root)

    def test_extra_file_is_refused(self):
        cache_manifest.write_manifest(self.root)
        (self.root / "evil.sh").write_text("echo pwned\n")
        with self.assertRaisesRegex(ValueError, "unexpected evil.sh"):
            cache_manifest.verify_manifest(self.root)

    def test_missing_file_is_refused(self):
        cache_manifest.write_manifest(self.root)
        (self.root / "include" / "lua.h").unlink()
        with self.assertRaisesRegex(ValueError, "missing include/lua.h"):
            cache_manifest.verify_manifest(self.root)

    def test_empty_tree_is_refused(self):
        with tempfile.TemporaryDirectory() as empty:
            with self.assertRaisesRegex(ValueError, "empty cache tree"):
                cache_manifest.write_manifest(Path(empty))

    def test_main_exit_codes(self):
        self.assertEqual(
            cache_manifest.main(["cache_manifest.py", "write", str(self.root)]),
            0,
        )
        self.assertEqual(
            cache_manifest.main(["cache_manifest.py", "verify", str(self.root)]),
            0,
        )
        (self.root / "liblua.so").write_bytes(b"tampered")
        self.assertEqual(
            cache_manifest.main(["cache_manifest.py", "verify", str(self.root)]),
            1,
        )
        self.assertEqual(cache_manifest.main(["cache_manifest.py"]), 2)


if __name__ == "__main__":
    unittest.main()
