#!/usr/bin/env python3
"""Generate and validate a CycloneDX SBOM for release artifacts (#347).

The SBOM covers the exact published bytes: every npm tarball and Java
jar in a directory becomes a component with its SHA-256 and package
URL, its declared direct dependencies (npm ``package.json``, the
``pom.xml`` embedded in each jar; test scope excluded), and the
native binaries bundled inside it as hashed file components.
Transitive closure is out of scope and stated in the SBOM itself
(``aither:sbom-scope`` property); consumers resolve transitives from
the registries as usual.

Output is deterministic: no timestamp, and the serial number is a
UUIDv5 over version, commit, and artifact hashes, so regenerating
over the same bytes produces the same file.

Usage:
  sbom.py generate --directory DIR --version V --commit SHA --output FILE
  sbom.py validate FILE
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import sys
import tarfile
import uuid
import zipfile
from pathlib import Path
from xml.etree import ElementTree

NS = {"m": "http://maven.apache.org/POM/4.0.0"}
NATIVE_SUFFIXES = (".so", ".dll", ".dylib", ".node")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def npm_component(path: Path, data: bytes) -> dict:
    name = path.name
    version = ""
    dependencies: list[dict] = []
    natives: list[dict] = []
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        for member in tar.getmembers():
            if member.name == "package/package.json":
                manifest = json.loads(tar.extractfile(member).read())
                name = manifest.get("name", name)
                version = manifest.get("version", "")
                for dep, spec in sorted(
                    (manifest.get("dependencies") or {}).items()
                ):
                    dependencies.append(
                        {
                            "type": "library",
                            "name": dep,
                            "version": str(spec),
                            "purl": f"pkg:npm/{dep}@{spec}",
                        }
                    )
            elif member.isfile() and member.name.endswith(NATIVE_SUFFIXES):
                blob = tar.extractfile(member).read()
                natives.append(
                    {
                        "type": "file",
                        "name": member.name,
                        "hashes": [
                            {"alg": "SHA-256", "content": sha256_bytes(blob)}
                        ],
                    }
                )
    component = {
        "type": "library",
        "name": name,
        "version": version,
        "purl": f"pkg:npm/{name}@{version}",
        "hashes": [{"alg": "SHA-256", "content": sha256_bytes(data)}],
        "properties": [
            {"name": "aither:artifact-file", "value": path.name}
        ],
    }
    return {"component": component, "dependencies": dependencies,
            "natives": natives}


def jar_component(path: Path, data: bytes) -> dict:
    name = path.stem
    version = ""
    dependencies: list[dict] = []
    natives: list[dict] = []
    with zipfile.ZipFile(io.BytesIO(data)) as jar:
        for entry in jar.namelist():
            if entry.startswith("META-INF/maven/") and entry.endswith(
                "/pom.xml"
            ):
                root = ElementTree.fromstring(jar.read(entry))
                artifact = root.findtext("m:artifactId", "", NS)
                group = root.findtext("m:groupId", "", NS)
                if not group:
                    group = root.findtext("m:parent/m:groupId", "", NS)
                version = root.findtext("m:version", "", NS) or root.findtext(
                    "m:parent/m:version", "", NS
                )
                name = artifact or name
                for dep in root.findall("m:dependencies/m:dependency", NS):
                    if dep.findtext("m:scope", "", NS) == "test":
                        continue
                    dep_group = dep.findtext("m:groupId", "", NS)
                    dep_artifact = dep.findtext("m:artifactId", "", NS)
                    dep_version = dep.findtext("m:version", "", NS)
                    entry_dep = {
                        "type": "library",
                        "name": f"{dep_group}:{dep_artifact}",
                    }
                    if dep_version and "${" not in dep_version:
                        entry_dep["version"] = dep_version
                        entry_dep["purl"] = (
                            f"pkg:maven/{dep_group}/{dep_artifact}"
                            f"@{dep_version}"
                        )
                    else:
                        # BOM-managed: name the fact instead of
                        # inventing a version the jar does not state.
                        entry_dep["properties"] = [
                            {
                                "name": "aither:version-managed-by",
                                "value": "parent BOM",
                            }
                        ]
                    dependencies.append(entry_dep)
            elif entry.endswith(NATIVE_SUFFIXES):
                natives.append(
                    {
                        "type": "file",
                        "name": entry,
                        "hashes": [
                            {
                                "alg": "SHA-256",
                                "content": sha256_bytes(jar.read(entry)),
                            }
                        ],
                    }
                )
    component = {
        "type": "library",
        "name": name,
        "version": version,
        "purl": f"pkg:maven/io.github.watashi-00/{name}@{version}",
        "hashes": [{"alg": "SHA-256", "content": sha256_bytes(data)}],
        "properties": [
            {"name": "aither:artifact-file", "value": path.name}
        ],
    }
    return {"component": component, "dependencies": dependencies,
            "natives": natives}


def build_sbom(directory: Path, version: str, commit: str) -> dict:
    components: list[dict] = []
    dependency_graph: list[dict] = []
    hashes: list[str] = []
    for path in sorted(directory.iterdir()):
        if not path.is_file():
            continue
        data = path.read_bytes()
        if path.name.endswith(".tgz"):
            parsed = npm_component(path, data)
        elif path.name.endswith(".jar"):
            parsed = jar_component(path, data)
        else:
            continue
        component = parsed["component"]
        hashes.append(component["hashes"][0]["content"])
        components.append(component)
        components.extend(parsed["dependencies"])
        components.extend(parsed["natives"])
        depends = [d.get("purl", d["name"]) for d in parsed["dependencies"]]
        depends += [n["name"] for n in parsed["natives"]]
        dependency_graph.append(
            {"ref": component["purl"], "dependsOn": sorted(depends)}
        )
    if not hashes:
        raise ValueError(f"no .tgz or .jar artifacts in {directory}")
    serial = uuid.uuid5(
        uuid.NAMESPACE_URL,
        f"aither:{version}:{commit}:" + ",".join(sorted(hashes)),
    )
    return {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "serialNumber": f"urn:uuid:{serial}",
        "version": 1,
        "metadata": {
            "component": {
                "type": "application",
                "name": "aither",
                "version": version,
                "properties": [
                    {"name": "aither:release-commit", "value": commit},
                    {
                        "name": "aither:sbom-scope",
                        "value": "published artifacts, declared direct "
                        "dependencies, and bundled native binaries; "
                        "transitive closure is resolved by consumers "
                        "from the registries",
                    },
                ],
            }
        },
        "components": components,
        "dependencies": dependency_graph,
    }


def validate_sbom(document: dict) -> list[str]:
    errors = []
    if document.get("bomFormat") != "CycloneDX":
        errors.append("bomFormat is not CycloneDX")
    if not document.get("serialNumber", "").startswith("urn:uuid:"):
        errors.append("serialNumber missing")
    artifacts = [
        c for c in document.get("components", [])
        if any(p.get("name") == "aither:artifact-file"
               for p in c.get("properties", []))
    ]
    if not artifacts:
        errors.append("no artifact components")
    for component in artifacts:
        digest = (component.get("hashes") or [{}])[0].get("content", "")
        if len(digest) != 64:
            errors.append(f"{component.get('name')} has no SHA-256")
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("generate")
    p.add_argument("--directory", required=True, type=Path)
    p.add_argument("--version", required=True)
    p.add_argument("--commit", required=True)
    p.add_argument("--output", required=True, type=Path)
    p = sub.add_parser("validate")
    p.add_argument("file", type=Path)
    args = parser.parse_args(argv)

    if args.command == "generate":
        try:
            document = build_sbom(args.directory, args.version, args.commit)
        except (ValueError, tarfile.TarError, zipfile.BadZipFile,
                ElementTree.ParseError, json.JSONDecodeError) as error:
            print(f"::error::SBOM: {error}", file=sys.stderr)
            return 1
        errors = validate_sbom(document)
        if errors:
            for error in errors:
                print(f"::error::SBOM: {error}", file=sys.stderr)
            return 1
        args.output.write_text(
            json.dumps(document, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        count = sum(
            1 for c in document["components"]
            if any(p.get("name") == "aither:artifact-file"
                   for p in c.get("properties", []))
        )
        print(f"Wrote {args.output} covering {count} artifacts")
        return 0

    document = json.loads(args.file.read_text(encoding="utf-8"))
    errors = validate_sbom(document)
    if errors:
        for error in errors:
            print(f"::error::SBOM: {error}", file=sys.stderr)
        return 1
    print(f"{args.file} is a valid Aither SBOM")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
