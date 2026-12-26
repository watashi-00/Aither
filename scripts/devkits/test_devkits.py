#!/usr/bin/env python3
"""Contract tests for the pull request devkit scripts.

Run from the repository root:
    python3 -m unittest discover -s scripts/devkits -p 'test_*.py'
"""

from __future__ import annotations

import hashlib
import json
import sys
import tarfile
import tempfile
import threading
import unittest
import zipfile
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import package_devkits
import publish_devkits
import retention

BASE = "0.7.0"
PR = 273
COMMIT = "abcdef0123456789abcdef0123456789abcdef01"
AUTHOR = "watashi-00"
VERSION = "0.7.0-pr.273.abcdef012345"


def stage_js_platform(root: Path, platform: str) -> Path:
    platform_root = root / platform
    prebuilds = platform_root / "prebuilds"
    for relative in package_devkits.JS_PLATFORM_FILES[platform]:
        target = prebuilds / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(f"native {platform} {relative}".encode())
    if platform == "win32-x64":
        (prebuilds / "libssl-3-x64.dll").write_bytes(b"ssl")
        (prebuilds / "libcrypto-3-x64.dll").write_bytes(b"crypto")
    (platform_root / "package.json").write_text(json.dumps({
        "name": f"@aither-runtime/sdk-js-{platform}",
        "version": BASE,
        "license": "Apache-2.0",
        "os": ["linux"],
        "cpu": ["x64"],
        "files": ["prebuilds/", "README.md", "LICENSE", "LUA-LICENSE.txt"],
    }), encoding="utf-8")
    return platform_root


def stage_java_jar(root: Path, platforms: list[str]) -> Path:
    jar = root / f"aither-sdk-{BASE}.jar"
    with zipfile.ZipFile(jar, "w") as archive:
        archive.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")
        archive.writestr("META-INF/LICENSE", "Apache License\n")
        archive.writestr("META-INF/LUA-LICENSE.txt", "Lua License\n")
        archive.writestr("io/aither/sdk/Runtime.class", b"class")
        archive.writestr(
            "META-INF/maven/io.github.watashi-00/aither-sdk/pom.xml",
            "<project/>")
        archive.writestr(
            "META-INF/maven/io.github.watashi-00/aither-sdk/"
            "pom.properties", "version=0.7.0\n")
        for platform in platforms:
            prefix = f"META-INF/aither/native/{platform}/"
            for relative in package_devkits.JAVA_PLATFORM_FILES[platform]:
                archive.writestr(prefix + relative, b"native")
            if platform == "windows-x86_64":
                archive.writestr(prefix + "libssl-3-x64.dll", b"ssl")
                archive.writestr(prefix + "libcrypto-3-x64.dll", b"crypto")
    return jar


