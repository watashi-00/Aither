#!/usr/bin/env bash
# Devkit bootstrap for JavaScript SDK contributors (issue #169).
#
# Stages the pinned native bundle into sdks/aither-js/prebuilds/<platform>
# so the SDK test suite runs with only Node.js >= 22 installed: no CMake,
# no vcpkg, no local OpenSSL, no compiling the C shim.
#
# Bundle source is derived from VERSION and the platform id
# (platforms in native/platforms.json):
#   all published platforms download the public npm platform package
#   @aither-runtime/sdk-js-<platform>. New platform packages exist from
#   the first release that ships them; until then pass a local bundle:
#   scripts/devkit-js.sh /path/to/bundle
#   AITHER_DEVKIT_BUNDLE=/path/to/bundle scripts/devkit-js.sh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) platform="linux-x64" ;;
  Linux-aarch64|Linux-arm64) platform="linux-arm64" ;;
  Darwin-arm64) platform="darwin-arm64" ;;
  MINGW*-x86_64|MSYS*-x86_64|CYGWIN*-x86_64) platform="win32-x64" ;;
  *)
    echo "error: no devkit bundle for $(uname -s)-$(uname -m)." >&2
    echo "Supported: linux-x64, linux-arm64, win32-x64, darwin-arm64 (macOS Intel is not built, see native/platforms.json)." >&2
    echo "Build from source instead: docs/BUILDING.md" >&2
    exit 1
    ;;
esac

command -v node >/dev/null || { echo "error: Node.js >= 22 is required." >&2; exit 1; }
node_major="$(node -p 'process.versions.node.split(".")[0]')"
[ "$node_major" -ge 22 ] || { echo "error: Node.js >= 22 is required (found $(node --version))." >&2; exit 1; }

bundle="${1:-${AITHER_DEVKIT_BUNDLE:-}}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

extract_archive() {
  case "$1" in
    *.tgz|*.tar.gz) tar -xzf "$1" -C "$work" ;;
    *.zip) unzip -q "$1" -d "$work" ;;
    *) echo "error: unsupported bundle archive: $1" >&2; exit 1 ;;
  esac
}

if [ -n "$bundle" ]; then
  echo "Using local bundle: $bundle"
  if [ -d "$bundle" ]; then cp -R "$bundle"/. "$work"/; else extract_archive "$bundle"; fi
else
  pkg="@aither-runtime/sdk-js-$platform@$(cat VERSION)"
  echo "Downloading pinned native bundle from npm: $pkg"
  (cd "$work" && npm pack "$pkg" --silent >/dev/null)
  extract_archive "$work"/*.tgz
fi

# Locate the prebuild directory inside whatever layout we downloaded:
# npm platform tarball -> package/prebuilds; local bundles ->
# prebuilds/<platform> (or the platform directory itself).
src=""
for candidate in "$work/package/prebuilds/$platform" "$work/package/prebuilds" "$work/prebuilds/$platform" "$work/$platform" "$work"; do
  if [ -f "$candidate/aither_napi.node" ]; then src="$candidate"; break; fi
done
[ -n "$src" ] || { echo "error: bundle does not contain prebuilds/$platform/aither_napi.node" >&2; exit 1; }

dest="sdks/aither-js/prebuilds/$platform"
mkdir -p "$dest"
cp -R "$src"/. "$dest"/
echo "Native bundle staged at $dest"
echo
echo "Run the JavaScript SDK tests with:"
echo "  cd sdks/aither-js && npm ci && npm test"
