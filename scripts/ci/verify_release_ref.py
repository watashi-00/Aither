#!/usr/bin/env python3
"""Verify that a release run publishes exactly the intended tree.

Every publish path (release event, tag push, or manual dispatch) must
agree on three facts before anything is built for publication or
uploaded to a registry:

- the version being published equals the ``VERSION`` file at the
  checked-out commit (the single source of truth that
  ``scripts/sync-version.py`` propagates to every manifest),
- the commit being published equals the commit the workflow was
  dispatched or triggered on, and, for a manual publish dispatch,
  the full commit SHA the maintainer typed into the dispatch form,
- a darwin tag, when one is involved, names the same version and
  points at that same commit, so the CircleCI macOS binaries can
  never be mixed into a bundle built from a different tree.

A manual dispatch that does not publish is a dry run: it validates
the same facts for any version/commit the maintainer supplied, but
requires neither, and the caller must not publish anything.

Any divergence is a hard failure with both values named. Nothing in
this script publishes, tags, or writes outside ``$GITHUB_OUTPUT``.

Usage (from a checkout with tags fetched):

    python3 scripts/ci/verify_release_ref.py \
        --event workflow_dispatch \
        --ref refs/tags/v0.9.0 \
        --sha <github.sha> \
        --publish true \
        --release-version 0.9.0 \
        --release-commit <full sha> \
        --darwin-tag v0.9.0 \
        --require-darwin-tag
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

SEMVER = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
FULL_SHA = re.compile(r"[0-9a-f]{40}")
TAG = re.compile(r"(?:npm-)?v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))")


class ReleaseGuardError(ValueError):
    """A release fact diverged; the run must publish nothing."""


def _fail(message: str) -> None:
    raise ReleaseGuardError(message)


def tag_version(tag: str) -> str:
    match = TAG.fullmatch(tag)
    if match is None:
        _fail(
            f"release tag {tag!r} must use vMAJOR.MINOR.PATCH or "
            "npm-vMAJOR.MINOR.PATCH"
        )
    return match.group(1)


def verify(
    *,
    event: str,
    ref: str,
    sha: str,
    head: str,
    publish: bool,
    version_file: str,
    release_version: str = "",
    release_commit: str = "",
    darwin_tag: str = "",
    require_darwin_tag: bool = False,
    tag_commit: str | None = None,
    darwin_tag_commit: str | None = None,
) -> tuple[str, str, bool]:
    """Return (version, commit, effective_publish) or raise.

    ``sha`` is the commit the workflow run is attached to
    (``github.sha``); ``head`` is the checked-out commit. They differ
    only when a caller deliberately checks out another ref (pull
    request devkits), which never publishes a release.
    """
    version = version_file.strip()
    if SEMVER.fullmatch(version) is None:
        _fail(f"VERSION file does not contain MAJOR.MINOR.PATCH: {version!r}")
    sha = sha.strip().lower()
    head = head.strip().lower()
    if FULL_SHA.fullmatch(sha) is None:
        _fail(f"workflow commit is not a full SHA: {sha!r}")
    if FULL_SHA.fullmatch(head) is None:
        _fail(f"checked-out commit is not a full SHA: {head!r}")

    ref_tag = ref.removeprefix("refs/tags/") if ref.startswith("refs/tags/") else ""
    # A tag ref alone is not a publish: a manual dispatch on a tag
    # with publish unchecked is the dry run. Tag pushes that publish
    # pass publish=true; a release event always publishes.
    effective_publish = publish or event == "release"

    if release_version:
        if SEMVER.fullmatch(release_version) is None:
            _fail(
                f"release_version {release_version!r} must use "
                "MAJOR.MINOR.PATCH"
            )
        if release_version != version:
            _fail(
                f"release_version {release_version} does not match "
                f"VERSION {version} at commit {head}; refusing to "
                "publish a version the checked-out tree does not declare"
            )
    if release_commit:
        release_commit = release_commit.strip().lower()
        if FULL_SHA.fullmatch(release_commit) is None:
            _fail(
                f"release_commit {release_commit!r} must be the full "
                "40-character commit SHA to publish"
            )
        if release_commit != sha:
            _fail(
                f"release_commit {release_commit} does not match the "
                f"commit this run was dispatched on ({sha}); dispatch "
                "the workflow on the intended ref instead of publishing "
                "a different tree under that commit"
            )
        if release_commit != head:
            _fail(
                f"release_commit {release_commit} does not match the "
                f"checked-out commit ({head})"
            )

    if ref_tag:
        from_tag = tag_version(ref_tag)
        if from_tag != version:
            _fail(
                f"tag {ref_tag} names version {from_tag} but VERSION at "
                f"commit {head} is {version}; refusing to publish"
            )
        if tag_commit is not None and tag_commit.lower() != sha:
            _fail(
                f"tag {ref_tag} points at {tag_commit.lower()} but this "
                f"run is attached to {sha}; refusing to publish"
            )
        if head != sha:
            _fail(
                f"checked-out commit {head} does not match the tag "
                f"commit {sha} for {ref_tag}; refusing to publish"
            )
    elif effective_publish and head != sha:
        _fail(
            f"checked-out commit {head} does not match the commit this "
            f"run was dispatched on ({sha}); refusing to publish a "
            "different tree"
        )

    if event == "workflow_dispatch" and publish:
        if not release_version:
            _fail(
                "manual publish dispatch requires release_version; "
                "a dry run leaves publish_release unchecked instead"
            )
        if not release_commit:
            _fail(
                "manual publish dispatch requires release_commit (the "
                "full SHA to publish); a dry run leaves "
                "publish_release unchecked instead"
            )

    if darwin_tag:
        darwin_version = tag_version(darwin_tag)
        if darwin_version != version:
            _fail(
                f"darwin_tag {darwin_tag} names version {darwin_version} "
                f"but VERSION at commit {head} is {version}; refusing "
                "to bundle macOS binaries from another release"
            )
        if darwin_tag_commit is None:
            _fail(
                f"darwin_tag {darwin_tag} was not found in this "
                "checkout; fetch tags or dispatch on the release tag"
            )
        if darwin_tag_commit.lower() != sha:
            _fail(
                f"darwin_tag {darwin_tag} points at "
                f"{darwin_tag_commit.lower()} but this run is attached "
                f"to {sha}; dispatch on the release tag so the macOS "
                "binaries and the rest of the bundle come from the "
                "same commit"
            )
    elif require_darwin_tag and effective_publish:
        _fail(
            "publishing requires darwin_tag naming the release tag "
            "CircleCI built macOS for"
        )

    return version, sha, effective_publish


def _git(*args: str) -> str | None:
    completed = subprocess.run(
        ["git", *args], capture_output=True, text=True, check=False
    )
    if completed.returncode != 0:
        return None
    return completed.stdout.strip()


def _tag_commit(tag: str) -> str | None:
    return _git("rev-list", "-n", "1", f"refs/tags/{tag}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--event", required=True, help="github.event_name")
    parser.add_argument("--ref", required=True, help="github.ref")
    parser.add_argument("--sha", required=True, help="github.sha")
    parser.add_argument(
        "--publish",
        required=True,
        choices=("true", "false"),
        help="whether this run is allowed to publish",
    )
    parser.add_argument("--release-version", default="")
    parser.add_argument("--release-commit", default="")
    parser.add_argument("--darwin-tag", default="")
    parser.add_argument("--require-darwin-tag", action="store_true")
    parser.add_argument(
        "--head",
        default="",
        help="checked-out commit override, only when the caller "
        "resolved the tag commit itself (release-assets checks out "
        "the dispatch ref for this script and verifies the tag)",
    )
    parser.add_argument(
        "--version-file",
        type=Path,
        default=Path(__file__).resolve().parents[2] / "VERSION",
    )
    args = parser.parse_args(argv)

    head = args.head.strip() or _git("rev-parse", "HEAD")
    if head is None:
        print("::error::Release guard: not in a git checkout", file=sys.stderr)
        return 1
    ref_tag = (
        args.ref.removeprefix("refs/tags/")
        if args.ref.startswith("refs/tags/")
        else ""
    )
    try:
        version, commit, effective_publish = verify(
            event=args.event,
            ref=args.ref,
            sha=args.sha,
            head=head,
            publish=args.publish == "true",
            version_file=args.version_file.read_text(encoding="utf-8"),
            release_version=args.release_version.strip(),
            release_commit=args.release_commit.strip(),
            darwin_tag=args.darwin_tag.strip(),
            require_darwin_tag=args.require_darwin_tag,
            tag_commit=_tag_commit(ref_tag) if ref_tag else None,
            darwin_tag_commit=(
                _tag_commit(args.darwin_tag.strip())
                if args.darwin_tag.strip()
                else None
            ),
        )
    except ReleaseGuardError as error:
        print(f"::error::Release guard: {error}", file=sys.stderr)
        print(
            "::error::Release guard: nothing was published by this run.",
            file=sys.stderr,
        )
        return 1

    mode = "publish" if effective_publish else "dry run (nothing will be published)"
    print(f"Release guard ok: version={version} commit={commit} mode={mode}")
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"version={version}\n")
            handle.write(f"commit={commit}\n")
            handle.write(
                f"publish={'true' if effective_publish else 'false'}\n"
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