class PackagingTest(unittest.TestCase):
    def package_all(self, root: Path) -> Path:
        license_path = root / "LICENSE"
        license_path.write_text("Apache License\n", encoding="utf-8")
        (root / "LUA-LICENSE.txt").write_text(
            "Lua License\n", encoding="utf-8")
        out = root / "out"
        out.mkdir()
        artifacts = []
        for platform in ("linux-x64", "linux-arm64", "win32-x64"):
            source = stage_js_platform(root, platform)
            artifacts.append(package_devkits.package_js(
                platform, source, out, VERSION, BASE, PR, COMMIT, AUTHOR,
                license_path))
        jar = stage_java_jar(root, package_devkits.JAVA_REQUIRED_PLATFORMS)
        artifact, platforms = package_devkits.package_java(
            jar, out, VERSION, BASE, PR, COMMIT, AUTHOR)
        artifacts.append(artifact)
        manifest = {
            "version": VERSION,
            "base_version": BASE,
            "pr_number": PR,
            "commit": COMMIT,
            "author": AUTHOR,
            "artifacts": artifacts,
            "java_platforms": platforms,
            "missing": [{"id": "js-darwin-arm64", "reason": "test"}],
        }
        (out / "manifest.json").write_text(json.dumps(manifest),
                                           encoding="utf-8")
        return out

    def test_version_contract(self):
        self.assertEqual(
            package_devkits.devkit_version(BASE, PR, COMMIT), VERSION)
        with self.assertRaises(SystemExit):
            package_devkits.devkit_version("0.7", PR, COMMIT)
        with self.assertRaises(SystemExit):
            package_devkits.devkit_version(BASE, PR, "not-a-commit")

    def test_packaged_devkits_match_cli_contract(self):
        with tempfile.TemporaryDirectory() as temp:
            out = self.package_all(Path(temp))
            manifest = package_devkits.verify_dir(
                out, BASE, PR, COMMIT, AUTHOR)
            self.assertEqual(len(manifest["artifacts"]), 4)
            self.assertEqual(manifest["java_platforms"],
                             package_devkits.JAVA_REQUIRED_PLATFORMS)

            npm_artifact = manifest["artifacts"][0]
            with tarfile.open(out / npm_artifact["file"], "r:gz") as archive:
                package = json.loads(
                    archive.extractfile("package/package.json").read())
                names = archive.getnames()
            self.assertIn("package/LICENSE", names)
            self.assertIn("package/LUA-LICENSE.txt", names)
            self.assertEqual(package["name"],
                             "@watashi-00/aither-devkit-js-linux-x64")
            self.assertEqual(package["version"], VERSION)
            self.assertEqual(package["aitherDevkit"], {
                "id": "js-linux-x64",
                "kind": "js",
                "platform": "linux-x64",
                "base_version": BASE,
                "pr_number": PR,
                "commit": COMMIT,
                "author": AUTHOR,
            })
            self.assertEqual(
                package["publishConfig"]["registry"],
                "https://npm.pkg.github.com")
            self.assertEqual(
                package["repository"]["url"],
                "https://github.com/watashi-00/Aither.git")

            java_artifact = manifest["artifacts"][-1]
            jar_path = out / java_artifact["file"]
            self.assertEqual(
                jar_path.name, f"aither-devkit-java-{VERSION}.jar")
            with zipfile.ZipFile(jar_path) as archive:
                names = archive.namelist()
                embedded = json.loads(archive.read("aither-devkit.json"))
            self.assertEqual(embedded, {
                "id": "java",
                "kind": "java",
                "base_version": BASE,
                "pr_number": PR,
                "commit": COMMIT,
                "author": AUTHOR,
            })
            self.assertNotIn("platform", embedded)
            self.assertIn("META-INF/LICENSE", names)
            self.assertIn("META-INF/LUA-LICENSE.txt", names)
            self.assertFalse(any(
                "aither-sdk/pom" in name for name in names))
            sidecar = (out / java_artifact["sha256_file"]).read_text(
                encoding="utf-8").split()
            self.assertEqual(
                sidecar[0],
                hashlib.sha256(jar_path.read_bytes()).hexdigest())
            self.assertEqual(sidecar[1], jar_path.name)

    def test_verify_rejects_tampered_metadata(self):
        with tempfile.TemporaryDirectory() as temp:
            out = self.package_all(Path(temp))
            with self.assertRaises(SystemExit):
                package_devkits.verify_dir(out, BASE, PR + 1, COMMIT, AUTHOR)

    def test_js_bundle_without_lua_license_fails(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = stage_js_platform(root, "linux-x64")
            license_path = root / "LICENSE"
            license_path.write_text("Apache License\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                package_devkits.package_js(
                    "linux-x64", source, root, VERSION, BASE, PR, COMMIT,
                    AUTHOR, license_path)

    def test_java_jar_without_required_platform_fails(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            jar = stage_java_jar(root, ["linux-x86_64"])
            with self.assertRaises(SystemExit):
                package_devkits.package_java(
                    jar, root, VERSION, BASE, PR, COMMIT, AUTHOR)

    def test_js_bundle_missing_prebuild_fails(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = stage_js_platform(root, "linux-x64")
            (source / "prebuilds" / "aither_napi.node").unlink()
            with self.assertRaises(SystemExit):
                package_devkits.package_js(
                    "linux-x64", source, root, VERSION, BASE, PR, COMMIT,
                    AUTHOR, root / "LICENSE")


class PublishTest(unittest.TestCase):
    def test_maven_upload_order_and_skip_existing(self):
        requests = []
        existing = {f"/watashi-00/Aither/io/github/watashi-00/"
                    f"aither-devkit-java/{VERSION}/"
                    f"aither-devkit-java-{VERSION}.pom"}

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_HEAD(self):
                requests.append(("HEAD", self.path))
                self.send_response(200 if self.path in existing else 404)
                self.end_headers()

            def do_PUT(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                requests.append(("PUT", self.path, body,
                                 self.headers.get("Authorization")))
                existing.add(self.path)
                self.send_response(201)
                self.end_headers()

        server = HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                artifact = {
                    "id": "java",
                    "package_type": "maven",
                    "package_name": "io.github.watashi-00:aither-devkit-java",
                    "file": f"aither-devkit-java-{VERSION}.jar",
                    "pom_file": f"aither-devkit-java-{VERSION}.pom",
                    "sha256_file": f"aither-devkit-java-{VERSION}.jar.sha256",
                }
                for key in ("file", "pom_file", "sha256_file"):
                    (root / artifact[key]).write_bytes(key.encode())
                registry = publish_devkits.Registry(
                    "test-token",
                    maven_registry=f"http://127.0.0.1:{server.server_port}")
                result = publish_devkits.publish_maven(
                    registry, artifact, VERSION, root, dry_run=False)
            self.assertEqual(result, "published")
            puts = [request[1] for request in requests
                    if request[0] == "PUT"]
            self.assertEqual([Path(path).name for path in puts], [
                f"aither-devkit-java-{VERSION}.jar",
                f"aither-devkit-java-{VERSION}.jar.sha256",
            ])
            self.assertTrue(all(
                request[3] == "Bearer test-token"
                for request in requests if request[0] == "PUT"))
        finally:
            server.shutdown()
            server.server_close()

    def test_npm_exists_reads_package_metadata(self):
        # GitHub Packages answers the per-version metadata endpoint
        # with HTTP 405 and serves the package document instead.
        paths = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                paths.append(self.path)
                if self.path.endswith("/" + VERSION):
                    self.send_response(405)
                    self.end_headers()
                    return
                body = json.dumps({"versions": {
                    VERSION: {"dist": {"integrity": "sha512-test"}},
                }}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            registry = publish_devkits.Registry(
                "test-token",
                npm_registry=f"http://127.0.0.1:{server.server_port}")
            name = "@watashi-00/aither-devkit-js-linux-x64"
            self.assertTrue(registry.npm_exists(name, VERSION))
            self.assertFalse(registry.npm_exists(
                name, "0.7.0-pr.999.abcdef012345"))
            self.assertTrue(all(
                not path.endswith("/" + VERSION) for path in paths))
        finally:
            server.shutdown()
            server.server_close()

    def test_dry_run_touches_nothing(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "manifest.json").write_text(json.dumps({
                "version": VERSION,
                "artifacts": [{
                    "id": "js-linux-x64",
                    "package_type": "npm",
                    "package_name": "@watashi-00/aither-devkit-js-linux-x64",
                    "file": "devkit.tgz",
                }],
                "missing": [],
            }), encoding="utf-8")
            registry = publish_devkits.Registry(
                "", npm_registry="http://127.0.0.1:1")
            results = publish_devkits.publish(root, registry, dry_run=True)
            self.assertEqual(results, {"js-linux-x64": "dry-run"})


def entry(devkit_id, pr, state, published, version_id=1):
    return {
        "id": devkit_id,
        "package_type": "npm",
        "package_name": f"@watashi-00/aither-devkit-{devkit_id}",
        "version_id": version_id,
        "version": f"0.7.0-pr.{pr}.abcdef012345",
        "pr_number": pr,
        "pr_state": state,
        "published_at": published,
    }


class RetentionTest(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 12, 22, tzinfo=timezone.utc)

    def test_open_pr_keeps_newest_and_ages_superseded_from_newer(self):
        entries = [
            entry("js-linux-x64", 10, "open",
                  self.now - timedelta(days=30), 1),
            entry("js-linux-x64", 10, "open",
                  self.now - timedelta(days=6), 2),
        ]
        # The superseded build is 30 days old, but the newer build
        # only exists for 6 days, so nothing is deleted yet.
        self.assertEqual(retention.plan(entries, self.now), [])
        entries[1]["published_at"] = self.now - timedelta(days=8)
        candidates = retention.plan(entries, self.now)
        self.assertEqual([c["version_id"] for c in candidates], [1])

    def test_closed_pr_last_build_after_14_days(self):
        entries = [
            entry("java", 11, "merged", self.now - timedelta(days=13), 1),
        ]
        self.assertEqual(retention.plan(entries, self.now), [])
        entries[0]["published_at"] = self.now - timedelta(days=15)
        candidates = retention.plan(entries, self.now)
        self.assertEqual([c["version_id"] for c in candidates], [1])

    def test_unknown_state_and_other_devkits_are_kept(self):
        entries = [
            entry("java", 12, "unknown", self.now - timedelta(days=60), 1),
            entry("js-linux-x64", 12, "open",
                  self.now - timedelta(days=60), 2),
        ]
        self.assertEqual(retention.plan(entries, self.now), [])

    def test_unknown_state_superseded_builds_are_kept(self):
        entries = [
            entry("java", 12, "unknown", self.now - timedelta(days=30), 1),
            entry("java", 12, "unknown", self.now - timedelta(days=20), 2),
        ]
        self.assertEqual(retention.plan(entries, self.now), [])

    def test_same_instant_builds_age_from_the_newer_entry(self):
        published = self.now - timedelta(days=8)
        entries = [
            entry("java", 12, "open", published, 1),
            entry("java", 12, "open", published, 2),
        ]
        candidates = retention.plan(entries, self.now)
        self.assertEqual(len(candidates), 1)

    def test_entries_list_versions_per_catalog_package(self):
        class FakeGitHub(retention.GitHub):
            def request(self, method, path):
                if "/pulls?state=all" in path:
                    return 200, [{"number": 273, "state": "open",
                                  "merged_at": None}]
                if "aither-devkit-js-linux-x64/versions" in path:
                    return 200, [{
                        "id": 7,
                        "name": VERSION,
                        "created_at": "2026-12-22T00:00:00Z",
                    }, {
                        "id": 8,
                        "name": "0.7.0",
                        "created_at": "2026-12-22T00:00:00Z",
                    }]
                if "io.github.watashi-00%3Aaither-devkit-java" in path:
                    return 404, {"message": "Not Found"}
                if "io.github.watashi-00.aither-devkit-java" in path:
                    return 200, [{
                        "id": 9,
                        "name": VERSION,
                        "created_at": "2026-12-22T00:00:00Z",
                    }]
                return 404, {"message": "Not Found"}

        entries = FakeGitHub("token").entries()
        self.assertEqual(
            [(e["id"], e["version_id"], e["pr_state"]) for e in entries],
            [("js-linux-x64", 7, "open"), ("java", 9, "open")])
        self.assertEqual(entries[1]["package_name"],
                         "io.github.watashi-00.aither-devkit-java")

    def test_release_versions_never_parse_as_devkits(self):
        self.assertIsNone(retention.parse_version("0.7.0"))
        self.assertEqual(
            retention.parse_version(VERSION), ("0.7.0", 273, "abcdef012345"))


if __name__ == "__main__":
    unittest.main()
