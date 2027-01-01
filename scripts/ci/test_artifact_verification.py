"""Negative test for release artifact verification (#185).

The documented consumer flow verifies a downloaded asset against the
cosign-signed SHA256SUMS.txt (and the asset's own cosign bundle). This
test proves the checksum half of that flow rejects a tampered artifact:
an untouched fixture passes `sha256sum --check`, the same fixture with
one appended byte fails it. The cosign half is exercised by the
documented procedure in CONTRIBUTING.md ("Verifying release artifacts"),
which needs a real bundle and network access to the transparency log,
so it is not run in CI.

Run: python3 -m unittest scripts/ci/test_artifact_verification.py
"""

import hashlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(shutil.which("sha256sum"), "sha256sum not available")
class ArtifactVerificationTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="aither-verify-"))
        self.addCleanup(shutil.rmtree, self.dir, ignore_errors=True)
        self.artifact = self.dir / "aither-sdk-0.0.0.jar"
        self.artifact.write_bytes(b"fixture artifact bytes\n")
        digest = hashlib.sha256(self.artifact.read_bytes()).hexdigest()
        self.sums = self.dir / "SHA256SUMS.txt"
        self.sums.write_text(f"{digest}  {self.artifact.name}\n", encoding="utf-8")

    def check(self):
        return subprocess.run(
            ["sha256sum", "--check", self.sums.name],
            cwd=self.dir,
            capture_output=True,
            text=True,
        )

    def test_untouched_artifact_passes(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("OK", result.stdout)

    def test_tampered_artifact_fails(self):
        with self.artifact.open("ab") as handle:
            handle.write(b"x")
        result = self.check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("FAILED", result.stdout)


if __name__ == "__main__":
    unittest.main()
