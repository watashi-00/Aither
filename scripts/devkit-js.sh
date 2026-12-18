#!/usr/bin/env bash
# Devkit bootstrap for JavaScript SDK contributors (issue #169).
#
# Stages the pinned native bundle into sdks/aither-js/prebuilds/<platform>
# so the SDK test suite runs with only Node.js >= 22 installed: no CMake,
# no vcpkg, no local OpenSSL, no compiling the C shim.
#
# Bundle sources (pinned in devkit.json, platforms in native/platforms.json):
#   linux-x64 / win32-x64  public npm platform package
#                          @aither-runtime/sdk-js-<platform>
#   linux-arm64            R2 package mirror (packages.studiosync.com.br,
#                          SHA-256 pinned in devkit.json) when pinned, else
#                          "Package artifacts" workflow artifact, downloaded
#                          with the GitHub CLI (requires `gh auth login`;
#                          workflow artifacts are not public downloads)
# Any platform also accepts a local bundle directory or .tgz/.zip archive:
#   scripts/devkit-js.sh /path/to/bundle
#   AITHER_DEVKIT_BUNDLE=/path/to/bundle scripts/devkit-js.sh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) platform="linux-x64" ;;
  Linux-aarch64|Linux-arm64) platform="linux-arm64" ;;
  MINGW*-x86_64|MSYS*-x86_64|CYGWIN*-x86_64) platform="win32-x64" ;;
  *)
    echo "error: no devkit bundle for $(uname -s)-$(uname -m)." >&2
    echo "Supported: linux-x64, win32-x64, linux-arm64 (macOS is planned, see native/platforms.json)." >&2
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
elif [ "$platform" = "linux-arm64" ]; then
  r2_url="$(node -p "require('./devkit.json').sources['linux-arm64'].r2 || ''")"
  if [ -n "$r2_url" ]; then
    echo "Downloading linux-arm64 bundle from R2: $r2_url"
    curl -fsSL "$r2_url" -o "$work/bundle.tgz"
    r2_sha="$(node -p "require('./devkit.json').sources['linux-arm64'].sha256 || ''")"
    if [ -n "$r2_sha" ]; then
      echo "$r2_sha  $work/bundle.tgz" | sha256sum -c - >/dev/null \
        || { echo "error: R2 bundle SHA-256 mismatch; refusing to stage." >&2; exit 1; }
    fi
    extract_archive "$work/bundle.tgz"
  elif ! command -v gh >/dev/null; then
    echo "error: linux-arm64 bundles are workflow artifacts, not public downloads." >&2
    echo "Install the GitHub CLI and run 'gh auth login', or pass a local bundle:" >&2
    echo "  scripts/devkit-js.sh /path/to/aither-native-linux-arm64" >&2
    exit 1
  else
  echo "Downloading aither-native-linux-arm64 artifact (authenticated gh)..."
  gh run download --repo watashi-00/Aither --name aither-native-linux-arm64 --dir "$work" \
    || { echo "error: artifact download failed. Is there a completed 'Package artifacts' run, and are you logged in (gh auth login)?" >&2; exit 1; }
  fi
else
  pkg="$(node -p "require('./devkit.json').sources['$platform'].package")"
  echo "Downloading pinned native bundle from npm: $pkg"
  (cd "$work" && npm pack "$pkg" --silent >/dev/null)
  extract_archive "$work"/*.tgz
fi

# Locate the prebuild directory inside whatever layout we downloaded:
# npm platform tarball -> package/prebuilds; workflow artifact and local
# bundles -> prebuilds/<platform> (or the platform directory itself).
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
