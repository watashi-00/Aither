#!/usr/bin/env python3
"""Tests for scripts/regenerate-lockfiles.py.

The registry and npm are faked through the injected runner, so these
tests never touch the network or a real lockfile.
"""

import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location(
    "regenerate_lockfiles",
    Path(__file__).resolve().parent / "regenerate-lockfiles.py",
)
regen = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(regen)

VERSION = "0.9.0"
PACKAGES = [
    "@aither-runtime/sdk-js",
    "@aither-runtime/sdk-js-linux-x64",
]


def write_tree(root):
    (root / "VERSION").write_text(VERSION + "\n", encoding="utf-8")
    manifests = {
        "sdks/aither-js": {
            "name": "@aither-runtime/sdk-js",
            "version": VERSION,
            "optionalDependencies": {
                "@aither-runtime/sdk-js-linux-x64": VERSION,
            },
            "devDependencies": {"typescript": "^5.8.3"},
        },
        "examples/quickstart/javascript": {
            "name": "aither-javascript-quickstart",
            "version": "1.0.0",
            "dependencies": {"@aither-runtime/sdk-js": VERSION},
        },
        "examples/quickstart/web": {
            "name": "aither-quickstart-web",
            "version": "0.0.0",
            "dependencies": {"react": "^19.3.1"},
        },
    }
    for project, manifest in manifests.items():
        directory = root / project
        directory.mkdir(parents=True)
        (directory / "package.json").write_text(
            json.dumps(manifest), encoding="utf-8"
        )
    scripts = root / "scripts"
    scripts.mkdir()
    (scripts / "lockfile-pending.json").write_text(
        json.dumps({"comment": "test", "pending": [{"key": "k"}]}),
        encoding="utf-8",
    )


class FakeRunner:
    """npm view succeeds only for packages in `present`."""

    def __init__(self, present, appear_after_views=None):
        self.present = set(present)
        self.appear_after_views = appear_after_views
        self.view_rounds = 0
        self.commands = []

    def __call__(self, command, cwd=None, check=False,
                 capture_output=False, text=False):
        self.commands.append(command)
        if command[:2] == ["npm", "view"]:
            spec = command[2]
            name, _, version = spec.rpartition("@")
            if name == PACKAGES[0]:
                self.view_rounds += 1
                if (self.appear_after_views is not None
                        and self.view_rounds > self.appear_after_views):
                    self.present = set(PACKAGES)
            if name in self.present and version == VERSION:
                return subprocess.CompletedProcess(
                    command, 0, stdout=VERSION + "\n", stderr=""
                )
            return subprocess.CompletedProcess(
                command, 1, stdout="", stderr="npm error 404"
            )
        return subprocess.CompletedProcess(command, 0, stdout="", stderr="")


class RegenerateLockfilesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        write_tree(self.root)

    def tearDown(self):
        self.tmp.cleanup()

    def pending(self):
        data = json.loads(
            (self.root / "scripts" / "lockfile-pending.json")
            .read_text(encoding="utf-8")
        )
        return data["pending"]

    def test_internal_packages_come_from_manifests(self):
        self.assertEqual(regen.internal_packages(self.root), PACKAGES)

    def test_dry_run_changes_nothing_and_reports_missing(self):
        runner = FakeRunner(present=[])
        code = regen.main(
            ["--dry-run"], root=self.root, runner=runner,
            sleep=lambda _: None,
        )
        self.assertEqual(code, 0)
        self.assertEqual(self.pending(), [{"key": "k"}])
        installs = [c for c in runner.commands if c[:2] == ["npm", "install"]]
        self.assertEqual(installs, [])

    def test_missing_packages_change_nothing_and_fail(self):
        runner = FakeRunner(present=[PACKAGES[0]])
        code = regen.main(
            ["--registry-attempts", "2", "--registry-delay", "0"],
            root=self.root, runner=runner, sleep=lambda _: None,
        )
        self.assertEqual(code, 1)
        self.assertEqual(self.pending(), [{"key": "k"}])
        installs = [c for c in runner.commands if c[:2] == ["npm", "install"]]
        self.assertEqual(installs, [])

    def test_waits_for_registry_propagation_then_regenerates(self):
        runner = FakeRunner(present=[], appear_after_views=1)
        code = regen.main(
            ["--registry-attempts", "3", "--registry-delay", "0"],
            root=self.root, runner=runner, sleep=lambda _: None,
        )
        self.assertEqual(code, 0)
        self.assertEqual(self.pending(), [])
        installs = [c for c in runner.commands if c[:2] == ["npm", "install"]]
        self.assertEqual(len(installs), len(regen.PROJECTS))
        strict = [c for c in runner.commands if "--strict" in c]
        self.assertEqual(len(strict), 1)


if __name__ == "__main__":
    unittest.main()
