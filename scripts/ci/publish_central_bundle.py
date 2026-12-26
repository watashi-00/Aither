#!/usr/bin/env python3
"""Upload the exact validated signed bundle to the Central Portal.

The bundle zip produced by ``mvn deploy -DskipUpload=true -Prelease``
is uploaded byte for byte through the Portal Publisher API instead of
rebuilding with a second ``mvn deploy``, so the bytes that were gated
against the quota are the bytes Central receives. Publishing stays
USER_MANAGED: the deployment must reach VALIDATED here, and a person
presses Publish in the Portal, matching the previous plugin default.
Re-running after that manual publish is handled by the caller, which
skips the upload when the version already serves on Central.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import sys
import time
import urllib.request
import uuid
from pathlib import Path

API = "https://central.sonatype.com/api/v1/publisher"
TERMINAL_OK = {"VALIDATED", "PUBLISHING", "PUBLISHED"}
TERMINAL_BAD = {"FAILED"}


def auth_header(username: str, password: str) -> str:
    token = base64.b64encode(f"{username}:{password}".encode()).decode()
    return f"Bearer {token}"


def classify(state: str) -> str:
    if state in TERMINAL_OK:
        return "ok"
    if state in TERMINAL_BAD:
        return "failed"
    return "wait"


def request(method: str, url: str, auth: str, body: bytes | None = None,
            content_type: str | None = None) -> bytes:
    headers = {"Authorization": auth}
    if content_type:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(url, data=body, method=method, headers=headers)
    with urllib.request.urlopen(req, timeout=300) as response:
        return response.read()


def upload(bundle: Path, name: str, auth: str) -> str:
    boundary = uuid.uuid4().hex
    body = b"".join([
        f"--{boundary}\r\n".encode(),
        f'Content-Disposition: form-data; name="bundle"; '
        f'filename="{bundle.name}"\r\n'.encode(),
        b"Content-Type: application/octet-stream\r\n\r\n",
        bundle.read_bytes(),
        f"\r\n--{boundary}--\r\n".encode(),
    ])
    raw = request(
        "POST",
        f"{API}/upload?name={name}&publishingType=USER_MANAGED",
        auth, body, f"multipart/form-data; boundary={boundary}",
    )
    return raw.decode().strip().strip('"')


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--name", required=True)
    parser.add_argument("--timeout-seconds", type=int, default=1800)
    args = parser.parse_args(argv)

    username = os.environ.get("CENTRAL_USERNAME", "")
    password = os.environ.get("CENTRAL_PASSWORD", "")
    if not username or not password:
        print("CENTRAL_USERNAME/CENTRAL_PASSWORD are not set", file=sys.stderr)
        return 1
    auth = auth_header(username, password)
    deployment = upload(args.bundle, args.name, auth)
    print(f"Central deployment {deployment} uploaded from {args.bundle}")
    deadline = time.monotonic() + args.timeout_seconds
    while True:
        raw = request("POST", f"{API}/status?id={deployment}", auth, b"")
        status = json.loads(raw)
        state = status.get("deploymentState", "")
        print(f"Central deployment {deployment}: {state}", flush=True)
        verdict = classify(state)
        if verdict == "ok":
            print("Deployment validated. Publish it in the Central Portal, "
                  "then re-run the release workflow to finish assets, "
                  "lockfiles, and the site rebuild.")
            return 0
        if verdict == "failed":
            print(f"Central validation failed: {status.get('errors')}",
                  file=sys.stderr)
            return 1
        if time.monotonic() >= deadline:
            print("Timed out waiting for Central validation", file=sys.stderr)
            return 1
        time.sleep(20)


if __name__ == "__main__":
    raise SystemExit(main())
