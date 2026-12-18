#!/usr/bin/env bash
# Devkit bootstrap for Java SDK contributors (issue #169).
#
# Stages the pinned native bundle into build/native (the layout the Maven
# resources already read) so the Java SDK tests run with only JDK 17+ and
# Maven installed: no CMake, no vcpkg, no local OpenSSL, no compiling the
# C shim. A Maven wrapper is a documented follow-up; Maven is still needed.
#
# Bundle sources (pinned in devkit.json, platforms in native/platforms.json):
#   linux-x64 / win32-x64  public Maven Central JAR (native resources)
#   linux-arm64            "Package artifacts" workflow artifact, downloaded
#                          with the GitHub CLI (requires `gh auth login`;
#                          workflow artifacts are not public downloads).
#                          Note: the published JAR does not embed linux-aarch64
#                          resources yet, so arm64 tests that load the native
#                          runtime remain a follow-up; staging still works.
# Any platform also accepts a local bundle directory or .jar/.zip archive:
#   scripts/devkit-java.sh /path/to/bundle
#   AITHER_DEVKIT_BUNDLE=/path/to/bundle scripts/devkit-java.sh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) platform="linux-x64"; java_dir="linux-x86_64" ;;
  Linux-aarch64|Linux-arm64) platform="linux-arm64"; java_dir="linux-aarch64" ;;
  MINGW*-x86_64|MSYS*-x86_64|CYGWIN*-x86_64) platform="win32-x64"; java_dir="windows-x86_64" ;;
  *)
    echo "error: no devkit bundle for $(uname -s)-$(uname -m)." >&2
    echo "Supported: linux-x64, win32-x64, linux-arm64 (macOS is planned, see native/platforms.json)." >&2
    echo "Build from source instead: docs/BUILDING.md" >&2
    exit 1
    ;;
esac

command -v java >/dev/null || { echo "error: JDK 17+ is required." >&2; exit 1; }
command -v mvn >/dev/null || echo "warning: Maven not found; install Maven to run the tests (wrapper is a follow-up)." >&2

bundle="${1:-${AITHER_DEVKIT_BUNDLE:-}}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

extract_archive() {
  case "$1" in
    *.tgz|*.tar.gz) tar -xzf "$1" -C "$work" ;;
    *.zip|*.jar) unzip -q "$1" -d "$work" ;;
    *) echo "error: unsupported bundle archive: $1" >&2; exit 1 ;;
  esac
}

if [ -n "$bundle" ]; then
  echo "Using local bundle: $bundle"
  if [ -d "$bundle" ]; then cp -R "$bundle"/. "$work"/; else extract_archive "$bundle"; fi
elif [ "$platform" = "linux-arm64" ]; then
  r2_url="$(node -p "require('./devkit.json').sources['linux-arm64'].r2 || ''" 2>/dev/null || echo '')"
  if [ -n "$r2_url" ]; then
    echo "Downloading linux-arm64 bundle from R2: $r2_url"
    curl -fsSL "$r2_url" -o "$work/bundle.tgz"
    r2_sha="$(node -p "require('./devkit.json').sources['linux-arm64'].sha256 || ''" 2>/dev/null || echo '')"
    if [ -n "$r2_sha" ]; then
      echo "$r2_sha  $work/bundle.tgz" | sha256sum -c - >/dev/null \
        || { echo "error: R2 bundle SHA-256 mismatch; refusing to stage." >&2; exit 1; }
    fi
    extract_archive "$work/bundle.tgz"
  elif ! command -v gh >/dev/null; then
    echo "error: linux-arm64 bundles are workflow artifacts, not public downloads." >&2
    echo "Install the GitHub CLI and run 'gh auth login', or pass a local bundle:" >&2
    echo "  scripts/devkit-java.sh /path/to/aither-native-linux-arm64" >&2
    exit 1
  else
  echo "Downloading aither-native-linux-arm64 artifact (authenticated gh)..."
  gh run download --repo watashi-00/Aither --name aither-native-linux-arm64 --dir "$work" \
    || { echo "error: artifact download failed. Is there a completed 'Package artifacts' run, and are you logged in (gh auth login)?" >&2; exit 1; }
  fi
else
  coord="$(node -p "require('./devkit.json').sources['$platform'].maven" 2>/dev/null || echo 'io.github.watashi-00:aither-sdk:0.6.0')"
  group="${coord%%:*}"; rest="${coord#*:}"; artifact="${rest%%:*}"; version="${rest##*:}"
  url="https://repo1.maven.org/maven2/${group//.//}/$artifact/$version/$artifact-$version.jar"
  echo "Downloading pinned native bundle from Maven Central: $coord"
  curl -fsSL "$url" -o "$work/bundle.jar"
  extract_archive "$work/bundle.jar"
fi

# Locate the native directory inside whatever layout we downloaded:
# Maven JAR -> META-INF/aither/native/<java_dir>; workflow artifact and
# local bundles -> java/<java_dir> (or the directory itself).
src=""
for candidate in "$work/META-INF/aither/native/$java_dir" "$work/java/$java_dir" "$work/$java_dir" "$work"; do
  if ls "$candidate"/*aither_java.* >/dev/null 2>&1; then src="$candidate"; break; fi
done
[ -n "$src" ] || { echo "error: bundle does not contain the $java_dir native library" >&2; exit 1; }

mkdir -p build/native
cp -R "$src"/. build/native/
echo "Native bundle staged at build/native ($java_dir)"
echo
echo "Run the Java SDK tests with:"
echo "  mvn -f sdks/aither-java/runtime/pom.xml test"
