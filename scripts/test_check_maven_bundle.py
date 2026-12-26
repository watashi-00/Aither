import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "check-maven-bundle.py"
BASE = "io/github/watashi-00/aither-sdk/0.9.0/"


def bundle(directory, signed):
    path = Path(directory) / "central-bundle.zip"
    with zipfile.ZipFile(path, "w") as z:
        for name in ("aither-sdk-0.9.0.jar", "aither-sdk-0.9.0.pom"):
            z.writestr(BASE + name, b"x" * 100)
            if signed:
                z.writestr(BASE + name + ".asc", b"sig")
    return path


def run(path, *extra):
    return subprocess.run(
        [sys.executable, str(SCRIPT), str(path), "--components", "aither-sdk",
         "--max-files", "80", "--max-bytes", "16777216", *extra],
        capture_output=True, text=True)


class CheckMavenBundleTest(unittest.TestCase):
    def test_signed_within_quota_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = run(bundle(tmp, True), "--require-signed",
                         "--quota-files", "544", "--quota-bytes", "37900000")
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_unsigned_fails_signed_gate(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = run(bundle(tmp, False), "--require-signed")
            self.assertEqual(result.returncode, 1)

    def test_quota_files_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = run(bundle(tmp, True), "--require-signed",
                         "--quota-files", "3")
            self.assertEqual(result.returncode, 1)
            self.assertIn("quota", result.stderr)


if __name__ == "__main__":
    unittest.main()
