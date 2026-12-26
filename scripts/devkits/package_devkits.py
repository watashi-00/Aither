#!/usr/bin/env python3
"""Package pull request devkits for GitHub Packages.

The catalog and artifact contract are documented in docs/devkits.md.
JavaScript devkits are the platform native bundles from
sdks/aither-js/platforms/<platform>, renamed to
@watashi-00/aither-devkit-js-<platform> with embedded aitherDevkit
metadata in package.json. The Java devkit is the aither-sdk jar from
the Java bundle build, renamed to
io.github.watashi-00:aither-devkit-java with aither-devkit.json at the
jar root, a generated POM, and a .sha256 sidecar.

Every devkit of one pull request build shares one version:
<base-version>-pr.<pull-request>.<first 12 chars of the head commit>.

Packaging verifies its own output against the contract before
returning, so a broken artifact fails here instead of at download
time in the CLI. Use --verify-dir to re-verify a packaged directory.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tarfile
import zipfile
from pathlib import Path

OWNER = "watashi-00"
REPOSITORY = "Aither"
NPM_REGISTRY = "https://npm.pkg.github.com"
MAVEN_GROUP = "io.github.watashi-00"
MAVEN_ARTIFACT = "aither-devkit-java"

# Required prebuild files per JavaScript platform. Keep in sync with
# sdks/aither-js/scripts/prepare-package.js, which validates the same
# layout before a release pack.
JS_PLATFORM_FILES = {
    "linux-x64": [
        "aither_napi.node",
        "libaither_shim.so",
        "liblua5.5.so.0",
        "libssl.so.3",
        "libcrypto.so.3",
        "lua/aither/transport/_native.so",
        "lua/aither/fs/_native.so",
        "OPENSSL-LICENSE.txt",
    ],
    "linux-arm64": [
        "aither_napi.node",
        "libaither_shim.so",
        "liblua5.5.so.0",
        "libssl.so.3",
        "libcrypto.so.3",
        "lua/aither/transport/_native.so",
        "lua/aither/fs/_native.so",
        "OPENSSL-LICENSE.txt",
    ],
    "win32-x64": [
        "aither_napi.node",
        "aither_shim.dll",
        "lua55.dll",
        "lua/aither/transport/_native.dll",
        "lua/aither/fs/_native.dll",
        "OPENSSL-LICENSE.txt",
    ],
    "darwin-arm64": [
        "aither_napi.node",
        "libaither_shim.dylib",
        "liblua5.5.dylib",
        "libssl.3.dylib",
        "libcrypto.3.dylib",
        "lua/aither/transport/_native.so",
        "lua/aither/fs/_native.so",
        "OPENSSL-LICENSE.txt",
    ],
}

# Required native entries per Java platform directory inside the jar,
# under META-INF/aither/native/<platform>/. The macOS directory only
# exists in release builds; pull request builds have no darwin build
# (see docs/devkits.md), so it is optional here and its absence is
# reported in the manifest instead of failing the package.
JAVA_PLATFORM_FILES = {
    "windows-x86_64": [
        "aither_java.dll",
        "aither_shim.dll",
        "lua55.dll",
        "lua/aither/transport/_native.dll",
        "lua/aither/fs/_native.dll",
        "OPENSSL-LICENSE.txt",
    ],
    "linux-x86_64": [
        "libaither_java.so",
        "libaither_shim.so",
        "liblua5.5.so.0",
        "lua/aither/transport/_native.so",
        "lua/aither/fs/_native.so",
        "OPENSSL-LICENSE.txt",
    ],
    "linux-aarch64": [
        "libaither_java.so",
        "libaither_shim.so",
        "liblua5.5.so.0",
        "lua/aither/transport/_native.so",
        "lua/aither/fs/_native.so",
        "OPENSSL-LICENSE.txt",
    ],
    "macos-aarch64": [
        "libaither_java.dylib",
        "libaither_shim.dylib",
        "liblua5.5.dylib",
        "libssl.3.dylib",
        "libcrypto.3.dylib",
        "lua/aither/transport/_native.so",
        "lua/aither/fs/_native.so",
        "OPENSSL-LICENSE.txt",
    ],
}
JAVA_REQUIRED_PLATFORMS = ["windows-x86_64", "linux-x86_64", "linux-aarch64"]

BASE_VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
COMMIT_RE = re.compile(r"^[0-9a-fA-F]{12,40}$")


def fail(message: str) -> "SystemExit":
    print(f"package_devkits: {message}", file=sys.stderr)
    return SystemExit(1)


def devkit_version(base_version: str, pr_number: int, commit: str) -> str:
    if not BASE_VERSION_RE.match(base_version):
        raise fail(f"base version must be MAJOR.MINOR.PATCH, got {base_version!r}")
    if pr_number <= 0:
        raise fail(f"pull request number must be positive, got {pr_number}")
    if not COMMIT_RE.match(commit):
        raise fail(f"commit must be 12 to 40 hex characters, got {commit!r}")
    return f"{base_version}-pr.{pr_number}.{commit[:12].lower()}"


def metadata(devkit_id: str, kind: str, platform: str | None,
             base_version: str, pr_number: int, commit: str,
             author: str) -> dict:
    """Embedded metadata shape the CLI verifies after download."""
    result = {"id": devkit_id, "kind": kind}
    if platform:
        result["platform"] = platform
    result.update({
        "base_version": base_version,
        "pr_number": pr_number,
        "commit": commit.lower(),
        "author": author,
    })
    return result


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_js_platform_dir(platform: str, root: Path) -> None:
    if platform not in JS_PLATFORM_FILES:
        raise fail(f"unknown JavaScript platform: {platform}")
    if not (root / "package.json").is_file():
        raise fail(f"{root} has no package.json")
    prebuilds = root / "prebuilds"
    for relative in JS_PLATFORM_FILES[platform]:
        if not (prebuilds / relative).is_file():
            raise fail(f"{platform} bundle is missing prebuilds/{relative}")
    if platform == "win32-x64":
        names = [path.name for path in prebuilds.iterdir() if path.is_file()]
        for prefix in ("libssl", "libcrypto"):
            if not any(name.lower().startswith(prefix)
                       and name.lower().endswith(".dll") for name in names):
                raise fail(f"win32-x64 bundle is missing {prefix}*.dll")


def package_js(platform: str, source: Path, out_dir: Path, version: str,
               base_version: str, pr_number: int, commit: str, author: str,
               license_path: Path | None,
               lua_license_path: Path | None = None) -> dict:
    check_js_platform_dir(platform, source)
    devkit_id = f"js-{platform}"
    package_name = f"@{OWNER}/aither-devkit-{devkit_id}"
    stage = out_dir / ".stage" / devkit_id
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)
    shutil.copytree(source / "prebuilds", stage / "prebuilds")

    manifest = json.loads((source / "package.json").read_text(encoding="utf-8"))
    manifest.update({
        "name": package_name,
        "version": version,
        "description": (
            f"Aither pull request devkit for {platform}: native bundle "
            f"built from pull request #{pr_number}. Unmerged code, not a "
            "release package."
        ),
        "license": manifest.get("license", "Apache-2.0"),
        "repository": {
            "type": "git",
            "url": f"https://github.com/{OWNER}/{REPOSITORY}.git",
        },
        "homepage": f"https://github.com/{OWNER}/{REPOSITORY}/pull/{pr_number}",
        "files": ["prebuilds/", "README.md", "LICENSE", "LUA-LICENSE.txt"],
        "publishConfig": {"registry": NPM_REGISTRY},
        "aitherDevkit": metadata(devkit_id, "js", platform, base_version,
                                 pr_number, commit, author),
    })
    # A devkit is a native bundle staged by the CLI, not an installable
    # SDK entry point. Drop anything that would make npm resolve it as
    # one of the release packages.
    for key in ("main", "exports", "bin", "scripts", "dependencies",
                "optionalDependencies", "devDependencies"):
        manifest.pop(key, None)
    (stage / "package.json").write_text(
        json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    (stage / "README.md").write_text(
        f"# {package_name}\n\n"
        f"Native bundle devkit for Aither pull request #{pr_number} "
        f"(commit `{commit.lower()}`), platform `{platform}`.\n\n"
        "This package carries unmerged code built for review and "
        "testing. It is not a release. Download and verify it with "
        "`aither devkit download` from aither-cli, which checks the "
        "registry integrity and the embedded `aitherDevkit` metadata "
        "before installing.\n",
        encoding="utf-8")
    license_source = license_path
    if license_source is None and (source / "LICENSE").is_file():
        license_source = source / "LICENSE"
    if license_source is not None and license_source.is_file():
        shutil.copyfile(license_source, stage / "LICENSE")
    else:
        raise fail("no LICENSE found for the JavaScript devkit; "
                   "pass --license")
    # The devkit tarball ships the Lua binaries, so it carries the
    # Lua license itself, like the release platform tarballs.
    lua_source = lua_license_path
    if lua_source is None and (source / "LUA-LICENSE.txt").is_file():
        lua_source = source / "LUA-LICENSE.txt"
    if lua_source is None and license_source is not None:
        sibling = license_source.parent / "LUA-LICENSE.txt"
        if sibling.is_file():
            lua_source = sibling
    if lua_source is not None and lua_source.is_file():
        shutil.copyfile(lua_source, stage / "LUA-LICENSE.txt")
    else:
        raise fail("no LUA-LICENSE.txt found for the JavaScript devkit; "
                   "pass --lua-license")

    npm = shutil.which("npm")
    if npm is None:
        raise fail("npm is required to pack JavaScript devkits")
    completed = subprocess.run(
        [npm, "pack", "--json", "--pack-destination", str(out_dir.resolve())],
        cwd=stage, capture_output=True, text=True)
    if completed.returncode != 0:
        raise fail(f"npm pack failed for {package_name}: "
                   f"{completed.stderr.strip()}")
    packed = json.loads(completed.stdout)
    filename = packed[0]["filename"]
    tarball = out_dir / filename
    if not tarball.is_file():
        raise fail(f"npm pack did not produce {tarball}")
    return {
        "id": devkit_id,
        "kind": "js",
        "platform": platform,
        "package_type": "npm",
        "package_name": package_name,
        "file": filename,
        "sha256": sha256_of(tarball),
    }


def java_pom(version: str, pr_number: int, commit: str) -> str:
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
    <modelVersion>4.0.0</modelVersion>
    <groupId>{MAVEN_GROUP}</groupId>
    <artifactId>{MAVEN_ARTIFACT}</artifactId>
    <version>{version}</version>
    <name>Aither Java pull request devkit</name>
    <description>Java SDK devkit built from Aither pull request #{pr_number} at commit {commit.lower()}. Unmerged code, not a release artifact.</description>
    <url>https://github.com/{OWNER}/{REPOSITORY}/pull/{pr_number}</url>
    <licenses>
        <license>
            <name>Apache License, Version 2.0</name>
            <url>https://www.apache.org/licenses/LICENSE-2.0.txt</url>
            <distribution>repo</distribution>
        </license>
    </licenses>
    <scm>
        <connection>scm:git:https://github.com/{OWNER}/{REPOSITORY}.git</connection>
        <url>https://github.com/{OWNER}/{REPOSITORY}</url>
        <tag>{commit.lower()}</tag>
    </scm>
    <distributionManagement>
        <repository>
            <id>github</id>
            <name>GitHub Packages</name>
            <url>https://maven.pkg.github.com/{OWNER}/{REPOSITORY}</url>
        </repository>
    </distributionManagement>
</project>
"""


