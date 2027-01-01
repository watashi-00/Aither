import hashlib
import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from release_gate import (
    build_manifest,
    bundle_artifacts,
    candidate_artifacts,
    candidate_errors,
    ci_green,
    npm_decision,
    tarball_integrity,
    verify_manifest,
    wait_for_npm_integrity,
)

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


class NpmWaitTest(unittest.TestCase):
    def test_retries_until_registry_propagates(self):
        responses = iter([
            RuntimeError("npm error code E404"),
            RuntimeError("npm error code E404"),
            "sha512-published\n",
        ])
        sleeps = []
        retries = []

        def fetch():
            response = next(responses)
            if isinstance(response, Exception):
                raise response
            return response

        integrity = wait_for_npm_integrity(
            fetch,
            attempts=3,
            delay_seconds=10,
            sleep=sleeps.append,
            on_retry=lambda attempt, attempts, error: retries.append(
                (attempt, attempts, error)
            ),
        )

        self.assertEqual(integrity, "sha512-published")
        self.assertEqual(sleeps, [10, 10])
        self.assertEqual([retry[0] for retry in retries], [1, 2])

    def test_immediate_success_does_not_sleep(self):
        sleeps = []
        integrity = wait_for_npm_integrity(
            lambda: "sha512-published",
            attempts=3,
            delay_seconds=10,
            sleep=sleeps.append,
        )
        self.assertEqual(integrity, "sha512-published")
        self.assertEqual(sleeps, [])

    def test_timeout_reports_last_registry_error(self):
        sleeps = []

        def fetch():
            raise RuntimeError("npm error code E404")

        with self.assertRaisesRegex(TimeoutError, "after 3 attempts.*E404"):
            wait_for_npm_integrity(
                fetch,
                attempts=3,
                delay_seconds=10,
                sleep=sleeps.append,
            )
        self.assertEqual(sleeps, [10, 10])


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


class CandidateBindingTest(unittest.TestCase):
    def manifest(self, directory):
        return {"version": "1.0.0", "commit": SHA,
                "artifacts": candidate_artifacts(directory)}

    def test_exact_set_passes_per_surface(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / "a-1.0.0.tgz").write_bytes(b"tgz")
            (directory / "a-1.0.0.jar").write_bytes(b"jar")
            (directory / "a-1.0.0-sources.jar").write_bytes(b"src")
            manifest = self.manifest(directory)
            self.assertEqual(set(manifest["artifacts"]),
                             {"a-1.0.0.tgz", "a-1.0.0.jar"})
            actual = candidate_artifacts(directory)
            self.assertEqual(candidate_errors(
                manifest, actual, "1.0.0", SHA, ".tgz"), [])
            self.assertEqual(candidate_errors(
                manifest, actual, "1.0.0", SHA, ".jar"), [])

    def test_tamper_missing_extra_and_divergence_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / "a-1.0.0.tgz").write_bytes(b"tgz")
            manifest = self.manifest(directory)
            (directory / "a-1.0.0.tgz").write_bytes(b"tampered")
            errors = candidate_errors(manifest,
                                      candidate_artifacts(directory),
                                      "1.0.0", SHA, ".tgz")
            self.assertEqual(len(errors), 1)
            self.assertIn("not the validated bytes", errors[0])
            errors = candidate_errors(manifest, {}, "1.0.0", SHA)
            self.assertTrue(any("missing" in e for e in errors))
            errors = candidate_errors(
                manifest, {"b-1.0.0.tgz": "0" * 64,
                           **manifest["artifacts"]}, "1.0.0", SHA)
            self.assertTrue(any("not in the candidate" in e for e in errors))
            errors = candidate_errors(manifest, manifest["artifacts"],
                                      "1.0.1", "b" * 40)
            self.assertEqual(len(errors), 2)

    def test_bundle_artifacts_reads_main_jars(self):
        with tempfile.TemporaryDirectory() as tmp:
            bundle = Path(tmp) / "central-bundle.zip"
            with zipfile.ZipFile(bundle, "w") as z:
                z.writestr("io/github/watashi-00/a/1.0.0/a-1.0.0.jar", b"jar")
                z.writestr("io/github/watashi-00/a/1.0.0/a-1.0.0-sources.jar",
                           b"src")
            self.assertEqual(
                bundle_artifacts(bundle),
                {"a-1.0.0.jar": hashlib.sha256(b"jar").hexdigest()})


if __name__ == "__main__":
    unittest.main()
