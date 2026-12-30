#!/usr/bin/env bash
# macOS arm64 release build, run by CircleCI on release tags only.
# GitHub Actions publishes the registries and consumes the artifact
# this script packages; it never builds darwin itself. See
# CONTRIBUTING.md, "Release pipeline", for the boundary.
#
# Subcommands, in workflow order:
#   runtime  build and test the native core, stage the Java natives
#   java     package the Java modules and run the JNI smoke test
#   js       build the Node-API addon, stage and smoke the prebuild
#   package  tar the staged darwin artifact with SHA-256 checksums
set -euo pipefail

cd "$(dirname "$0")/../.."

VCPKG_REVISION="0e54c56a29db185d784a3afeb864b8ca822c1866"
export VCPKG_ROOT="${VCPKG_ROOT:-$HOME/aither-vcpkg}"
OPENSSL_ROOT="$VCPKG_ROOT/installed/arm64-osx-dynamic"
STAGE_DIR="build/darwin-artifact"

setup_toolchain() {
  # The CircleCI macOS image does not pin the versions this build
  # needs, so install them explicitly instead of depending on
  # whatever the image happens to carry.
  brew install cmake ninja maven openjdk@17 node@22
  export JAVA_HOME="$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home"
  export PATH="$JAVA_HOME/bin:$(brew --prefix node@22)/bin:$PATH"
  java -version
  node --version
}

setup_openssl() {
  # Pinned vcpkg OpenSSL built for macOS 11, instead of the Homebrew
  # bottle whose minimum version tracks the runner OS. A restored
  # cache tree is verified against the content manifest the previous
  # release recorded inside it before it is reused.
  if [ -f "$OPENSSL_ROOT/lib/libssl.3.dylib" ]; then
    python3 scripts/ci/cache_manifest.py verify "$OPENSSL_ROOT"
  else
    git clone --filter=blob:none --no-checkout \
      https://github.com/microsoft/vcpkg.git "$VCPKG_ROOT"
    git -C "$VCPKG_ROOT" fetch --depth 1 origin "$VCPKG_REVISION"
    git -C "$VCPKG_ROOT" checkout "$VCPKG_REVISION"
    "$VCPKG_ROOT/bootstrap-vcpkg.sh" -disableMetrics
    MACOSX_DEPLOYMENT_TARGET=11.0 VCPKG_OSX_DEPLOYMENT_TARGET=11.0 \
      "$VCPKG_ROOT/vcpkg" install openssl:arm64-osx-dynamic
    python3 scripts/ci/cache_manifest.py write "$OPENSSL_ROOT"
  fi
}

rewrite_rpath() {
  # Point every bundled dylib reference at @rpath so the artifact
  # loads from wherever the consumer installed it, then ad-hoc sign:
  # install_name_tool invalidates the arm64 signature.
  local root="$1"
  shift
  for lib in "$@"; do
    if [ -f "$root/$lib" ]; then
      install_name_tool -id "@rpath/$lib" "$root/$lib"
    fi
  done
}

sign_binaries() {
  local root="$1"
  shift
  for binary in "$@"; do
    for lib in libssl.3.dylib libcrypto.3.dylib liblua5.5.dylib libaither_shim.dylib; do
      install_name_tool -change "$OPENSSL_ROOT/lib/$lib" "@rpath/$lib" \
        "$root/$binary" || true
    done
    codesign --force --sign - "$root/$binary"
  done
}

