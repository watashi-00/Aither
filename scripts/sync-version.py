#!/usr/bin/env python3
"""Propagate the release versions to every manifest and doc.

VERSION is the version this source tree is prepared for; npm and Maven
require the literal version inside published manifests, so the files
below carry a copy. PUBLISHED_VERSION is the latest version actually
served by the registries: dependency snippets a reader copies to
install from Maven Central or npm must name that version, never the
unpublished tree version. This script rewrites both kinds of copies
and CI runs it with --check to fail on drift. After a release is
published, set PUBLISHED_VERSION to it and rerun this script.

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
    # The quickstarts are what a stranger clones and runs, so they pin
    # the published version the registries actually serve, never the
    # unpublished tree version. After a release is published, setting
    # PUBLISHED_VERSION to it and rerunning this script moves the
    # quickstart pins to that release; the JavaScript lockfile then
    # needs one regeneration (npm install --package-lock-only in
    # examples/quickstart/javascript) so its resolved and integrity
    # entries match the new pin.
    "examples/quickstart/javascript/package.json": [
        (rf'("@aither-runtime/sdk-js": "[^"]*?)({SEMVER})(")', "published")
    ],
    "examples/quickstart/javascript/package-lock.json": [
        (rf'("@aither-runtime/sdk-js": "[^"]*?)({SEMVER})(")', "published"),
        (rf'("node_modules/@aither-runtime/sdk-js": \{{\s*"version": ")({SEMVER})(")',
         "published"),
    ],
    "examples/quickstart/java/pom.xml": [
        (rf"(<aither\.version>)({SEMVER})(</aither\.version>)", "published"),
        (rf"(<artifactId>aither-sdk</artifactId>\s*<version>)({SEMVER})(</version>)",
         "published"),
    ],
}

POM_FILES = [
    "sdks/aither-java/build/pom.xml",
    "sdks/aither-java/runtime/pom.xml",
    "sdks/aither-java/service-client/pom.xml",
    "sdks/aither-java/spring-ai/pom.xml",
    "sdks/aither-java/spring-boot-starter/pom.xml",
    "sdks/aither-java/maven-plugin/pom.xml",
]
for pom in POM_FILES:
    # Project version is the first <version> in each module POM.
    TARGETS[pom] = [rf"(<version>)({SEMVER})(</version>)"]

TARGETS["sdks/aither-java/maven-plugin/src/main/resources/META-INF/maven/plugin.xml"] = [
    rf"(<artifactId>aither-maven-plugin</artifactId>\s*<version>)({SEMVER})(</version>)",
    rf"(<artifactId>aither-sdk</artifactId>\s*<type>jar</type>\s*<version>)({SEMVER})(</version>)",
]

# Patterns anchored to the tree version: release preparation, upcoming
# API, and CI-built or locally installed pre-release artifacts.
TREE_DOC_PATTERNS = [
    rf"(Version )({SEMVER})( is prepared)",
    rf"(prepared for version `)({SEMVER})(`)",
    rf"(source tree is being prepared for version `)({SEMVER})(`)",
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
    rf"(The )({SEMVER})( release includes)",
    rf"(aither-maven-plugin</artifactId>\s*<version>)({SEMVER})(</version>)",
]
# Patterns anchored to the published version: install snippets and
# statements about the latest release the registries serve. Applied
# only to the guides whose snippets install from a registry; the
# extensions guide keeps tree-version snippets because the annotation
# processor it documents ships in the upcoming release.
PUBLISHED_DOC_PATTERNS = [
    rf"(Version `)({SEMVER})(` of the core SDK is the latest published)",
    rf"(latest published\s+release is `)({SEMVER})(`)",
    rf"(latest published\s+release on (?:Maven Central|npm) is\s*`)({SEMVER})(`)",
    rf"(<version>)({SEMVER})(</version>)",
    rf"(\| `aither-[a-z-]+` \| )({SEMVER})( \|)",
]
PUBLISHED_DOC_FILES = [
    "examples/quickstart/README.md",
    "sdks/aither-java/README.md",
    "sdks/aither-java/spring-ai/README.md",
    "sdks/aither-java/spring-boot-starter/README.md",
    "examples/quickstart/java/README.md",
    "examples/quickstart/javascript/README.md",
]
DOC_FILES = [
    "README.md",
    "docs/extensions.md",
    "sdks/aither-js/README.md",
    "sdks/aither-java/README.md",
    "docs/sdk-contract.md",
    "docs/devkits.md",
    "examples/quickstart/README.md",
    "examples/quickstart/java/README.md",
    "examples/quickstart/javascript/README.md",
    "sdks/aither-java/spring-ai/README.md",
    "sdks/aither-java/spring-boot-starter/README.md",
]
for doc in DOC_FILES:
    TARGETS[doc] = [(pattern, "tree") for pattern in TREE_DOC_PATTERNS]
    if doc in PUBLISHED_DOC_FILES:
        TARGETS[doc] += [
            (pattern, "published") for pattern in PUBLISHED_DOC_PATTERNS
        ]


def main() -> int:
    check = "--check" in sys.argv[1:]
    versions = {}
    for name, key in [("VERSION", "tree"), ("PUBLISHED_VERSION", "published")]:
        value = (ROOT / name).read_text(encoding="utf-8").strip()
        if not re.fullmatch(SEMVER, value):
            print(f"{name} does not contain a semver: {value!r}", file=sys.stderr)
            return 2
        versions[key] = value
    version = versions["tree"]

    drifted = []
    for relative, patterns in TARGETS.items():
        path = ROOT / relative
        if not path.is_file():
            print(f"missing version target: {relative}", file=sys.stderr)
            return 2
        text = path.read_text(encoding="utf-8")
        updated = text
        for entry in patterns:
            pattern, kind = entry if isinstance(entry, tuple) else (entry, "tree")
            updated = re.sub(
                pattern,
                lambda m, kind=kind: m.group(1) + versions[kind] + m.group(3),
                updated,
                count=1 if relative in POM_FILES else 0,
            )
        if updated != text:
            drifted.append(relative)
            if not check:
                path.write_text(updated, encoding="utf-8")

    if drifted and check:
        print(
            "version drift from VERSION "
            + version
            + " / PUBLISHED_VERSION "
            + versions["published"]
            + ":",
            file=sys.stderr,
        )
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
