#!/usr/bin/env bash
set -Eeuo pipefail

script_directory="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "${script_directory}/.." && pwd)"
cd "${repo_root}"

if [[ "$(uname -s)" != Linux* ]]; then
    echo "This script currently supports Linux; use scripts/test-all.ps1 on Windows." >&2
    exit 2
fi

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "Required command not found: $1" >&2
        exit 127
    fi
}

for command_name in cmake ninja java javac mvn lua ctest python3 git; do
    require_command "${command_name}"
done

if [[ -z "${JAVA_HOME:-}" ]]; then
    javac_path="$(readlink -f "$(command -v javac)")"
    export JAVA_HOME="$(dirname "$(dirname "${javac_path}")")"
fi

lua_dependency_root="${repo_root}/native/.deps/lua-5.5.1"
lua_include="${lua_dependency_root}/include"
lua_runtime="${lua_dependency_root}/liblua5.5.so.0"
if [[ ! -f "${lua_include}/lua.h" || ! -f "${lua_runtime}" ]]; then
    echo "Preparing Lua 5.5.1 development files..."
    bash native/scripts/setup_lua_linux.sh
fi
# The native modules are built against Lua 5.5, so the Lua test suite and
# the Python integration tests must run the prepared interpreter, not a
# system lua of another version that happens to be on PATH.
export PATH="${lua_dependency_root}:${PATH}"

vcpkg_revision="0e54c56a29db185d784a3afeb864b8ca822c1866"
vcpkg_root="${repo_root}/native/.deps/vcpkg"
if [[ ! -d "${vcpkg_root}/.git" ]]; then
    if [[ -e "${vcpkg_root}" ]]; then
        echo "The vcpkg cache exists but is not a Git checkout: ${vcpkg_root}" >&2
        exit 1
    fi
    echo "Cloning the pinned vcpkg checkout..."
    git clone --filter=blob:none --no-checkout \
        https://github.com/microsoft/vcpkg.git "${vcpkg_root}"
    git -C "${vcpkg_root}" fetch --depth 1 origin "${vcpkg_revision}"
fi
git -C "${vcpkg_root}" checkout "${vcpkg_revision}"
if [[ ! -x "${vcpkg_root}/vcpkg" ]]; then
    echo "Bootstrapping vcpkg..."
    "${vcpkg_root}/bootstrap-vcpkg.sh" -disableMetrics
fi
echo "Preparing pinned OpenSSL development files..."
"${vcpkg_root}/vcpkg" install "openssl[tools]:x64-linux"
export VCPKG_ROOT="${vcpkg_root}"
openssl_tools="${vcpkg_root}/installed/x64-linux/tools/openssl"
export OPENSSL_EXECUTABLE="${openssl_tools}/openssl"
export OPENSSL_BIN_DIR="${openssl_tools}"
if [[ ! -x "${OPENSSL_EXECUTABLE}" ]]; then
    echo "vcpkg did not install the OpenSSL test executable: ${OPENSSL_EXECUTABLE}" >&2
    exit 1
fi
export PATH="${openssl_tools}:${PATH}"

native_build="${repo_root}/build/native"
benchmark_build="${repo_root}/build/embedding-benchmark"
java_target="${repo_root}/sdks/aither-java/runtime/target"
# The Node-API addon (npm run build:native) shares build/native but is not
# rebuilt by this script; preserve it across the clean so switching between
# Java/core and JavaScript SDK work does not break the addon.
node_addon="${native_build}/aither_napi.node"
preserved_addon=""
restore_preserved_addon() {
    # Runs on EXIT too, so a failed native build does not delete the addon.
    if [[ -n "${preserved_addon}" && -f "${preserved_addon}" ]]; then
        mkdir -p -- "$(dirname -- "${node_addon}")"
        cp -- "${preserved_addon}" "${node_addon}"
        rm -f -- "${preserved_addon}"
        echo "Preserved the existing Node-API addon: ${node_addon}"
    fi
}
if [[ -f "${node_addon}" ]]; then
    preserved_addon="$(mktemp "${TMPDIR:-/tmp}/aither-napi-XXXXXX")"
    cp -- "${node_addon}" "${preserved_addon}"
    trap restore_preserved_addon EXIT
