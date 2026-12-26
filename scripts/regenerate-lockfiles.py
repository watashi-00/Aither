#!/usr/bin/env python3
"""Regenerate every committed npm lockfile after a publish.

Run this once the VERSION packages exist on npm. The post-publish
workflow (.github/workflows/lockfiles-post-publish.yml) runs it
automatically after a successful npm publish and opens the
regeneration pull request; running it by hand is the fallback.

It first verifies that every internal @aither-runtime package at
VERSION is visible on the registry, retrying while the registry
propagates, and changes nothing when a package is still missing, so
a premature run cannot leave half-regenerated lockfiles behind. It
then refreshes the lockfile of each JavaScript project, clears the
declared pending mismatches in scripts/lockfile-pending.json and
verifies the result with scripts/check-lockfiles.py --strict, so a
lockfile that still resolves an old internal package fails here
instead of shipping. The JavaScript quickstart pins the published
release, so its lockfile only moves when the follow-up that bumps
PUBLISHED_VERSION reruns scripts/sync-version.py and regenerates it.

Usage:
    python3 scripts/regenerate-lockfiles.py --dry-run  # print the plan
    python3 scripts/regenerate-lockfiles.py            # do it
"""

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJECTS = [
    "sdks/aither-js",
    "examples/quickstart/javascript",
    "examples/quickstart/web",
]
PENDING_FILE = "scripts/lockfile-pending.json"
INTERNAL_SCOPE = "@aither-runtime/"


def plan():
    commands = []
    for project in PROJECTS:
        commands.append(
            ["npm", "install", "--package-lock-only", "--ignore-scripts",
             "--prefix", project]
        )
    return commands


def internal_packages(root):
    """Internal packages the lockfiles must resolve at VERSION.

    Derived from the manifests, never listed by hand: the SDK package
    itself, its platform optional dependencies and every internal
    dependency of the quickstarts.
    """
    names = set()
    for project in PROJECTS:
        manifest = json.loads(
            (root / project / "package.json").read_text(encoding="utf-8")
        )
        if manifest.get("name", "").startswith(INTERNAL_SCOPE):
            names.add(manifest["name"])
        for field in ("dependencies", "optionalDependencies"):
            for name in manifest.get(field, {}):
                if name.startswith(INTERNAL_SCOPE):
                    names.add(name)
    return sorted(names)


def missing_on_registry(root, version, runner):
    """Internal packages not yet visible on npm at VERSION."""
    missing = []
    for name in internal_packages(root):
        result = runner(
            ["npm", "view", f"{name}@{version}", "version"],
            cwd=root, capture_output=True, text=True,
        )
        if result.returncode != 0 or result.stdout.strip() != version:
            missing.append(name)
    return missing


def wait_for_registry(root, version, attempts, delay, runner, sleep):
    missing = missing_on_registry(root, version, runner)
    attempt = 1
    while missing and attempt < attempts:
        print(
            f"waiting for npm registry propagation "
            f"({attempt}/{attempts}): missing "
            + ", ".join(f"{name}@{version}" for name in missing)
        )
        sleep(delay)
        attempt += 1
        missing = missing_on_registry(root, version, runner)
    return missing


def main(argv=None, root=ROOT, runner=subprocess.run, sleep=time.sleep):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--dry-run", action="store_true",
        help="print the plan and registry state, change nothing",
    )
    parser.add_argument(
        "--registry-attempts", type=int, default=12,
        help="registry visibility checks before giving up (default 12)",
    )
    parser.add_argument(
        "--registry-delay", type=int, default=10,
        help="seconds between registry checks (default 10)",
    )
    args = parser.parse_args(argv)

    version = (root / "VERSION").read_text(encoding="utf-8").strip()
    pending = json.loads(
        (root / PENDING_FILE).read_text(encoding="utf-8")
    ).get("pending", [])
    print(f"VERSION is {version}; {len(pending)} declared pending "
          f"lockfile mismatch(es)")

    if args.dry_run:
        missing = missing_on_registry(root, version, runner)
        for name in internal_packages(root):
            state = "missing" if name in missing else "present"
            print(f"registry: {name}@{version} {state}")
        for command in plan():
            print("+", " ".join(command))
        print(f"+ clear pending declarations in {PENDING_FILE}")
        print("+", sys.executable, "scripts/check-lockfiles.py --strict")
        print("dry run: nothing was changed")
        return 0

    missing = wait_for_registry(
        root, version, args.registry_attempts, args.registry_delay,
        runner, sleep,
    )
    if missing:
        print(
            "internal packages are not on npm yet, nothing was "
            "changed: "
            + ", ".join(f"{name}@{version}" for name in missing),
            file=sys.stderr,
        )
        print(
            "publish first, then rerun; the post-publish workflow "
            "does this automatically after a successful publish",
            file=sys.stderr,
        )
        return 1

    for command in plan():
        print("+", " ".join(command))
        runner(command, cwd=root, check=True)
    print(f"+ clear pending declarations in {PENDING_FILE}")
    pending_path = root / PENDING_FILE
    data = json.loads(pending_path.read_text(encoding="utf-8"))
    data["pending"] = []
    pending_path.write_text(
        json.dumps(data, indent=2) + "\n", encoding="utf-8"
    )
    check = [sys.executable, "scripts/check-lockfiles.py", "--strict"]
    print("+", " ".join(check))
    return runner(check, cwd=root).returncode


if __name__ == "__main__":
    raise SystemExit(main())
