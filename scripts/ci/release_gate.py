#!/usr/bin/env python3
"""Release gates that sit above the per-workflow publish jobs.

Subcommands:
  ci-green      Require a green ci-gate check run on the exact commit.
                Input is the GitHub check-runs JSON for that commit
                (``gh api repos/<owner>/<repo>/commits/<sha>/check-runs``).
  npm-decision  Decide publish / skip / fail for one npm tarball by
                comparing its sha512 integrity with the registry copy.
  npm-wait      Wait for a just-published npm version to become
                readable and print its registry integrity.
  manifest      Write or verify a SHA-256 manifest (release record)
                over a directory of artifacts.
  candidate-manifest
                Write the candidate hash manifest for the exact
                artifact bytes validated before publishing.
  candidate-check
                Fail unless the artifacts about to publish are
                byte-identical to the candidate manifest.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import subprocess
import sys
import time
import zipfile
from collections.abc import Callable
from pathlib import Path


def fail(message: str) -> int:
    print(f"::error::Release gate: {message}", file=sys.stderr)
    return 1


def ci_green(check_runs: list[dict], commit: str, gate: str = "ci-gate") -> str | None:
    """Return an error message, or None when the gate is green."""
    runs = [r for r in check_runs if r.get("name") == gate]
    if not runs:
        return f"no {gate} check run exists for commit {commit}; publish requires green CI on the exact commit"
    for run in runs:
        if (run.get("head_sha") or "").lower() != commit.lower():
            return f"{gate} check run is for {run.get('head_sha')}, not {commit}"
    latest = max(runs, key=lambda r: r.get("started_at") or "")
    if latest.get("status") != "completed":
        return f"latest {gate} for {commit} is {latest.get('status')}, not completed"
    if latest.get("conclusion") != "success":
        return f"latest {gate} for {commit} concluded {latest.get('conclusion')}, not success"
    return None


def tarball_integrity(path: Path) -> str:
    digest = hashlib.sha512(path.read_bytes()).digest()
    return "sha512-" + base64.b64encode(digest).decode()


def npm_decision(local_integrity: str, registry_integrity: str | None) -> str:
    if registry_integrity is None:
        return "publish"
    if registry_integrity == local_integrity:
        return "skip"
    return "fail"


def wait_for_npm_integrity(
    fetch: Callable[[], str],
    *,
    attempts: int = 30,
    delay_seconds: float = 10,
    sleep: Callable[[float], None] = time.sleep,
    on_retry: Callable[[int, int, str], None] | None = None,
) -> str:
    """Return registry integrity, retrying while npm propagation lags.

    ``npm publish`` can succeed before ``npm view`` can read the new
    version; the read returns 404 for a short propagation window.
    Retry that read instead of treating a successful publish as a
    failed release. The caller still compares the returned integrity
    with the local tarball, so a divergent registry copy fails.
    """
    if attempts < 1:
        raise ValueError("attempts must be at least 1")
    if delay_seconds < 0:
        raise ValueError("delay_seconds must not be negative")

    last_error = "registry returned no integrity"
    for attempt in range(1, attempts + 1):
        try:
            integrity = fetch().strip()
        except Exception as error:  # npm view exits nonzero on a 404.
            last_error = str(error).strip() or error.__class__.__name__
        else:
            if integrity:
                return integrity
            last_error = "registry returned no integrity"

        if attempt < attempts:
            if on_retry is not None:
                on_retry(attempt, attempts, last_error)
            sleep(delay_seconds)

    raise TimeoutError(
        f"npm version was not readable after {attempts} attempts: {last_error}"
    )


def fetch_npm_integrity(package: str, registry: str) -> str:
    completed = subprocess.run(
        [
            "npm",
            "view",
            package,
            "dist.integrity",
            f"--registry={registry}",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        detail = (completed.stderr or completed.stdout).strip()
        raise RuntimeError(detail or f"npm view exited {completed.returncode}")
    return completed.stdout


def sha256_of(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_manifest(directory: Path, version: str, commit: str) -> dict:
    artifacts = {
        p.name: sha256_of(p)
        for p in sorted(directory.iterdir())
        if p.is_file() and p.name not in {"release-record.json", "SHA256SUMS.txt"}
    }
    return {"version": version, "commit": commit, "artifacts": artifacts}


def verify_manifest(directory: Path, manifest: dict) -> list[str]:
    errors = []
    for name, expected in sorted(manifest.get("artifacts", {}).items()):
        target = directory / name
        if not target.is_file():
            errors.append(f"{name} is missing")
        elif sha256_of(target) != expected:
            errors.append(f"{name} SHA-256 {sha256_of(target)} != recorded {expected}")
    return errors


CANDIDATE_SUFFIXES = (".tgz", ".jar")


def candidate_artifacts(directory: Path) -> dict[str, str]:
    return {
        p.name: sha256_of(p)
        for p in sorted(directory.iterdir())
        if p.is_file() and p.name.endswith(CANDIDATE_SUFFIXES)
        and "-sources" not in p.name and "-javadoc" not in p.name
    }


def bundle_artifacts(bundle: Path) -> dict[str, str]:
    artifacts = {}
    with zipfile.ZipFile(bundle) as z:
        for name in z.namelist():
            base = name.rsplit("/", 1)[-1]
            if base.endswith(".jar") and "-sources" not in base \
                    and "-javadoc" not in base:
                artifacts[base] = hashlib.sha256(z.read(name)).hexdigest()
    return artifacts


def candidate_errors(manifest: dict, actual: dict[str, str],
                     version: str, commit: str,
                     include: str = "") -> list[str]:
    """Exact-set comparison within the selected surface.

    ``include`` selects one surface by suffix (.tgz or .jar) so the
    npm job checks tarballs and the Java job checks jars against the
    same full manifest.
    """
    errors = []
    if manifest.get("version") != version:
        errors.append(
            f"candidate manifest version {manifest.get('version')} "
            f"!= release version {version}")
    if manifest.get("commit") != commit:
        errors.append(
            f"candidate manifest commit {manifest.get('commit')} "
            f"!= release commit {commit}")
    expected = {
        name: digest
        for name, digest in (manifest.get("artifacts") or {}).items()
        if not include or name.endswith(include)
    }
    if not expected:
        errors.append("candidate manifest selects no artifacts")
    for name, digest in sorted(expected.items()):
        if name not in actual:
            errors.append(f"{name} is missing from the publish set")
        elif actual[name] != digest:
            errors.append(
                f"{name} SHA-256 {actual[name]} != candidate {digest}; "
                "the bytes about to publish are not the validated bytes")
    for name in sorted(actual):
        if (not include or name.endswith(include)) and name not in expected:
            errors.append(f"{name} is not in the candidate manifest")
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("ci-green")
    p.add_argument("--commit", required=True)
    p.add_argument("--gate", default="ci-gate")
    p.add_argument("check_runs_json")

    p = sub.add_parser("npm-decision")
    p.add_argument("--tarball", required=True, type=Path)
    p.add_argument("--registry-integrity", default="")

    p = sub.add_parser("npm-wait")
    p.add_argument("--package", required=True, help="name@version to read")
    p.add_argument("--registry", default="https://registry.npmjs.org")
    p.add_argument("--attempts", type=int, default=30)
    p.add_argument("--delay-seconds", type=float, default=10)

    p = sub.add_parser("manifest")
    p.add_argument("--directory", required=True, type=Path)
    p.add_argument("--version", required=True)
    p.add_argument("--commit", required=True)
    p.add_argument("--expected", type=Path, help="JSON file of name -> sha256 to verify against")

    p = sub.add_parser("candidate-manifest")
    p.add_argument("--directory", required=True, type=Path)
    p.add_argument("--version", required=True)
    p.add_argument("--commit", required=True)
    p.add_argument("--output", required=True, type=Path)

    p = sub.add_parser("candidate-check")
    p.add_argument("--manifest", required=True,
                   help="candidate manifest JSON, as a path or inline JSON")
    p.add_argument("--version", required=True)
    p.add_argument("--commit", required=True)
    p.add_argument("--include", default="",
                   help="only check artifacts with this suffix")
    source = p.add_mutually_exclusive_group(required=True)
    source.add_argument("--directory", type=Path)
    source.add_argument("--bundle", type=Path,
                        help="Maven Central bundle zip")

    args = parser.parse_args(argv)

    if args.command == "ci-green":
        data = json.loads(Path(args.check_runs_json).read_text(encoding="utf-8"))
        runs = data.get("check_runs", data) if isinstance(data, dict) else data
        error = ci_green(runs, args.commit, args.gate)
        if error:
            return fail(error)
        print(f"CI gate green on exact commit {args.commit}")
        return 0

    if args.command == "npm-decision":
        local = tarball_integrity(args.tarball)
        decision = npm_decision(local, args.registry_integrity or None)
        print(decision)
        if decision == "fail":
            return fail(
                f"{args.tarball.name} integrity {local} differs from the "
                f"registry copy {args.registry_integrity}; refusing to "
                "overwrite or skip a divergent published artifact"
            )
        return 0

    if args.command == "npm-wait":
        def report_retry(attempt: int, attempts: int, error: str) -> None:
            first_line = error.splitlines()[0] if error else "not readable yet"
            print(
                f"Waiting for {args.package} to propagate on npm "
                f"(attempt {attempt}/{attempts}): {first_line}",
                file=sys.stderr,
            )

        try:
            integrity = wait_for_npm_integrity(
                lambda: fetch_npm_integrity(args.package, args.registry),
                attempts=args.attempts,
                delay_seconds=args.delay_seconds,
                on_retry=report_retry,
            )
        except (TimeoutError, ValueError) as error:
            return fail(str(error))
        print(integrity)
        return 0

    if args.command == "manifest":
        manifest = build_manifest(args.directory, args.version, args.commit)
        if args.expected:
            expected = json.loads(args.expected.read_text(encoding="utf-8"))
            errors = verify_manifest(args.directory, {"artifacts": expected})
            if errors:
                for error in errors:
                    print(f"::error::Release gate: {error}", file=sys.stderr)
                return 1
            print(f"All {len(expected)} artifact hashes match the validated bytes")
        out = args.directory / "release-record.json"
        out.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        print(f"Wrote {out} with {len(manifest['artifacts'])} artifacts")
        return 0

    if args.command == "candidate-manifest":
        artifacts = candidate_artifacts(args.directory)
        if not artifacts:
            return fail(f"no candidate artifacts in {args.directory}")
        manifest = {"version": args.version, "commit": args.commit,
                    "artifacts": artifacts}
        args.output.write_text(json.dumps(manifest, indent=2) + "\n",
                               encoding="utf-8")
        print(json.dumps(manifest))
        return 0

    if args.command == "candidate-check":
        raw = args.manifest
        try:
            manifest = json.loads(
                Path(raw).read_text(encoding="utf-8")
                if Path(raw).is_file() else raw)
        except (OSError, json.JSONDecodeError) as error:
            return fail(f"candidate manifest is not valid JSON: {error}")
        if not isinstance(manifest, dict) or not isinstance(
                manifest.get("artifacts"), dict):
            return fail("candidate manifest has no artifacts map")
        actual = (bundle_artifacts(args.bundle) if args.bundle
                  else candidate_artifacts(args.directory))
        errors = candidate_errors(manifest, actual, args.version,
                                  args.commit, args.include)
        if errors:
            for error in errors:
                print(f"::error::Release gate: {error}", file=sys.stderr)
            return 1
        print("Publish set is byte-identical to the validated candidates")
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
