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

for command_name in cmake ninja java javac mvn lua ctest python3; do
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

native_build="${repo_root}/build/native"
benchmark_build="${repo_root}/build/embedding-benchmark"
java_target="${repo_root}/sdks/java/target"
rm -rf -- "${native_build}" "${benchmark_build}" "${java_target}"

echo "Configuring and building native runtime and Java/JNI libraries..."
cmake -S native -B build/native -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DAITHER_BUILD_JAVA_SDK=ON \
    -DLUA_INCLUDE_DIR:PATH="${lua_include}" \
    -DLUA_LIBRARY:FILEPATH="${lua_runtime}" \
    -DAITHER_LUA_RUNTIME_LIBRARY:FILEPATH="${lua_runtime}"
cmake --build build/native --parallel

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

export LUA_PATH="${repo_root}/src/?.lua;${repo_root}/src/?/init.lua;;"
export LUA_CPATH="${native_build}/lua/?.so;;"
export LD_LIBRARY_PATH="${native_build}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

ctest_listing="$(ctest --test-dir "${native_build}" -N)"
printf '%s\n' "${ctest_listing}"
if [[ "${ctest_listing}" == *"Total Tests: 0"* ]]; then
    echo "No native CTest tests are registered in the current CMake sources."
else
    ctest --test-dir "${native_build}" --output-on-failure
fi

lua_tests=(
    "src/tests/runtime_test.lua"
    "src/tests/chat_stream_test.lua"
    "src/tests/scheduler_test.lua"
    "src/tests/runtime_concurrency_test.lua"
)
for test in "${lua_tests[@]}"; do
    echo "Running ${test}..."
    lua "${test}"
done

echo "Running native worker-pool integration tests against a local fake provider..."
export PYTHONDONTWRITEBYTECODE=1
python3 -m unittest src.tests.worker_pool_integration_test

echo "Building benchmark host executables..."
cmake -S benchmarks -B build/embedding-benchmark -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DAITHER_NATIVE_DIR="${native_build}"
cmake --build build/embedding-benchmark --parallel

echo "Packaging Java SDK and running JNI smoke test..."
mvn -B -f sdks/java/pom.xml clean package
mkdir -p sdks/java/target/example-classes
javac -cp sdks/java/target/classes \
    -d sdks/java/target/example-classes \
    sdks/java/examples/io/aither/sdk/ChatExample.java \
    sdks/java/examples/io/aither/sdk/EmbeddingExample.java \
    sdks/java/examples/io/aither/sdk/AitheronExample.java
java -cp "sdks/java/target/classes:sdks/java/target/test-classes" \
    io.aither.sdk.JniBoundarySmokeTest

echo "Skipping Python benchmark integration tests: their native-host helper currently expects Windows DLL outputs."
echo "No GPU-backed benchmark workloads are run by this test script."
echo "All configured Linux test and build steps passed."
