#!/usr/bin/env python3
"""Apply the pull request devkit retention policy to GitHub Packages.

Policy (docs/devkits.md):

- keep the newest build per devkit for an open pull request;
- delete a superseded build 7 days after a newer build of the same
  devkit and pull request exists;
- delete the last build of a closed or merged pull request 14 days
  after it was published;
- never treat a release version as a pull request devkit.

The default mode is a dry run that only lists candidates. Deletion
needs --delete and a token that can delete package versions: the
workflow GITHUB_TOKEN with packages: write when the repository has
the admin role on the packages (granted by default to the repository
whose workflow published them), or a classic personal access token
with delete:packages provided through GH_TOKEN.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

OWNER = "watashi-00"
REPOSITORY = "Aither"
API_BASE = "https://api.github.com"

CATALOG = [
    ("js-linux-x64", "npm", "@watashi-00/aither-devkit-js-linux-x64"),
    ("js-linux-arm64", "npm", "@watashi-00/aither-devkit-js-linux-arm64"),
    ("js-win32-x64", "npm", "@watashi-00/aither-devkit-js-win32-x64"),
    ("js-darwin-arm64", "npm", "@watashi-00/aither-devkit-js-darwin-arm64"),
    ("java", "maven", "io.github.watashi-00:aither-devkit-java"),
]

VERSION_RE = re.compile(
    r"^([0-9]+\.[0-9]+\.[0-9]+)-pr\.([0-9]+)\.([0-9a-fA-F]{7,40})$")
SUPERSEDED_AFTER = timedelta(days=7)
CLOSED_AFTER = timedelta(days=14)


def fail(message: str) -> "SystemExit":
    print(f"retention: {message}", file=sys.stderr)
    return SystemExit(1)


def parse_version(version: str) -> tuple[str, int, str] | None:
    match = VERSION_RE.match(version.strip())
    if match is None:
        return None
    return match.group(1), int(match.group(2)), match.group(3).lower()


def plan(entries: list[dict], now: datetime) -> list[dict]:
    """Return deletion candidates for a devkit version listing.

    Each entry carries id, package_type, package_name, version_id,
    version, pr_number, pr_state ("open", "closed", "merged" or
    "unknown") and published_at (datetime). Entries whose pull
    request state is unknown are kept: retention never deletes on
    missing evidence.
    """
    groups: dict[tuple[str, int], list[dict]] = {}
    for entry in entries:
        groups.setdefault((entry["id"], entry["pr_number"]), []).append(entry)

    candidates = []
    for group in groups.values():
        ordered = sorted(group, key=lambda entry: entry["published_at"],
                         reverse=True)
        newest = ordered[0]
        for index, entry in enumerate(ordered[1:], start=1):
            if entry["pr_state"] == "unknown":
                continue
            # The 7 day clock starts when the newer build exists,
            # not when the superseded build was published. The entry
            # directly above this one in newest-first order is the
            # earliest build that superseded it, including a build
            # published at the same instant.
            newer = ordered[index - 1]
            if now >= newer["published_at"] + SUPERSEDED_AFTER:
                candidates.append({
                    **entry,
                    "reason": "superseded by a newer build of the same "
                              "pull request more than 7 days ago",
                })
        if newest["pr_state"] in ("closed", "merged") and \
                now >= newest["published_at"] + CLOSED_AFTER:
            candidates.append({
                **newest,
                "reason": "pull request is closed or merged and its "
                          "last build is more than 14 days old",
            })
    candidates.sort(key=lambda entry: (entry["pr_number"], entry["id"],
                                       entry["published_at"]))
    return candidates


class GitHub:
    def __init__(self, token: str, api_base: str = API_BASE,
                 owner: str = OWNER, repository: str = REPOSITORY):
        self.token = token
        self.api_base = api_base.rstrip("/")
        self.owner = owner
        self.repository = repository

    def request(self, method: str, path: str) -> tuple[int, object]:
        headers = {
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "aither-devkit-retention",
        }
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        request = urllib.request.Request(
            f"{self.api_base}{path}", method=method, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                body = response.read()
                return response.status, json.loads(body) if body else None
        except urllib.error.HTTPError as error:
            body = error.read()
            try:
                payload = json.loads(body) if body else {}
            except json.JSONDecodeError:
                payload = {}
            return error.code, payload

    def get_paginated(self, path: str) -> list | None:
        """Return every page, or None when the endpoint is a 404."""
        separator = "&" if "?" in path else "?"
        results: list = []
        page = 1
        while True:
            status, payload = self.request(
                "GET", f"{path}{separator}per_page=100&page={page}")
            if status == 404:
                return None
            if status != 200 or not isinstance(payload, list):
                raise fail(f"GitHub returned HTTP {status} for {path}: "
                           f"{payload}")
            results.extend(payload)
            if len(payload) < 100:
                return results
            page += 1

    def pull_request_states(self, numbers: set[int]) -> dict[int, str]:
        states: dict[int, str] = {}
        pulls = self.get_paginated(
            f"/repos/{self.owner}/{self.repository}/pulls?state=all") or []
        for pull in pulls:
            state = pull.get("state", "unknown")
            if pull.get("merged_at"):
                state = "merged"
            states[pull["number"]] = state
        for number in sorted(numbers - states.keys()):
            status, payload = self.request(
                "GET", f"/repos/{self.owner}/{self.repository}"
                       f"/pulls/{number}")
            if status == 200 and isinstance(payload, dict):
                state = payload.get("state", "unknown")
                if payload.get("merged_at"):
                    state = "merged"
                states[number] = state
            else:
                states[number] = "unknown"
        return states

    def entries(self) -> list[dict]:
        # List versions per catalog package directly. Listing every
        # package of the user needs a classic token with
        # read:packages, while the workflow GITHUB_TOKEN can read and
        # delete versions of packages this repository administers.
        entries = []
        for devkit_id, package_type, package_name in CATALOG:
            # The Maven registry names packages from group and
            # artifact; accept both separators GitHub has used and
            # keep the name that answered for the delete endpoint.
            candidates = [package_name]
            if package_type == "maven":
                candidates.append(package_name.replace(":", "."))
            listed_name = None
            versions = None
            for candidate in candidates:
                quoted = urllib.parse.quote(candidate, safe="")
                versions = self.get_paginated(
                    f"/users/{self.owner}/packages/{package_type}/"
                    f"{quoted}/versions")
                if versions is not None:
                    listed_name = candidate
                    break
            if versions is None or listed_name is None:
                print(f"retention: devkit {devkit_id} is not published "
                      "to GitHub Packages yet", file=sys.stderr)
                continue
            for version in versions:
                parsed = parse_version(version.get("name", ""))
                if parsed is None:
                    continue
                _, pr_number, _ = parsed
                published = version.get("created_at") or \
                    version.get("updated_at")
                entries.append({
                    "id": devkit_id,
                    "package_type": package_type,
                    "package_name": listed_name,
                    "version_id": version["id"],
                    "version": version["name"],
                    "pr_number": pr_number,
                    "pr_state": "unknown",
                    "published_at": parse_time(published),
                })
        states = self.pull_request_states(
            {entry["pr_number"] for entry in entries})
        for entry in entries:
            entry["pr_state"] = states.get(entry["pr_number"], "unknown")
        return entries

    def delete(self, entry: dict) -> None:
        quoted = urllib.parse.quote(entry["package_name"], safe="")
        path = (f"/users/{self.owner}/packages/{entry['package_type']}/"
                f"{quoted}/versions/{entry['version_id']}")
        status, payload = self.request("DELETE", path)
        if status not in (200, 204):
            raise fail(f"GitHub returned HTTP {status} deleting "
                       f"{entry['id']} {entry['version']}: {payload}. "
                       "Deletion needs the repository admin role on "
                       "the package for GITHUB_TOKEN, or a classic "
                       "token with delete:packages in GH_TOKEN.")


def parse_time(value: str) -> datetime:
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--delete", action="store_true",
                        help="delete candidates instead of the default "
                             "dry run")
    parser.add_argument("--owner", default=OWNER)
    parser.add_argument("--repository", default=REPOSITORY)
    parser.add_argument("--api-base", default=API_BASE)
    parser.add_argument("--summary-file", type=Path,
                        help="append a Markdown summary to this file")
    args = parser.parse_args()

    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    if not token:
        raise fail("GH_TOKEN or GITHUB_TOKEN is required to list "
                   "GitHub Packages versions")
    github = GitHub(token, args.api_base, args.owner, args.repository)
    entries = github.entries()
    candidates = plan(entries, datetime.now(timezone.utc))

    mode = "delete" if args.delete else "dry-run"
    lines = [
        f"Devkit retention ({mode}): {len(entries)} published "
        f"version(s), {len(candidates)} candidate(s).",
    ]
    for candidate in candidates:
        lines.append(
            f"- {candidate['id']} {candidate['version']} "
            f"(PR #{candidate['pr_number']}, {candidate['pr_state']}, "
            f"published {candidate['published_at'].isoformat()}): "
            f"{candidate['reason']}")
    if not candidates:
        lines.append("No devkit versions match the retention policy.")
    for line in lines:
        print(line)
    if args.summary_file is not None:
        with args.summary_file.open("a", encoding="utf-8") as handle:
            handle.write("## Devkit retention\n\n")
            handle.write("\n".join(lines) + "\n")

    if args.delete:
        for candidate in candidates:
            github.delete(candidate)
            print(f"Deleted {candidate['id']} {candidate['version']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
