import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from release_gate import build_manifest, ci_green, npm_decision, tarball_integrity, verify_manifest

SHA = "a" * 40


def run(conclusion="success", status="completed", head=SHA, started="2026-12-26T00:00:00Z"):
    return {"name": "ci-gate", "status": status, "conclusion": conclusion,
            "head_sha": head, "started_at": started}


class CiGreenTest(unittest.TestCase):
    def test_green_exact_commit(self):
        self.assertIsNone(ci_green([run()], SHA))

    def test_missing_gate_fails(self):
        self.assertIsNotNone(ci_green([], SHA))

    def test_red_gate_fails(self):
        self.assertIsNotNone(ci_green([run(conclusion="failure")], SHA))

    def test_other_commit_fails(self):
        self.assertIsNotNone(ci_green([run(head="b" * 40)], SHA))

    def test_latest_run_wins(self):
        runs = [run(started="2026-12-26T00:00:00Z"),
                run(conclusion="failure", started="2026-12-26T01:00:00Z")]
        self.assertIsNotNone(ci_green(runs, SHA))


class NpmDecisionTest(unittest.TestCase):
    def test_absent_publishes(self):
        self.assertEqual(npm_decision("sha512-x", None), "publish")

    def test_identical_skips(self):
        self.assertEqual(npm_decision("sha512-x", "sha512-x"), "skip")

    def test_divergent_fails(self):
        self.assertEqual(npm_decision("sha512-x", "sha512-y"), "fail")

    def test_integrity_format(self):
        with tempfile.TemporaryDirectory() as tmp:
            tarball = Path(tmp) / "pkg.tgz"
            tarball.write_bytes(b"bytes")
            self.assertTrue(tarball_integrity(tarball).startswith("sha512-"))


class ManifestTest(unittest.TestCase):
    def test_round_trip_and_mismatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / "a.jar").write_bytes(b"jar")
            manifest = build_manifest(directory, "0.9.0", SHA)
            self.assertEqual(manifest["artifacts"]["a.jar"],
                             hashlib.sha256(b"jar").hexdigest())
            self.assertEqual(verify_manifest(directory, manifest), [])
            (directory / "a.jar").write_bytes(b"other")
            self.assertEqual(len(verify_manifest(directory, manifest)), 1)


if __name__ == "__main__":
    unittest.main()
