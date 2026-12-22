#!/usr/bin/env python3
"""Publish packaged pull request devkits to GitHub Packages.

Reads manifest.json from a directory produced by package_devkits.py
and publishes each artifact that is not already in the registry, so
re-running the workflow for the same pull request head is a no-op
instead of a version conflict. npm devkits go to
https://npm.pkg.github.com and the Java devkit to
https://maven.pkg.github.com/<owner>/<repository>, the layout the
aither-cli download path reads.

The token comes from GH_TOKEN or GITHUB_TOKEN and is never printed.
In the pull request workflow it is the workflow GITHUB_TOKEN with
packages: write. Use --dry-run to print the publish plan without
touching the registry.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

OWNER = "watashi-00"
REPOSITORY = "Aither"
NPM_REGISTRY = "https://npm.pkg.github.com"
MAVEN_REGISTRY = "https://maven.pkg.github.com"


def fail(message: str) -> "SystemExit":
    print(f"publish_devkits: {message}", file=sys.stderr)
    return SystemExit(1)


class Registry:
    """Small HTTP client for the two GitHub Packages registries."""

    def __init__(self, token: str, npm_registry: str = NPM_REGISTRY,
                 maven_registry: str = MAVEN_REGISTRY,
                 owner: str = OWNER, repository: str = REPOSITORY):
        self.token = token
        self.npm_registry = npm_registry.rstrip("/")
        self.maven_registry = maven_registry.rstrip("/")
        self.owner = owner
        self.repository = repository

    def request(self, method: str, url: str, body: bytes | None = None,
                content_type: str | None = None) -> tuple[int, bytes]:
        headers = {
            "Accept": "application/json",
            "User-Agent": "aither-devkit-publisher",
        }
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        if content_type:
            headers["Content-Type"] = content_type
        request = urllib.request.Request(url, data=body, method=method,
                                         headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as error:
            return error.code, error.read()

    def npm_package_url(self, package_name: str) -> str:
        quoted = urllib.parse.quote(package_name, safe="")
        return f"{self.npm_registry}/{quoted}"

    def npm_exists(self, package_name: str, version: str) -> bool:
        # GitHub Packages answers the per-version metadata endpoint
        # with HTTP 405; the package metadata document is the read
        # path it serves, with every published version under
        # "versions".
        status, body = self.request(
            "GET", self.npm_package_url(package_name))
        if status == 200:
            payload = json.loads(body.decode("utf-8"))
            entry = (payload.get("versions") or {}).get(version)
            if entry is None:
                return False
            integrity = (entry.get("dist") or {}).get("integrity", "")
            if not integrity:
                raise fail(f"npm registry metadata for {package_name}@"
                           f"{version} has no dist.integrity")
            return True
        if status == 404:
            return False
        raise fail(f"npm registry returned HTTP {status} checking "
                   f"{package_name}@{version}")

    def maven_file_url(self, group_id: str, artifact_id: str,
                       version: str, filename: str) -> str:
        group_path = group_id.replace(".", "/")
        return (f"{self.maven_registry}/{self.owner}/{self.repository}/"
                f"{group_path}/{artifact_id}/{version}/{filename}")

    def maven_exists(self, url: str) -> bool:
        status, _ = self.request("HEAD", url)
        if status == 200:
            return True
        if status == 404:
            return False
        raise fail(f"Maven registry returned HTTP {status} checking {url}")

    def maven_upload(self, url: str, path: Path, content_type: str) -> None:
        status, body = self.request("PUT", url, body=path.read_bytes(),
                                    content_type=content_type)
        if status not in (200, 201, 204):
            detail = body.decode("utf-8", "replace").strip()[:500]
            raise fail(f"Maven registry returned HTTP {status} uploading "
                       f"{path.name}: {detail}")


def publish_npm(registry: Registry, artifact: dict, version: str,
                directory: Path, dry_run: bool) -> str:
    package_name = artifact["package_name"]
    tarball = directory / artifact["file"]
    if dry_run:
        print(f"dry-run: would publish {package_name}@{version} "
              f"from {tarball.name} if not already present")
        return "dry-run"
    if registry.npm_exists(package_name, version):
        print(f"Already published, skipping {package_name}@{version}")
        return "skipped"
    npm = shutil.which("npm")
    if npm is None:
        raise fail("npm is required to publish JavaScript devkits")
    # Auth goes through a private userconfig file, never the command
    # line, so the token cannot land in process listings or logs.
    registry_host = urllib.parse.urlparse(registry.npm_registry).netloc
    with tempfile.TemporaryDirectory() as temp:
        npmrc = Path(temp) / ".npmrc"
        npmrc.write_text(
            f"@{OWNER}:registry={registry.npm_registry}\n"
            f"//{registry_host}/:_authToken={registry.token}\n",
            encoding="utf-8")
        npmrc.chmod(0o600)
        completed = subprocess.run(
            [npm, "publish", str(tarball.resolve()),
             f"--registry={registry.npm_registry}",
             f"--userconfig={npmrc}"],
            capture_output=True, text=True)
    if completed.returncode != 0:
        raise fail(f"npm publish failed for {package_name}@{version}: "
                   f"{completed.stderr.strip()}")
    if not registry.npm_exists(package_name, version):
        raise fail(f"npm registry does not serve {package_name}@{version} "
                   "after publish")
    print(f"Published {package_name}@{version}")
    return "published"


def publish_maven(registry: Registry, artifact: dict, version: str,
                  directory: Path, dry_run: bool) -> str:
    group_id, artifact_id = artifact["package_name"].split(":", 1)
    # The checksum sidecar goes last: its presence in the registry
    # means the jar and POM already landed, which is the order the
    # CLI download path relies on.
    files = [
        (artifact["pom_file"], "application/xml"),
        (artifact["file"], "application/java-archive"),
        (artifact["sha256_file"], "text/plain"),
    ]
    results = []
    for filename, content_type in files:
        url = registry.maven_file_url(group_id, artifact_id, version,
                                      filename)
        if dry_run:
            print(f"dry-run: would upload {filename} to {url} "
                  "if not already present")
            results.append("dry-run")
            continue
        if registry.maven_exists(url):
            print(f"Already published, skipping {filename}")
            results.append("skipped")
            continue
        registry.maven_upload(url, directory / filename, content_type)
        if not registry.maven_exists(url):
            raise fail(f"Maven registry does not serve {filename} "
                       "after upload")
        print(f"Published {filename}")
        results.append("published")
    if "published" in results:
        return "published"
    return results[0] if results else "skipped"


def publish(directory: Path, registry: Registry, dry_run: bool) -> dict:
    manifest_path = directory / "manifest.json"
    if not manifest_path.is_file():
        raise fail(f"{manifest_path} not found; run package_devkits.py first")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    version = manifest["version"]
    results = {}
    for artifact in manifest["artifacts"]:
        if artifact["package_type"] == "npm":
            results[artifact["id"]] = publish_npm(
                registry, artifact, version, directory, dry_run)
        elif artifact["package_type"] == "maven":
            results[artifact["id"]] = publish_maven(
                registry, artifact, version, directory, dry_run)
        else:
            raise fail(f"unknown package type {artifact['package_type']!r}")
    for entry in manifest.get("missing", []):
        print(f"Not published {entry['id']}: {entry['reason']}")
    return results


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=Path, required=True,
                        help="directory produced by package_devkits.py")
    parser.add_argument("--dry-run", action="store_true",
                        help="print the publish plan without uploading")
    parser.add_argument("--npm-registry", default=NPM_REGISTRY)
    parser.add_argument("--maven-registry", default=MAVEN_REGISTRY)
    parser.add_argument("--owner", default=OWNER)
    parser.add_argument("--repository", default=REPOSITORY)
    args = parser.parse_args()

    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    if not token and not args.dry_run:
        raise fail("GH_TOKEN or GITHUB_TOKEN with packages: write is "
                   "required to publish devkits")
    registry = Registry(token, args.npm_registry, args.maven_registry,
                        args.owner, args.repository)
    results = publish(args.dir, registry, args.dry_run)
    summary = ", ".join(f"{devkit_id}={result}"
                        for devkit_id, result in sorted(results.items()))
    print(f"Devkit publish result: {summary}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
