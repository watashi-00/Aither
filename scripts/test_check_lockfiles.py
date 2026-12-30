#!/usr/bin/env python3
"""Tests for scripts/check-lockfiles.py against synthetic trees."""

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location(
    "check_lockfiles", Path(__file__).with_name("check-lockfiles.py")
)
check_lockfiles = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check_lockfiles)


def write_tree(root, sdk_entry, pending, quickstart_entry=None):
    (root / "VERSION").write_text("0.9.0\n", encoding="utf-8")
    (root / "PUBLISHED_VERSION").write_text("0.8.0\n", encoding="utf-8")
    for project in check_lockfiles.PROJECTS:
        directory = root / project
        directory.mkdir(parents=True)
        manifest = {"name": "fixture", "version": "0.9.0"}
        lock = {
            "name": "fixture",
            "version": "0.9.0",
            "packages": {"": {"name": "fixture", "version": "0.9.0"}},
        }
        if project == "sdks/aither-js" and sdk_entry is not None:
            manifest["optionalDependencies"] = {
                "@aither-runtime/sdk-js-linux-x64": "0.9.0"
            }
            lock["packages"][""]["optionalDependencies"] = dict(
                manifest["optionalDependencies"]
            )
            lock["packages"][
                "node_modules/@aither-runtime/sdk-js-linux-x64"
            ] = sdk_entry
        if project == "examples/quickstart/javascript" \
                and quickstart_entry is not None:
            manifest["dependencies"] = {
                "@aither-runtime/sdk-js": quickstart_entry["version"]
            }
            lock["packages"][""]["dependencies"] = dict(
                manifest["dependencies"]
            )
            lock["packages"][
                "node_modules/@aither-runtime/sdk-js"
            ] = quickstart_entry
        (directory / "package.json").write_text(
            json.dumps(manifest), encoding="utf-8"
        )
        (directory / "package-lock.json").write_text(
            json.dumps(lock), encoding="utf-8"
        )
    scripts = root / "scripts"
    scripts.mkdir(exist_ok=True)
    (scripts / "lockfile-pending.json").write_text(
        json.dumps({"pending": pending}), encoding="utf-8"
    )


OLD_ENTRY = {
    "version": "0.8.0",
    "resolved": "https://registry.npmjs.org/@aither-runtime/"
    "sdk-js-linux-x64/-/sdk-js-linux-x64-0.8.0.tgz",
    "integrity": "sha512-fixture",
}
PENDING_KEY = (
    "sdks/aither-js:node_modules/@aither-runtime/"
    "sdk-js-linux-x64:internal-version"
)


class CheckLockfilesTest(unittest.TestCase):
    def run_check(self, entry, pending, argv=(), quickstart_entry=None):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_tree(root, entry, pending, quickstart_entry)
            return check_lockfiles.main(list(argv), root=root)

    def test_consistent_tree_passes_strict(self):
        entry = dict(OLD_ENTRY, version="0.9.0")
        entry["resolved"] = entry["resolved"].replace("0.8.0", "0.9.0")
        self.assertEqual(self.run_check(entry, [], ["--strict"]), 0)

    def test_undeclared_old_internal_version_fails(self):
        self.assertEqual(self.run_check(OLD_ENTRY, []), 1)

    def test_declared_pending_passes_but_not_strict(self):
        pending = [{"key": PENDING_KEY, "reason": "not published yet"}]
        self.assertEqual(self.run_check(OLD_ENTRY, pending), 0)
        self.assertEqual(
            self.run_check(OLD_ENTRY, pending, ["--strict"]), 1
        )

    def test_stale_pending_declaration_fails(self):
        entry = dict(OLD_ENTRY, version="0.9.0")
        entry["resolved"] = entry["resolved"].replace("0.8.0", "0.9.0")
        pending = [{"key": PENDING_KEY, "reason": "leftover"}]
        self.assertEqual(self.run_check(entry, pending), 1)

    def test_resolved_tarball_version_mismatch_fails(self):
        entry = dict(OLD_ENTRY, version="0.9.0")
        self.assertEqual(self.run_check(entry, []), 1)

    def test_quickstart_resolves_to_published_version(self):
        entry = dict(OLD_ENTRY, version="0.9.0")
        entry["resolved"] = entry["resolved"].replace("0.8.0", "0.9.0")
        quickstart = {
            "version": "0.8.0",
            "resolved": "https://registry.npmjs.org/@aither-runtime/"
            "sdk-js/-/sdk-js-0.8.0.tgz",
            "integrity": "sha512-fixture",
        }
        self.assertEqual(
            self.run_check(entry, [], ["--strict"], quickstart), 0
        )
        quickstart["version"] = "0.9.0"
        quickstart["resolved"] = quickstart["resolved"].replace(
            "0.8.0", "0.9.0")
        self.assertEqual(
            self.run_check(entry, [], ["--strict"], quickstart), 1
        )

    def test_missing_integrity_fails(self):
        entry = dict(OLD_ENTRY, version="0.9.0")
        entry["resolved"] = entry["resolved"].replace("0.8.0", "0.9.0")
        del entry["integrity"]
        self.assertEqual(self.run_check(entry, []), 1)


if __name__ == "__main__":
    unittest.main()