cmd_runtime() {
  setup_toolchain
  setup_openssl
  if [ -f native/.deps/lua-5.5.1/include/lua.h ] && \
      [ -f native/.deps/lua-5.5.1/liblua5.5.dylib ]; then
    python3 scripts/ci/cache_manifest.py verify native/.deps/lua-5.5.1
    echo "Reusing cached stock Lua 5.5.1 build"
  else
    bash native/scripts/setup_lua_macos.sh
    python3 scripts/ci/cache_manifest.py write native/.deps/lua-5.5.1
  fi
  cmake -S native -B build/native -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0 \
    -DAITHER_BUILD_JAVA_SDK=ON \
    -DOPENSSL_ROOT_DIR="$OPENSSL_ROOT" \
    -DLUA_INCLUDE_DIR:PATH="$PWD/native/.deps/lua-5.5.1/include" \
    -DLUA_LIBRARIES:FILEPATH="$PWD/native/.deps/lua-5.5.1/liblua5.5.dylib" \
    -DAITHER_LUA_RUNTIME_LIBRARY:FILEPATH="$PWD/native/.deps/lua-5.5.1/liblua5.5.dylib"
  cmake --build build/native
  ctest --test-dir build/native --output-on-failure

  cp "$OPENSSL_ROOT/lib/libssl.3.dylib" build/native/
  cp "$OPENSSL_ROOT/lib/libcrypto.3.dylib" build/native/
  cp "$OPENSSL_ROOT/share/openssl/copyright" build/native/OPENSSL-LICENSE.txt
  cp native/.deps/lua-5.5.1/liblua5.5.dylib build/native/
  rewrite_rpath build/native \
    libssl.3.dylib libcrypto.3.dylib liblua5.5.dylib \
    libaither_shim.dylib libaither_java.dylib
  sign_binaries build/native \
    libaither_java.dylib libaither_shim.dylib libssl.3.dylib \
    lua/aither/transport/_native.so lua/aither/fs/_native.so
  codesign --force --sign - build/native/liblua5.5.dylib \
    build/native/libcrypto.3.dylib

  # Stage the Java native layout the Maven bundle consumes as
  # native-macos-aarch64, flat files plus the Lua module tree.
  local java_native="$STAGE_DIR/java-native"
  mkdir -p "$java_native/lua/aither/transport" "$java_native/lua/aither/fs"
  cp build/native/libaither_java.dylib build/native/libaither_shim.dylib \
    build/native/liblua5.5.dylib build/native/libssl.3.dylib \
    build/native/libcrypto.3.dylib build/native/OPENSSL-LICENSE.txt \
    "$java_native/"
  cp build/native/lua/aither/transport/_native.so \
    "$java_native/lua/aither/transport/"
  cp build/native/lua/aither/fs/_native.so "$java_native/lua/aither/fs/"
  for file in \
    libaither_java.dylib libaither_shim.dylib liblua5.5.dylib \
    libssl.3.dylib libcrypto.3.dylib OPENSSL-LICENSE.txt \
    lua/aither/transport/_native.so lua/aither/fs/_native.so; do
    test -f "$java_native/$file" || {
      echo "Missing required macOS native library: $file" >&2
      exit 1
    }
  done
  otool -L "$java_native/lua/aither/transport/_native.so"
}

cmd_java() {
  setup_toolchain
  mkdir -p build/native-platforms/macos-aarch64
  cp -R "$STAGE_DIR/java-native/." build/native-platforms/macos-aarch64/
  mvn -B -f sdks/aither-java/build/pom.xml clean install -DskipTests
  java --enable-native-access=ALL-UNNAMED \
    -cp "sdks/aither-java/runtime/target/classes:sdks/aither-java/runtime/target/test-classes" \
    io.aither.sdk.runtime.JniBoundarySmokeTest
}

