# Building Aither from source

Build from source when developing the Lua Runtime, native C transport/C Shim,
or language bindings. Applications using the published Java or JavaScript SDKs
do not need these tools; their packages include the supported native runtime
artifacts.

## Native Runtime prerequisites

The native project requires Lua 5.5 or newer and OpenSSL 1.1.1 or newer.
Helpers prepare Lua 5.5.1 development files when they are not already
available.

Required tools:

- CMake 3.20 or newer and Ninja.
- Git and network access on the first full-suite run to bootstrap the pinned
  vcpkg checkout and OpenSSL dependency in `native/.deps/vcpkg`.
- A C99-compatible compiler and the platform thread libraries. Windows full
  tests use Visual Studio 2022 C++ x64 Build Tools; manual builds may use
  `clang-cl`.
- Lua 5.5.1 development headers and runtime library.
- OpenSSL 1.1.1 or newer development libraries for manual native builds.
- JDK 17 or newer, Maven, Python 3, and pip for the full repository test suite.

On Windows, `setup_lua_dev.ps1` also needs `lua.exe` with `lua55.dll`, LLVM's
`llvm-readobj`, and `llvm-dlltool` on `PATH`. On Linux, the Lua setup script
uses `curl`, `sha256sum`, `tar`, `make`, and `ar`.

## Build the native Runtime

Windows (PowerShell):

```powershell
.\native\scripts\setup_lua_dev.ps1
cmake -S .\native -B .\build\native -G Ninja `
  -DCMAKE_C_COMPILER=clang-cl `
  -DLUA_INCLUDE_DIR="$PWD\native\.deps\lua-5.5.1\include" `
  -DLUA_LIBRARIES="$PWD\native\.deps\lua-5.5.1\lua55.lib"
cmake --build .\build\native
```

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

## Run the full test suite

The test scripts remove and recreate only `build/native`,
`build/embedding-benchmark`, and the Java SDK's Maven `target` directories.
They preserve benchmark results and cached Lua/vcpkg development files in
`native/.deps/`. On first run, they bootstrap the repository-pinned vcpkg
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
hosts, and run Lua, native, service/client, and binding integration tests. The
Windows script also runs GPU-free benchmark integration tests; Linux skips
those because their native helper expects Windows DLLs. Neither script runs
GPU-backed benchmark workloads. Docker/Compose is required only for container
workflows and service validation; Ollama is required only for live-provider
examples.

For JavaScript SDK native builds and runtime-specific tests, see the
[JavaScript SDK guide](../sdks/aither-js/README.md#build-from-source).