fi
rm -rf -- "${native_build}" "${benchmark_build}" "${java_target}"

echo "Configuring and building native runtime and Java/JNI libraries..."
cmake -S native -B build/native -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="${vcpkg_root}/scripts/buildsystems/vcpkg.cmake" \
    -DVCPKG_TARGET_TRIPLET=x64-linux \
    -DAITHER_BUILD_JAVA_SDK=ON \
    -DLUA_INCLUDE_DIR:PATH="${lua_include}" \
    -DLUA_LIBRARY:FILEPATH="${lua_runtime}" \
    -DAITHER_LUA_RUNTIME_LIBRARY:FILEPATH="${lua_runtime}"
cmake --build build/native --parallel

restore_preserved_addon

required_native_files=(
    "libaither_java.so"
    "libaither_shim.so"
    "liblua5.5.so.0"
    "lua/aither/transport/_native.so"
    "lua/aither/fs/_native.so"
)
for relative_path in "${required_native_files[@]}"; do
    if [[ ! -f "${native_build}/${relative_path}" ]]; then
        echo "Native build did not produce required artifact: ${native_build}/${relative_path}" >&2
        exit 1
    fi
done

export LUA_PATH="${repo_root}/src/?.lua;${repo_root}/src/?/init.lua;${repo_root}/tests/?.lua;${repo_root}/tests/?/init.lua;;"
export LUA_CPATH="${native_build}/lua/?.so;;"
export LD_LIBRARY_PATH="${native_build}:${vcpkg_root}/installed/x64-linux/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

ctest_listing="$(ctest --test-dir "${native_build}" -N)"
printf '%s\n' "${ctest_listing}"
if [[ "${ctest_listing}" == *"Total Tests: 0"* ]]; then
    echo "No native CTest tests are registered in the current CMake sources."
else
    ctest --test-dir "${native_build}" --output-on-failure
fi

bash scripts/run-lua-tests.sh

echo "Running native worker-pool integration tests against a local fake provider..."
export PYTHONDONTWRITEBYTECODE=1
python3 -m unittest tests.integration.python.worker_pool_integration_test
echo "Running standalone service process integration test..."
python3 -m unittest tests.integration.python.service_process_test
echo "Running native TLS integration test..."
python3 -m unittest tests.integration.python.native_tls_integration_test

echo "Building benchmark host executables..."
cmake -S benchmarks -B build/embedding-benchmark -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DAITHER_NATIVE_DIR="${native_build}"
cmake --build build/embedding-benchmark --parallel

echo "Packaging Java SDK and running JNI smoke test..."
mvn -B -f sdks/aither-java/build/pom.xml clean install
echo "Testing the Java consumer quickstart..."
# The quickstart pom pins the published release; override it so
# this proves the packaged SDK from this tree.
mvn -B -f examples/quickstart/java/pom.xml \
    -Daither.version="$(cat VERSION)" test
java --enable-native-access=ALL-UNNAMED \
    -cp "sdks/aither-java/runtime/target/classes:sdks/aither-java/runtime/target/test-classes" \
    io.aither.sdk.runtime.JniBoundarySmokeTest
mvn -B -f sdks/aither-java/service-client/pom.xml dependency:build-classpath \
    -Dmdep.includeScope=test \
    -Dmdep.outputFile=target/test-classpath.txt
java --enable-native-access=ALL-UNNAMED \
    -cp "sdks/aither-java/service-client/target/classes:sdks/aither-java/service-client/target/test-classes:sdks/aither-java/runtime/target/classes:$(<sdks/aither-java/service-client/target/test-classpath.txt)" \
    io.aither.sdk.client.AitherClientSmokeTest

echo "Skipping Python benchmark integration tests: their native-host helper currently expects Windows DLL outputs."
echo "No GPU-backed benchmark workloads are run by this test script."
echo "All configured Linux test and build steps passed."