def jar_platforms(names: list[str]) -> list[str]:
    present = []
    name_set = set(names)
    for platform, files in JAVA_PLATFORM_FILES.items():
        prefix = f"META-INF/aither/native/{platform}/"
        found = [name for name in names if name.startswith(prefix)]
        if not found:
            if platform in JAVA_REQUIRED_PLATFORMS:
                raise fail(f"Java jar has no native bundle for {platform}")
            continue
        for relative in files:
            if prefix + relative not in name_set:
                raise fail(f"Java jar is missing {prefix}{relative}")
        if platform == "windows-x86_64":
            basenames = [Path(name).name for name in found]
            for prefix_name in ("libssl", "libcrypto"):
                if not any(name.lower().startswith(prefix_name)
                           and name.lower().endswith(".dll")
                           for name in basenames):
                    raise fail(f"Java jar is missing {prefix}{prefix_name}*.dll")
        present.append(platform)
    return present


def package_java(source_jar: Path, out_dir: Path, version: str,
                 base_version: str, pr_number: int, commit: str,
                 author: str) -> tuple[dict, list[str]]:
    if not source_jar.is_file():
        raise fail(f"Java jar not found: {source_jar}")
    with zipfile.ZipFile(source_jar) as archive:
        names = archive.namelist()
        platforms = jar_platforms(names)
        entries = [(info, archive.read(info.filename))
                   for info in archive.infolist() if not info.is_dir()]

    embedded = metadata("java", "java", None, base_version, pr_number,
                        commit, author)
    pom = java_pom(version, pr_number, commit)
    maven_dir = f"META-INF/maven/{MAVEN_GROUP}/{MAVEN_ARTIFACT}"
    jar_name = f"{MAVEN_ARTIFACT}-{version}.jar"
    jar_path = out_dir / jar_name
    with zipfile.ZipFile(jar_path, "w", zipfile.ZIP_DEFLATED) as archive:
        written = set()
        for info, content in entries:
            name = info.filename
            # The source jar identifies itself as the release artifact
            # under META-INF/maven. The devkit jar must not claim that
            # identity, and it must carry exactly one metadata file.
            if name == "aither-devkit.json" or name.startswith("META-INF/maven/"):
                continue
            if name in written:
                continue
            written.add(name)
            entry = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = info.external_attr
            archive.writestr(entry, content)
        for name, content in (
            ("aither-devkit.json",
             (json.dumps(embedded, indent=2) + "\n").encode("utf-8")),
            (f"{maven_dir}/pom.xml", pom.encode("utf-8")),
            (f"{maven_dir}/pom.properties",
             (f"groupId={MAVEN_GROUP}\nartifactId={MAVEN_ARTIFACT}\n"
              f"version={version}\n").encode("utf-8")),
        ):
            entry = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = 0o644 << 16
            archive.writestr(entry, content)

    pom_name = f"{MAVEN_ARTIFACT}-{version}.pom"
    (out_dir / pom_name).write_text(pom, encoding="utf-8")
    digest = sha256_of(jar_path)
    (out_dir / f"{jar_name}.sha256").write_text(
        f"{digest}  {jar_name}\n", encoding="utf-8")
    if "macos-aarch64" not in platforms:
        print("package_devkits: warning: Java devkit has no "
              "macos-aarch64 native bundle; pull request builds do not "
              "build darwin (see docs/devkits.md)", file=sys.stderr)
    return ({
        "id": "java",
        "kind": "java",
        "package_type": "maven",
        "package_name": f"{MAVEN_GROUP}:{MAVEN_ARTIFACT}",
        "file": jar_name,
        "pom_file": pom_name,
        "sha256_file": f"{jar_name}.sha256",
        "sha256": digest,
    }, platforms)


