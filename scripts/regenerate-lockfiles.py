#!/usr/bin/env python3
"""Regenerate every committed npm lockfile after a publish.

Run this once the VERSION packages exist on npm. It refreshes the
lockfile of each JavaScript project, clears the declared pending
mismatches in scripts/lockfile-pending.json and verifies the result
with scripts/check-lockfiles.py --strict, so a lockfile that still
resolves an old internal package fails here instead of shipping.

Usage:
    python3 scripts/regenerate-lockfiles.py --dry-run  # print the plan
    python3 scripts/regenerate-lockfiles.py            # do it
"""

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJECTS = [
    "sdks/aither-js",
    "examples/quickstart/javascript",
    "examples/quickstart/web",
]
PENDING_FILE = ROOT / "scripts" / "lockfile-pending.json"


def plan():
    commands = []
    for project in PROJECTS:
        commands.append(
            ["npm", "install", "--package-lock-only", "--ignore-scripts",
             "--prefix", project]
        )
    return commands


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    dry_run = "--dry-run" in argv
    for command in plan():
        print("+", " ".join(command))
        if not dry_run:
            subprocess.run(command, cwd=ROOT, check=True)
    print(f"+ clear pending declarations in {PENDING_FILE.relative_to(ROOT)}")
    if not dry_run:
        data = json.loads(PENDING_FILE.read_text(encoding="utf-8"))
        data["pending"] = []
        PENDING_FILE.write_text(
            json.dumps(data, indent=2) + "\n", encoding="utf-8"
        )
    check = [sys.executable, "scripts/check-lockfiles.py", "--strict"]
    print("+", " ".join(check))
    if dry_run:
        print("dry run: nothing was changed")
        return 0
    return subprocess.run(check, cwd=ROOT).returncode


if __name__ == "__main__":
    raise SystemExit(main())
