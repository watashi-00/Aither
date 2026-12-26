#!/usr/bin/env python3
"""Content checksum manifest for release dependency caches.

Release builds restore dependency caches (the stock Lua build, the
vcpkg OpenSSL tree) under release-only cache keys, so a cache entry
written by a pull request or branch run is never the entry a release
restores. This script is the second half of that boundary: after a
release build produces the cached tree it records a SHA-256 manifest
inside the tree, and a later release run verifies the restored tree
against that manifest before using it. A missing manifest, a changed
file, a missing file, or an extra file all fail the verification, so
a corrupted or tampered cache entry stops the release instead of
feeding binaries into a job that holds registry secrets.

Usage:
    python3 scripts/ci/cache_manifest.py write <root>
    python3 scripts/ci/cache_manifest.py verify <root>
"""

import hashlib
import os
import sys
from pathlib import Path

MANIFEST_NAME = ".aither-cache-manifest.sha256"


def tree_entries(root):
    """Map every file under root to its SHA-256, manifest excluded.

    Symlinks are recorded by their target path instead of being
    followed, so a link swapped for a different target is a content
    change. Anything that is neither a regular file nor a symlink
    fails, because a dependency cache has no business carrying it.
    """
    entries = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(dirnames + filenames):
            path = Path(dirpath) / name
            relative = path.relative_to(root).as_posix()
            if relative == MANIFEST_NAME:
                continue
            if path.is_symlink():
                target = os.readlink(path)
                digest = hashlib.sha256(
                    ("symlink:" + target).encode("utf-8")
                ).hexdigest()
                entries[relative] = digest
            elif path.is_file():
                digest = hashlib.sha256()
                with path.open("rb") as handle:
                    for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                        digest.update(chunk)
                entries[relative] = digest.hexdigest()
            elif path.is_dir():
                continue
            else:
                raise ValueError(f"unsupported cache entry: {relative}")
    return entries


def write_manifest(root):
    entries = tree_entries(root)
    if not entries:
        raise ValueError(f"refusing to manifest an empty cache tree: {root}")
    lines = [f"{digest}  {name}" for name, digest in sorted(entries.items())]
    manifest = root / MANIFEST_NAME
    manifest.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return len(entries)


def verify_manifest(root):
    manifest = root / MANIFEST_NAME
    if not manifest.is_file():
        raise ValueError(
            f"cache tree {root} has no {MANIFEST_NAME}; "
            "refusing to reuse an unverified release cache"
        )
    expected = {}
    for line in manifest.read_text(encoding="utf-8").splitlines():
        digest, separator, name = line.partition("  ")
        if not separator or len(digest) != 64 or not name:
            raise ValueError(f"malformed manifest line in {manifest}: {line!r}")
        if name in expected:
            raise ValueError(f"duplicate manifest entry in {manifest}: {name}")
        expected[name] = digest
    actual = tree_entries(root)
    problems = []
    for name in sorted(set(expected) | set(actual)):
        if name not in actual:
            problems.append(f"missing {name}")
        elif name not in expected:
            problems.append(f"unexpected {name}")
        elif expected[name] != actual[name]:
            problems.append(f"changed {name}")
    if problems:
        raise ValueError(
            f"cache tree {root} does not match its content manifest: "
            + ", ".join(problems)
        )
    return len(actual)


def main(argv):
    if len(argv) != 3 or argv[1] not in ("write", "verify"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    root = Path(argv[2])
    if not root.is_dir():
        print(f"cache tree is not a directory: {root}", file=sys.stderr)
        return 1
    try:
        if argv[1] == "write":
            count = write_manifest(root)
            print(f"wrote content manifest for {count} files under {root}")
        else:
            count = verify_manifest(root)
            print(f"verified content manifest for {count} files under {root}")
    except (OSError, ValueError) as error:
        print(str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
