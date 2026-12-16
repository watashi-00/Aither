#!/usr/bin/env python3
"""Inventory a Central Publishing bundle zip and enforce release gates.

Usage:
    check-maven-bundle.py <central-bundle.zip> \
        --components aither-sdk,aither-service-client,... \
        --max-files 64 --max-bytes 7340032

Gates:
- the bundle contains exactly the expected components (no aggregator);
- total file count and uncompressed size stay within the given limits;
- the runtime sources JAR carries no native libraries or Lua runtime
  resources (they ship in the main JAR only).
"""

import argparse
import io
import sys
import zipfile
from collections import defaultdict


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("bundle")
    parser.add_argument("--components", required=True,
                        help="comma-separated expected artifactIds")
    parser.add_argument("--max-files", type=int, required=True)
    parser.add_argument("--max-bytes", type=int, required=True)
    args = parser.parse_args()

    expected = {name.strip() for name in args.components.split(",") if name.strip()}
    with zipfile.ZipFile(args.bundle) as bundle:
        entries = [info for info in bundle.infolist() if not info.is_dir()]
        total_bytes = sum(info.file_size for info in entries)
        by_component = defaultdict(list)
        for info in entries:
            # Repository layout: group/path/artifactId/version/file
            parts = info.filename.split("/")
            if len(parts) < 4:
                print(f"Unexpected bundle entry: {info.filename}", file=sys.stderr)
                return 1
            by_component[parts[-3]].append(info)

        print(f"Bundle: {args.bundle}")
        for component in sorted(by_component):
            files = by_component[component]
            size = sum(info.file_size for info in files)
            print(f"  {component}: {len(files)} files, {size} bytes")
        print(f"  total: {len(entries)} files, {total_bytes} bytes")

        found = set(by_component)
        if found != expected:
            print(f"Components {sorted(found)} != expected {sorted(expected)}",
                  file=sys.stderr)
            return 1
        if len(entries) > args.max_files:
            print(f"File count {len(entries)} exceeds {args.max_files}",
                  file=sys.stderr)
            return 1
        if total_bytes > args.max_bytes:
            print(f"Bundle size {total_bytes} exceeds {args.max_bytes}",
                  file=sys.stderr)
            return 1

        for info in entries:
            if not info.filename.endswith("-sources.jar"):
                continue
            with zipfile.ZipFile(io.BytesIO(bundle.read(info))) as sources:
                for name in sources.namelist():
                    if name.endswith((".so", ".dll", ".dylib")) \
                            or "/aither/runtime/" in name \
                            or "/aither/native/" in name:
                        print(f"Sources JAR {info.filename} contains "
                              f"resource entry: {name}", file=sys.stderr)
                        return 1
    print("Bundle gates passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
