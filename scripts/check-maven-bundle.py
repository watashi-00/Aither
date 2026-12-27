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
import hashlib
import io
import pathlib
import sys
import zipfile
from collections import defaultdict

# The Central Publishing plugin generates .md5/.sha1 checksums for
# every staged file. Checksums carry no GPG signature of their own
# (Central expects them unsigned, beside the .asc of the file they
# describe), so the signed gate verifies their content instead of
# demanding a signature for them.
CHECKSUM_ALGORITHMS = {".md5": "md5", ".sha1": "sha1"}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("bundle")
    parser.add_argument("--components", required=True,
                        help="comma-separated expected artifactIds")
    parser.add_argument("--max-files", type=int, required=True)
    parser.add_argument("--max-bytes", type=int, required=True)
    parser.add_argument("--require-signed", action="store_true",
                        help="every artifact file must carry a .asc "
                             "signature; .md5/.sha1 checksums are "
                             "verified against their file instead")
    parser.add_argument("--quota-files", type=int, default=0,
                        help="remaining Central quota in files; 0 disables")
    parser.add_argument("--quota-bytes", type=int, default=0,
                        help="remaining Central quota in bytes; 0 disables")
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
        zip_bytes = pathlib.Path(args.bundle).stat().st_size
        print(f"  bundle zip: {zip_bytes} bytes")
        if args.require_signed:
            names = {info.filename for info in entries}
            unsigned = [n for n in sorted(names)
                        if not n.endswith(".asc")
                        and not n.endswith(tuple(CHECKSUM_ALGORITHMS))
                        and f"{n}.asc" not in names]
            if unsigned:
                print(f"Unsigned bundle entries: {unsigned}", file=sys.stderr)
                return 1
            orphans = [n for n in sorted(names)
                       if (n.endswith(".asc")
                           or n.endswith(tuple(CHECKSUM_ALGORITHMS)))
                       and n.rsplit(".", 1)[0] not in names]
            if orphans:
                print(f"Signature/checksum entries without their file: "
                      f"{orphans}", file=sys.stderr)
                return 1
            for info in entries:
                suffix = pathlib.PurePosixPath(info.filename).suffix
                algorithm = CHECKSUM_ALGORITHMS.get(suffix)
                if algorithm is None:
                    continue
                base = info.filename[:-len(suffix)]
                declared = bundle.read(info).decode("ascii").split()
                digest = hashlib.new(algorithm, bundle.read(base)).hexdigest()
                if not declared or declared[0].lower() != digest:
                    print(f"Checksum {info.filename} does not match "
                          f"{base}", file=sys.stderr)
                    return 1
        if args.quota_files and len(entries) > args.quota_files:
            print(f"Signed file count {len(entries)} exceeds remaining "
                  f"Central quota of {args.quota_files} files",
                  file=sys.stderr)
            return 1
        if args.quota_bytes and max(total_bytes, zip_bytes) > args.quota_bytes:
            print(f"Signed bundle size {max(total_bytes, zip_bytes)} bytes "
                  f"exceeds remaining Central quota of "
                  f"{args.quota_bytes} bytes", file=sys.stderr)
            return 1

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
