#!/usr/bin/env python3
"""Propagate the release version from ./VERSION to every manifest and doc.

VERSION is the single source of truth. npm and Maven require the literal
version inside published manifests, so the files below carry a copy; this
script rewrites those copies and CI runs it with --check to fail on drift.

Usage:
    python3 scripts/sync-version.py           # rewrite files in place
    python3 scripts/sync-version.py --check   # exit 1 if anything drifted
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SEMVER = r"\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?"

# Each entry: file -> patterns whose single capture group is the version.
# Patterns are anchored to release-version contexts so historical version
# mentions (for example "published 0.3.0") are left alone.
TARGETS = {
    "devkit.json": [
        rf'("bundleVersion": ")({SEMVER})(")',
        # Devkit pins must track the release or the helper scripts keep
        # downloading stale artifacts (issue #205). The R2 object keys
        # under "r2" are historical uploads and intentionally not synced.
        rf'("@aither-runtime/sdk-js-(?:linux-x64|linux-arm64|win32-x64|darwin-arm64)@)({SEMVER})(")',
        rf'("maven": "io\.github\.watashi-00:aither-sdk:)({SEMVER})(")',
    ],
    "scripts/devkit-java.sh": [
        # Hardcoded fallback coordinate used when node is unavailable.
        rf"(io\.github\.watashi-00:aither-sdk:)({SEMVER})(')",
    ],
    "sdks/aither-js/package.json": [
        rf'("version": ")({SEMVER})(")',
        rf'("@aither-runtime/sdk-js-(?:linux-x64|linux-arm64|win32-x64|darwin-arm64)": ")({SEMVER})(")',
    ],
    "sdks/aither-js/platforms/linux-x64/package.json": [
        rf'("version": ")({SEMVER})(")'
    ],
    "sdks/aither-js/platforms/win32-x64/package.json": [
        rf'("version": ")({SEMVER})(")'
    ],
    "sdks/aither-js/platforms/linux-arm64/package.json": [
        rf'("version": ")({SEMVER})(")'
    ],
    "sdks/aither-js/platforms/darwin-arm64/package.json": [
        rf'("version": ")({SEMVER})(")'
    ],
    "sdks/aither-js/package-lock.json": [
        rf'("name": "@aither-runtime/sdk-js",\s*"version": ")({SEMVER})(")',
        rf'("": \{{\s*"name": "@aither-runtime/sdk-js",\s*"version": ")({SEMVER})(")',
        # Platform optionalDependencies must track VERSION or npm ci
        # rejects the lockfile. The resolved/integrity entries for the
        # platform packages can only refresh after npm publish, so the
        # lockfile needs one regeneration commit after each release.
        rf'("@aither-runtime/sdk-js-(?:linux-x64|linux-arm64|win32-x64|darwin-arm64)": ")({SEMVER})(")',
    ],
    "examples/quickstart/javascript/package.json": [
        rf'("@aither-runtime/sdk-js": "[^"]*?)({SEMVER})(")'
    ],
    "examples/quickstart/javascript/package-lock.json": [
        rf'("@aither-runtime/sdk-js": "[^"]*?)({SEMVER})(")',
        rf'("node_modules/@aither-runtime/sdk-js": \{{\s*"version": ")({SEMVER})(")',
    ],
    "examples/quickstart/java/pom.xml": [
        rf"(<aither\.version>)({SEMVER})(</aither\.version>)",
        rf"(<artifactId>aither-sdk</artifactId>\s*<version>)({SEMVER})(</version>)",
    ],
}

POM_FILES = [
    "sdks/aither-java/build/pom.xml",
    "sdks/aither-java/runtime/pom.xml",
    "sdks/aither-java/service-client/pom.xml",
    "sdks/aither-java/spring-ai/pom.xml",
    "sdks/aither-java/spring-boot-starter/pom.xml",
]
for pom in POM_FILES:
    # Project version is the first <version> in each module POM.
    TARGETS[pom] = [rf"(<version>)({SEMVER})(</version>)"]

DOC_PATTERNS = [
    rf"(Version )({SEMVER})( is prepared)",
    rf"(prepared for version `)({SEMVER})(`)",
    rf"(source tree is being prepared for version `)({SEMVER})(`)",
    rf"(@aither-runtime/sdk-js@)({SEMVER})()",
    rf"(aither-sdk:)({SEMVER})()",
    rf"(aither/)({SEMVER})(/)",
    rf"((?:^|[\s\"'=])aither-[a-z-]+-)({SEMVER})(\.jar)",
    rf"((?:^|[\s\"'=])aither-[a-z-]+-)({SEMVER})(\.pom)",
    rf"(aither-runtime-sdk-js-)({SEMVER})(\.tgz)",
    rf"(\$\{{artifact\}}-)({SEMVER})(\.jar)",
    rf"(\$\{{artifact\}}-)({SEMVER})(\.pom)",
    rf"(JARs at version `)({SEMVER})(`)",
    rf"(upcoming )({SEMVER})( builder)",
    rf"(Java )({SEMVER})( artifacts)",
    rf"(<version>)({SEMVER})(</version>)",
    rf"(Version `)({SEMVER})(` of the core SDK is published)",
    rf"(The )({SEMVER})( release includes)",
    rf"(\| `aither-[a-z-]+` \| )({SEMVER})( \|)",
]
DOC_FILES = [
    "README.md",
    "sdks/aither-js/README.md",
    "sdks/aither-java/README.md",
    "docs/sdk-contract.md",
    "docs/packages-r2.md",
    "examples/quickstart/README.md",
    "examples/quickstart/java/README.md",
    "examples/quickstart/javascript/README.md",
    "sdks/aither-java/spring-ai/README.md",
    "sdks/aither-java/spring-boot-starter/README.md",
]
for doc in DOC_FILES:
    TARGETS[doc] = DOC_PATTERNS


def main() -> int:
    check = "--check" in sys.argv[1:]
    version = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
    if not re.fullmatch(SEMVER, version):
        print(f"VERSION does not contain a semver: {version!r}", file=sys.stderr)
        return 2

    drifted = []
    for relative, patterns in TARGETS.items():
        path = ROOT / relative
        if not path.is_file():
            print(f"missing version target: {relative}", file=sys.stderr)
            return 2
        text = path.read_text(encoding="utf-8")
        updated = text
        for pattern in patterns:
            updated = re.sub(
                pattern,
                lambda m: m.group(1) + version + m.group(3),
                updated,
                count=1 if relative in POM_FILES else 0,
            )
        if updated != text:
            drifted.append(relative)
            if not check:
                path.write_text(updated, encoding="utf-8")

    if drifted and check:
        print("version drift from VERSION " + version + ":", file=sys.stderr)
        for relative in drifted:
            print("  " + relative, file=sys.stderr)
        print("run: python3 scripts/sync-version.py", file=sys.stderr)
        return 1
    if drifted:
        print(f"synced {len(drifted)} file(s) to {version}")
    else:
        print(f"all version references already at {version}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