cmd_js() {
  setup_toolchain
  setup_openssl
  (cd sdks/aither-js && npm ci --ignore-scripts --omit=optional)
  (cd sdks/aither-js && npm run build:native)
  cmake --build build/native \
    --target aither_transport_native aither_fs_native

  cp "$OPENSSL_ROOT/lib/libssl.3.dylib" build/native/
  cp "$OPENSSL_ROOT/lib/libcrypto.3.dylib" build/native/
  rewrite_rpath build/native libssl.3.dylib libcrypto.3.dylib
  sign_binaries build/native \
    aither_napi.node libssl.3.dylib \
    lua/aither/transport/_native.so lua/aither/fs/_native.so
  codesign --force --sign - build/native/libcrypto.3.dylib
  otool -L build/native/aither_napi.node

  # Stage the npm platform package tree exactly as the GitHub
  # packaging workflow downloads it: package.json plus prebuilds/.
  local platform_root="$STAGE_DIR/npm-prebuild"
  local prebuilds="$platform_root/prebuilds"
  mkdir -p "$prebuilds/lua/aither/transport" "$prebuilds/lua/aither/fs"
  cp sdks/aither-js/platforms/darwin-arm64/package.json "$platform_root/"
  cp build/native/aither_napi.node "$prebuilds/"
  cp build/native/libaither_shim.dylib "$prebuilds/"
  cp native/.deps/lua-5.5.1/liblua5.5.dylib "$prebuilds/"
  cp build/native/lua/aither/transport/_native.so \
    "$prebuilds/lua/aither/transport/"
  cp build/native/lua/aither/fs/_native.so "$prebuilds/lua/aither/fs/"
  cp "$OPENSSL_ROOT/lib/libssl.3.dylib" "$prebuilds/"
  cp "$OPENSSL_ROOT/lib/libcrypto.3.dylib" "$prebuilds/"
  cp "$OPENSSL_ROOT/share/openssl/copyright" "$prebuilds/OPENSSL-LICENSE.txt"
  rewrite_rpath "$prebuilds" \
    libssl.3.dylib libcrypto.3.dylib liblua5.5.dylib libaither_shim.dylib
  sign_binaries "$prebuilds" \
    aither_napi.node libaither_shim.dylib libssl.3.dylib \
    lua/aither/transport/_native.so lua/aither/fs/_native.so
  codesign --force --sign - "$prebuilds/liblua5.5.dylib" \
    "$prebuilds/libcrypto.3.dylib"
  otool -L "$prebuilds/aither_napi.node"
  otool -L "$prebuilds/lua/aither/transport/_native.so"

  # Smoke the staged prebuild through the SDK sources, the same turn
  # the GitHub packaging workflow runs on the packed tarball.
  mkdir -p sdks/aither-js/platforms/darwin-arm64/prebuilds
  cp -R "$prebuilds/." sdks/aither-js/platforms/darwin-arm64/prebuilds/
  (cd sdks/aither-js && node --input-type=module -e "
    import { createRuntime, fakeProvider } from './sdk-js/index.js';
    const runtime = await createRuntime({
      chat: fakeProvider([{ content: 'smoke ok' }])
    });
    try {
      await runtime.start();
      const response = await runtime.chat([
        { role: 'user', content: 'ping' }
      ]);
      if (response.message.content !== 'smoke ok') {
        throw new Error('Unexpected smoke response: ' + JSON.stringify(response));
      }
      console.log('Staged darwin-arm64 prebuild chat turn ok.');
    } finally {
      await runtime.close();
    }
  ")
}

cmd_package() {
  local tag="${CIRCLE_TAG:-}"
  local commit="${CIRCLE_SHA1:-$(git rev-parse HEAD)}"
  if [ -z "$tag" ]; then
    echo "CIRCLE_TAG is required to package a release artifact." >&2
    exit 1
  fi
  test -d "$STAGE_DIR/java-native"
  test -d "$STAGE_DIR/npm-prebuild/prebuilds"
  printf '{\n  "tag": "%s",\n  "commit": "%s",\n  "platform": "darwin-arm64"\n}\n' \
    "$tag" "$commit" > "$STAGE_DIR/manifest.json"
  (cd "$STAGE_DIR" && find java-native npm-prebuild manifest.json \
    -type f -print0 | sort -z | xargs -0 shasum -a 256 > SHA256SUMS.txt)
  mkdir -p build/circleci-artifacts
  tar -czf build/circleci-artifacts/aither-darwin-arm64.tar.gz \
    -C build darwin-artifact
  (cd build/circleci-artifacts && \
    shasum -a 256 aither-darwin-arm64.tar.gz \
      > aither-darwin-arm64.tar.gz.sha256)
  ls -lh build/circleci-artifacts/
  cat build/circleci-artifacts/aither-darwin-arm64.tar.gz.sha256
}

case "${1:-}" in
  runtime) cmd_runtime ;;
  java) cmd_java ;;
  js) cmd_js ;;
  package) cmd_package ;;
  *)
    echo "Usage: $0 {runtime|java|js|package}" >&2
    exit 2
    ;;
esac
