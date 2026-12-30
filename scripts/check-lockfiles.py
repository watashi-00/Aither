#!/usr/bin/env python3
"""Fail when a committed npm lockfile can install something else.

Manifests, lockfile root entries, resolved tarball URLs and integrity
hashes must agree. Internal @aither-runtime packages must resolve to
the VERSION file, except in the JavaScript quickstart, which pins the
published release a stranger can install and must resolve to
PUBLISHED_VERSION. The one legitimate exception is the window between
a version bump and npm publish, when the new internal packages do not
exist on the registry yet. That window is declared entry by entry in
scripts/lockfile-pending.json: every declared mismatch is printed as
a warning, every undeclared mismatch fails, and a stale declaration
fails too, so the exception cannot silently outlive the publish.
After publishing, the lockfiles-post-publish workflow runs
scripts/regenerate-lockfiles.py, which refreshes the lockfiles,
clears the declarations and re-runs this check in --strict mode,
where no declaration is allowed, then opens the regeneration pull
request.

Usage:
    python3 scripts/check-lockfiles.py           # allow declared pending
    python3 scripts/check-lockfiles.py --strict  # allow nothing pending
"""

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJECTS = [
    "sdks/aither-js",
    "examples/quickstart/javascript",
    "examples/quickstart/web",
]
PENDING_FILE = "scripts/lockfile-pending.json"
# Projects whose internal packages track the published release instead
# of the tree version: the quickstart is cloned and run as is, so it
# pins what the registry serves (see scripts/sync-version.py).
PUBLISHED_PROJECTS = {"examples/quickstart/javascript"}
DEPENDENCY_FIELDS = (
    "dependencies",
    "devDependencies",
    "optionalDependencies",
    "peerDependencies",
)
TARBALL_VERSION = re.compile(r"-(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)\.tgz$")


def load_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def package_name(lock_path):
    return lock_path.rsplit("node_modules/", 1)[-1]


def collect_issues(root):
    """Return {key: description} for every lockfile inconsistency."""
    version = (root / "VERSION").read_text(encoding="utf-8").strip()
    published = (root / "PUBLISHED_VERSION").read_text(
        encoding="utf-8").strip()
    issues = {}
    for project in PROJECTS:
        expected = published if project in PUBLISHED_PROJECTS else version
        expected_name = (
            "PUBLISHED_VERSION" if project in PUBLISHED_PROJECTS
            else "VERSION"
        )
        manifest = load_json(root / project / "package.json")
        lock = load_json(root / project / "package-lock.json")
        lock_root = lock.get("packages", {}).get("", {})
        for field in ("name", "version"):
            if lock.get(field) != manifest.get(field):
                key = f"{project}:lockfile:{field}"
                issues[key] = (
                    f"{project} lockfile {field} is {lock.get(field)!r}, "
                    f"manifest says {manifest.get(field)!r}"
                )
            if lock_root.get(field) != manifest.get(field):
                key = f"{project}:root:{field}"
                issues[key] = (
                    f"{project} lockfile root {field} is "
                    f"{lock_root.get(field)!r}, manifest says "
                    f"{manifest.get(field)!r}"
                )
        for field in DEPENDENCY_FIELDS:
            if manifest.get(field, {}) != lock_root.get(field, {}):
                key = f"{project}:root:{field}"
                issues[key] = (
                    f"{project} lockfile root {field} disagrees with "
                    f"the manifest"
                )
        for lock_path, entry in lock.get("packages", {}).items():
            if not lock_path:
                continue
            name = package_name(lock_path)
            resolved = entry.get("resolved", "")
            entry_version = entry.get("version")
            if resolved:
                match = TARBALL_VERSION.search(resolved)
                if match and match.group(1) != entry_version:
                    key = f"{project}:{lock_path}:resolved-version"
                    issues[key] = (
                        f"{project} {name} lockfile version is "
                        f"{entry_version} but resolved tarball is "
                        f"{match.group(1)} ({resolved})"
                    )
                if not entry.get("integrity"):
                    key = f"{project}:{lock_path}:integrity"
                    issues[key] = (
                        f"{project} {name}@{entry_version} has a "
                        f"resolved tarball without an integrity hash"
                    )
            if name.startswith("@aither-runtime/"):
                if entry_version != expected:
                    key = f"{project}:{lock_path}:internal-version"
                    issues[key] = (
                        f"{project} {name} resolves to "
                        f"{entry_version}, {expected_name} is {expected}"
                    )
    return issues


def main(argv=None, root=ROOT):
    argv = sys.argv[1:] if argv is None else argv
    strict = "--strict" in argv
    issues = collect_issues(root)
    pending_path = root / PENDING_FILE
    pending = {}
    if pending_path.is_file():
        for entry in load_json(pending_path).get("pending", []):
            pending[entry["key"]] = entry.get("reason", "")

    failures = []
    for key, description in sorted(issues.items()):
        if not strict and key in pending:
            print(f"warning: declared pending lockfile mismatch: {description}")
            print(f"         reason: {pending[key]}")
        else:
            failures.append(description)
    for key in sorted(pending):
        if key not in issues:
            failures.append(
                f"stale pending declaration {key}: the mismatch is "
                f"gone, remove it from {PENDING_FILE}"
            )
        elif strict:
            failures.append(
                f"pending declaration {key} is not allowed in "
                f"--strict mode; regenerate the lockfiles"
            )

    if failures:
        print("lockfile check failed:", file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        print(
            "after npm publish the lockfiles-post-publish workflow "
            "regenerates them; manual fallback: "
            "python3 scripts/regenerate-lockfiles.py",
            file=sys.stderr,
        )
        return 1
    if issues:
        print(
            f"lockfiles consistent except {len(issues)} declared "
            f"pending mismatch(es) awaiting npm publish"
        )
    else:
        print(
            "lockfiles consistent with manifests, VERSION and "
            "PUBLISHED_VERSION"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
