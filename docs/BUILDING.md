# Building Aither from source

Build from source when developing the Lua Runtime, native C transport/C Shim,
or language bindings. Applications using the published Java or JavaScript SDKs
do not need these tools; their packages include the supported native runtime
artifacts.

## Platform builds

`native/platforms.json` is the registry of native platform builds:
`published` platforms ship in the npm/Maven packages (Linux x64, Linux
ARM64, Windows x64, macOS arm64), `packages` platforms are built only as
downloadable artifacts, `planned` platforms have no build yet, and
`unsupported` platforms are deliberately not built (macOS Intel).

## Native Runtime prerequisites

The native project requires Lua 5.5 or newer and OpenSSL 1.1.1 or newer.
Helpers prepare Lua 5.5.1 development files when they are not already
available.

Lua sources come from the project fork at
<https://github.com/watashi-00/umbra>, pinned to commit
`7579fc9d7ed90240487251dfb69168f8e64e9294`, which is the exact upstream
v5.5.1 commit. The fork carries no language changes; it exists so
measured, optional optimizations can land there later without becoming a
requirement to run Aither, and stock Lua 5.5 or newer stays supported.
The setup scripts fetch that commit and verify the checkout matches it.
The same commit exists in the official repository, so building from
upstream sources is one environment variable away:

```bash
AITHER_LUA_SOURCE_URL=https://github.com/lua/lua.git \
  bash native/scripts/setup_lua_linux.sh
```

The official release tarball remains available at
<https://www.lua.org/ftp/lua-5.5.1.tar.gz> with SHA-256
`1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce` for
anyone who prefers to prepare the development files from it directly.

Required tools:

- CMake 3.20 or newer and Ninja.
- Git and network access on the first full-suite run to bootstrap the pinned
  vcpkg checkout and OpenSSL dependency in `native/.deps/vcpkg`.
- A C99-compatible compiler and the platform thread libraries. Windows full
  tests use Visual Studio 2022 C++ x64 Build Tools with `cl` and the pinned
  vcpkg/OpenSSL toolchain prepared by the test script.
- Lua 5.5.1 development headers and runtime library.
- OpenSSL 1.1.1 or newer development libraries for manual native builds.
- JDK 17 or newer, Maven, Python 3, and pip for the full repository test suite.

On Windows, `setup_lua_dev.ps1` builds `lua55.dll`, its import library, and
`lua.exe` from the pinned fork sources with MSVC x64, so it needs a Visual
Studio Developer PowerShell with the x64 C++ tools on `PATH`. On Linux and
macOS, the Lua setup scripts use `git` and the C compiler.

## Build the native Runtime

Windows (PowerShell): the repository's validated Windows build prepares Lua
and pinned OpenSSL, configures CMake with Visual Studio `cl` and vcpkg, then
runs the full local suite:

```powershell
.\scripts\test-all.ps1
```

For a manual Windows native or JavaScript SDK build, use the complete
[JavaScript SDK build-from-source instructions](../sdks/aither-js/README.md#build-from-source),
which include the required vcpkg, OpenSSL, Lua, and CMake configuration.

Linux (Bash):

```bash
bash native/scripts/setup_lua_linux.sh
export PATH="$PWD/native/.deps/lua-5.5.1:$PATH"
cmake -S native -B build/native -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DLUA_INCLUDE_DIR:PATH="$PWD/native/.deps/lua-5.5.1/include" \
  -DLUA_LIBRARY:FILEPATH="$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0" \
  -DAITHER_LUA_RUNTIME_LIBRARY:FILEPATH="$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0"
cmake --build build/native --parallel
```

## Run Lua from the source tree

Run these commands from the repository root.

Windows (PowerShell):

```powershell
$env:PATH = "$PWD\build\native;$env:PATH"
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
$env:LUA_CPATH = ".\build\native\lua\?.dll;;"
lua -e "local Aither = require('aither'); print('Aither loaded successfully')"
```

Linux (Bash):

```bash
export LUA_PATH="$PWD/src/?.lua;$PWD/src/?/init.lua;;"
export LUA_CPATH="$PWD/build/native/lua/?.so;;"
export LD_LIBRARY_PATH="$PWD/build/native${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
lua -e "local Aither = require('aither'); print('Aither loaded successfully')"
```

## Run individual Lua tests

Lua tests import fixtures from `tests/` (for example
`fixtures.lua.memory_vector_store`), so `LUA_PATH` needs both `src/` and
`tests/`. With only `src/` on the path, three test files fail on missing
fixture modules even though the code under test is fine. The suite runner
(`scripts/run-lua-tests.sh`) sets the path itself; for a single file, set
it explicitly. From the repository root, after building the native Runtime:

Linux (Bash):

```bash
export LUA_PATH="$PWD/src/?.lua;$PWD/src/?/init.lua;$PWD/tests/?.lua;$PWD/tests/?/init.lua;;"
export LUA_CPATH="$PWD/build/native/lua/?.so;;"
export LD_LIBRARY_PATH="$PWD/build/native${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
lua tests/runtime/lua/retrieval/retrieval_test.lua
```

Windows (PowerShell):

```powershell
$env:PATH = "$PWD\build\native;$env:PATH"
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;.\tests\?.lua;.\tests\?\init.lua;;"
$env:LUA_CPATH = ".\build\native\lua\?.dll;;"
lua tests\runtime\lua\retrieval\retrieval_test.lua
```

## Run the full test suite

The test scripts remove and recreate only `build/native`,
`build/embedding-benchmark`, and the Java SDK's Maven `target` directories.
They preserve benchmark results and cached Lua/vcpkg development files in
`native/.deps/`, and they preserve an existing Node-API addon
(`build/native/aither_napi.node` from `npm run build:native`) across the
clean, since the suite does not rebuild it. On first run, they bootstrap the repository-pinned vcpkg
checkout and install OpenSSL; later runs reuse that cache.

Windows (PowerShell):

```powershell
.\scripts\test-all.ps1
```

Linux (Bash):

```bash
bash ./scripts/test-all.sh
```

Both scripts build the native runtime and language bindings, build benchmark
hosts, run Lua, native, service/client, and binding integration tests, and test
the Java quickstart. The Windows script also runs GPU-free benchmark integration
tests; Linux skips those because their native helper expects Windows DLLs.
Neither script runs GPU-backed benchmark workloads. Docker/Compose is required
only for container workflows and service validation; Ollama is required only
for live-provider examples.

The JavaScript SDK, JavaScript quickstart, and React quickstart UI use separate
validation commands. See [Contributing](../CONTRIBUTING.md#development-setup)
and the [JavaScript SDK guide](../sdks/aither-js/README.md#build-from-source).
