#!/usr/bin/env python3
"""Fetch and verify the darwin-arm64 release artifact from CircleCI.

CircleCI builds and tests macOS on release tags; GitHub Actions only
publishes. This script is the boundary: it waits for the CircleCI
macos-js job of the exact release tag and commit, downloads the
artifact tarball and its SHA-256 file, verifies the outer checksum,
the manifest tag and commit, and every inner file checksum, then
extracts the staged tree for the publish workflows.

Authentication is a CircleCI project API token with Read Only scope
(API v1), provided as CIRCLECI_TOKEN. Without it the script fails
closed: no darwin artifact, no publish.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import tarfile
import time
import urllib.error
import urllib.request
from pathlib import Path

API_BASE = "https://circleci.com/api/v1.1"
ARTIFACT_TARBALL = "aither-darwin-arm64.tar.gz"
ARTIFACT_CHECKSUM = "aither-darwin-arm64.tar.gz.sha256"
JOB_NAME = "macos-js"


def fail(message: str) -> "SystemExit":
    print(f"fetch_circleci_darwin: {message}", file=sys.stderr)
    return SystemExit(1)


def api_get(path: str, token: str) -> bytes:
    request = urllib.request.Request(
        f"{API_BASE}{path}",
        headers={"Circle-Token": token, "Accept": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()


def find_job(token: str, project: str, tag: str, commit: str) -> dict | None:
    """Return the macos-js job for this tag and commit, if it exists."""
    raw = api_get(f"/project/github/{project}", token)
    jobs = json.loads(raw)
    for job in jobs:
        if job.get("vcs_tag") != tag:
            continue
        if commit and job.get("vcs_revision") != commit:
            continue
        workflows = job.get("workflows") or {}
        if workflows.get("job_name") != JOB_NAME:
            continue
        return job
    return None


def wait_for_job(
    token: str, project: str, tag: str, commit: str, timeout_seconds: int
) -> dict:
    deadline = time.monotonic() + timeout_seconds
    while True:
        try:
            job = find_job(token, project, tag, commit)
        except urllib.error.HTTPError as error:
            raise fail(f"CircleCI API returned HTTP {error.code} listing jobs")
        except urllib.error.URLError as error:
            raise fail(f"CircleCI API unreachable: {error.reason}")
        if job is not None:
            status = job.get("status")
            if status == "success":
                return job
            if status in {"failed", "canceled", "cancelled", "timedout",
                          "infrastructure_fail", "not_run"}:
                raise fail(
                    f"CircleCI {JOB_NAME} job for tag {tag} ended with "
                    f"status {status}; refusing to publish darwin"
                )
            print(f"CircleCI {JOB_NAME} for {tag}: {status}, waiting...",
                  flush=True)
        else:
            print(f"No CircleCI {JOB_NAME} job for tag {tag} yet, waiting...",
                  flush=True)
        if time.monotonic() >= deadline:
            raise fail(
                f"timed out after {timeout_seconds}s waiting for the "
                f"CircleCI {JOB_NAME} job of tag {tag}"
            )
        time.sleep(30)


def download_artifacts(token: str, project: str, job: dict,
                       out_dir: Path) -> tuple[Path, Path]:
    build_num = job["build_num"]
    raw = api_get(f"/project/github/{project}/{build_num}/artifacts", token)
    artifacts = json.loads(raw)
    urls = {}
    for artifact in artifacts:
        path = artifact.get("path", "")
        name = Path(path).name
        if name in {ARTIFACT_TARBALL, ARTIFACT_CHECKSUM}:
            urls[name] = artifact["url"]
    missing = {ARTIFACT_TARBALL, ARTIFACT_CHECKSUM} - urls.keys()
    if missing:
        raise fail(f"CircleCI job {build_num} is missing artifacts: "
                   f"{sorted(missing)}")
    out_dir.mkdir(parents=True, exist_ok=True)
    downloaded = {}
    for name, url in urls.items():
        request = urllib.request.Request(
            url, headers={"Circle-Token": token})
        target = out_dir / name
        with urllib.request.urlopen(request, timeout=300) as response:
            target.write_bytes(response.read())
        downloaded[name] = target
    return downloaded[ARTIFACT_TARBALL], downloaded[ARTIFACT_CHECKSUM]


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_and_extract(tarball: Path, checksum_file: Path, tag: str,
                       commit: str, extract_dir: Path) -> Path:
    expected_line = checksum_file.read_text(encoding="utf-8").strip()
    expected = expected_line.split()[0].lower() if expected_line else ""
    actual = sha256_of(tarball)
    if actual != expected:
        raise fail(f"tarball SHA-256 mismatch: expected {expected}, "
                   f"got {actual}")

    extract_dir.mkdir(parents=True, exist_ok=True)
    with tarfile.open(tarball, "r:gz") as archive:
        for member in archive.getmembers():
            member_path = Path(member.name)
            if member_path.is_absolute() or ".." in member_path.parts:
                raise fail(f"unsafe path in artifact tarball: {member.name}")
            if not (member.isfile() or member.isdir()):
                raise fail(f"unsupported entry in artifact tarball: "
                           f"{member.name}")
        archive.extractall(extract_dir, filter="data")

    staged = extract_dir / "darwin-artifact"
    manifest_path = staged / "manifest.json"
    if not manifest_path.is_file():
        raise fail("artifact tarball has no darwin-artifact/manifest.json")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if manifest.get("tag") != tag:
        raise fail(f"manifest tag {manifest.get('tag')!r} does not match "
                   f"release tag {tag!r}")
    if commit and manifest.get("commit") != commit:
        raise fail(f"manifest commit {manifest.get('commit')!r} does not "
                   f"match release commit {commit!r}")
    if manifest.get("platform") != "darwin-arm64":
        raise fail(f"manifest platform {manifest.get('platform')!r} is "
                   f"not darwin-arm64")

    sums_path = staged / "SHA256SUMS.txt"
    if not sums_path.is_file():
        raise fail("artifact tarball has no SHA256SUMS.txt")
    checked = 0
    for line in sums_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        expected_hash, _, relative = line.partition("  ")
        if not relative:
            expected_hash, _, relative = line.partition(" *")
        target = staged / relative
        if not target.is_file():
            raise fail(f"SHA256SUMS.txt lists missing file {relative}")
        if sha256_of(target) != expected_hash.lower():
            raise fail(f"SHA-256 mismatch for {relative}")
        checked += 1
    if checked == 0:
        raise fail("SHA256SUMS.txt is empty")

    for required in (
        "java-native/libaither_java.dylib",
        "java-native/libaither_shim.dylib",
        "java-native/liblua5.5.dylib",
        "java-native/libssl.3.dylib",
        "java-native/libcrypto.3.dylib",
        "java-native/lua/aither/transport/_native.so",
        "java-native/lua/aither/fs/_native.so",
        "npm-prebuild/package.json",
        "npm-prebuild/prebuilds/aither_napi.node",
        "npm-prebuild/prebuilds/libaither_shim.dylib",
        "npm-prebuild/prebuilds/liblua5.5.dylib",
        "npm-prebuild/prebuilds/libssl.3.dylib",
        "npm-prebuild/prebuilds/libcrypto.3.dylib",
        "npm-prebuild/prebuilds/lua/aither/transport/_native.so",
        "npm-prebuild/prebuilds/lua/aither/fs/_native.so",
    ):
        if not (staged / required).is_file():
            raise fail(f"artifact is missing required file {required}")

    print(f"Verified darwin-arm64 artifact for {tag}: "
          f"{checked} inner files, tarball SHA-256 {actual}")
    return staged


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True,
                        help="release tag CircleCI built, e.g. v0.7.0")
    parser.add_argument("--commit", default="",
                        help="commit the tag must point at")
    parser.add_argument("--project", default="watashi-00/Aither",
                        help="CircleCI GitHub project slug owner/repo")
    parser.add_argument("--out-dir", required=True,
                        help="directory receiving the extracted artifact")
    parser.add_argument("--timeout-minutes", type=int, default=90)
    args = parser.parse_args()

    token = os.environ.get("CIRCLECI_TOKEN", "")
    if not token:
        raise fail("CIRCLECI_TOKEN is not set; a CircleCI project API "
                   "token with Read Only scope is required to fetch the "
                   "darwin artifact")

    job = wait_for_job(token, args.project, args.tag, args.commit,
                       args.timeout_minutes * 60)
    print(f"CircleCI {JOB_NAME} job {job['build_num']} succeeded for "
          f"{args.tag}")
    download_dir = Path(args.out_dir) / "download"
    tarball, checksum_file = download_artifacts(
        token, args.project, job, download_dir)
    verify_and_extract(tarball, checksum_file, args.tag, args.commit,
                       Path(args.out_dir))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