def expected_metadata(artifact: dict, base_version: str, pr_number: int,
                      commit: str, author: str) -> dict:
    return metadata(artifact["id"], artifact["kind"],
                    artifact.get("platform"), base_version, pr_number,
                    commit, author)


def verify_dir(out_dir: Path, base_version: str, pr_number: int,
               commit: str, author: str) -> dict:
    """Verify a packaged directory against the CLI contract."""
    version = devkit_version(base_version, pr_number, commit)
    manifest_path = out_dir / "manifest.json"
    if not manifest_path.is_file():
        raise fail(f"{manifest_path} not found")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if manifest.get("version") != version:
        raise fail(f"manifest version {manifest.get('version')!r} "
                   f"does not match {version!r}")
    for artifact in manifest["artifacts"]:
        path = out_dir / artifact["file"]
        if not path.is_file():
            raise fail(f"artifact file missing: {path}")
        if sha256_of(path) != artifact["sha256"]:
            raise fail(f"SHA-256 mismatch for {artifact['file']}")
        want = expected_metadata(artifact, base_version, pr_number,
                                 commit, author)
        if artifact["package_type"] == "npm":
            with tarfile.open(path, "r:gz") as archive:
                member = archive.extractfile("package/package.json")
                if member is None:
                    raise fail(f"{artifact['file']} has no "
                               "package/package.json")
                package = json.loads(member.read().decode("utf-8"))
                names = archive.getnames()
            if package.get("name") != artifact["package_name"]:
                raise fail(f"{artifact['file']} package name "
                           f"{package.get('name')!r} does not match "
                           f"{artifact['package_name']!r}")
            if package.get("version") != version:
                raise fail(f"{artifact['file']} version "
                           f"{package.get('version')!r} does not match "
                           f"{version!r}")
            if package.get("aitherDevkit") != want:
                raise fail(f"{artifact['file']} aitherDevkit metadata "
                           f"{package.get('aitherDevkit')!r} does not "
                           f"match {want!r}")
            for relative in JS_PLATFORM_FILES[artifact["platform"]]:
                if f"package/prebuilds/{relative}" not in names:
                    raise fail(f"{artifact['file']} is missing "
                               f"package/prebuilds/{relative}")
            for license_name in ("LICENSE", "LUA-LICENSE.txt"):
                if f"package/{license_name}" not in names:
                    raise fail(f"{artifact['file']} is missing "
                               f"package/{license_name}")
        elif artifact["package_type"] == "maven":
            with zipfile.ZipFile(path) as archive:
                names = archive.namelist()
                if "aither-devkit.json" not in names:
                    raise fail(f"{artifact['file']} has no "
                               "aither-devkit.json at the jar root")
                embedded = json.loads(
                    archive.read("aither-devkit.json").decode("utf-8"))
            if embedded != want:
                raise fail(f"{artifact['file']} aither-devkit.json "
                           f"{embedded!r} does not match {want!r}")
            jar_platforms(names)
            for license_name in ("META-INF/LICENSE",
                                 "META-INF/LUA-LICENSE.txt"):
                if license_name not in names:
                    raise fail(f"{artifact['file']} is missing "
                               f"{license_name}")
            sidecar = (out_dir / artifact["sha256_file"]).read_text(
                encoding="utf-8").split()
            if not sidecar or sidecar[0].lower() != artifact["sha256"]:
                raise fail(f"SHA-256 sidecar does not match "
                           f"{artifact['file']}")
            pom = (out_dir / artifact["pom_file"]).read_text(
                encoding="utf-8")
            for needle in (f"<groupId>{MAVEN_GROUP}</groupId>",
                           f"<artifactId>{MAVEN_ARTIFACT}</artifactId>",
                           f"<version>{version}</version>"):
                if needle not in pom:
                    raise fail(f"POM is missing {needle}")
        else:
            raise fail(f"unknown package type {artifact['package_type']!r}")
    return manifest


def parse_js_platform(value: str) -> tuple[str, Path]:
    platform, separator, path = value.partition("=")
    if not separator or not platform or not path:
        raise argparse.ArgumentTypeError(
            f"--js-platform expects PLATFORM=PATH, got {value!r}")
    return platform, Path(path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-version", required=True,
                        help="release base version from VERSION")
    parser.add_argument("--pr-number", required=True, type=int)
    parser.add_argument("--commit", required=True,
                        help="full pull request head commit")
    parser.add_argument("--author", required=True,
                        help="pull request author login")
    parser.add_argument("--js-platform", action="append", default=[],
                        type=parse_js_platform, metavar="PLATFORM=PATH",
                        help="staged platform package directory; repeat "
                             "per platform")
    parser.add_argument("--java-jar", type=Path,
                        help="aither-sdk jar from the Java bundle build")
    parser.add_argument("--license", type=Path,
                        help="LICENSE file staged into npm devkits")
    parser.add_argument("--lua-license", type=Path,
                        help="LUA-LICENSE.txt staged into npm devkits")
    parser.add_argument("--out", type=Path, required=True,
                        help="output directory for packaged devkits")
    parser.add_argument("--verify-dir", type=Path,
                        help="verify an already packaged directory "
                             "instead of packaging")
    args = parser.parse_args()

    if not args.author.strip():
        raise fail("author must not be empty")
    version = devkit_version(args.base_version, args.pr_number, args.commit)

    if args.verify_dir is not None:
        manifest = verify_dir(args.verify_dir, args.base_version,
                              args.pr_number, args.commit, args.author)
        print(f"Verified {len(manifest['artifacts'])} devkit(s) at "
              f"{version} in {args.verify_dir}")
        return 0

    if not args.js_platform and args.java_jar is None:
        raise fail("nothing to package: pass --js-platform and/or --java-jar")
    out_dir = args.out
    out_dir.mkdir(parents=True, exist_ok=True)

    artifacts = []
    packaged_platforms = []
    for platform, source in args.js_platform:
        if platform in packaged_platforms:
            raise fail(f"duplicate JavaScript platform: {platform}")
        packaged_platforms.append(platform)
        artifacts.append(package_js(
            platform, source, out_dir, version, args.base_version,
            args.pr_number, args.commit, args.author, args.license,
            args.lua_license))

    java_platforms: list[str] = []
    if args.java_jar is not None:
        artifact, java_platforms = package_java(
            args.java_jar, out_dir, version, args.base_version,
            args.pr_number, args.commit, args.author)
        artifacts.append(artifact)

    missing = []
    if "darwin-arm64" not in packaged_platforms:
        missing.append({
            "id": "js-darwin-arm64",
            "reason": "darwin-arm64 is built by CircleCI on release "
                      "tags only and is not available for pull "
                      "requests; see docs/devkits.md",
        })

    manifest = {
        "version": version,
        "base_version": args.base_version,
        "pr_number": args.pr_number,
        "commit": args.commit.lower(),
        "author": args.author,
        "artifacts": artifacts,
        "java_platforms": java_platforms,
        "missing": missing,
    }
    (out_dir / "manifest.json").write_text(
        json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    stage = out_dir / ".stage"
    if stage.exists():
        shutil.rmtree(stage)
    verify_dir(out_dir, args.base_version, args.pr_number, args.commit,
               args.author)
    for artifact in artifacts:
        print(f"Packaged {artifact['id']} {artifact['package_name']}@"
              f"{version} -> {artifact['file']} "
              f"sha256={artifact['sha256']}")
    for entry in missing:
        print(f"Not packaged {entry['id']}: {entry['reason']}")
    print(version)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
