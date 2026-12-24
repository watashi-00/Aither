#!/usr/bin/env bash
# Builds the pinned Lua 5.5.1 runtime for macOS arm64 as a dylib whose
# install name is @rpath/liblua5.5.dylib, so SDK bundles resolve it next
# to the shim instead of through an absolute build-machine path.
set -euo pipefail

script_directory="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dependency_root="${script_directory}/../.deps/lua-5.5.1"
build_root="$(mktemp -d "${TMPDIR:-/tmp}/aither-lua-5.5.1.XXXXXX")"
trap 'rm -rf "${build_root}"' EXIT
source_directory="${build_root}/lua"
object_directory="${build_root}/objects"
deployment_target="${MACOSX_DEPLOYMENT_TARGET:-11.0}"
export MACOSX_DEPLOYMENT_TARGET="${deployment_target}"

# Lua sources come from the project fork, pinned to the exact upstream
# v5.5.1 commit. The fork carries no language changes yet; it exists so
# measured, optional optimizations can land there later without making
# them a requirement to run Aither. The same commit exists upstream, so
# AITHER_LUA_SOURCE_URL=https://github.com/lua/lua.git builds from the
# official repository with identical sources. The official release
# tarball is https://www.lua.org/ftp/lua-5.5.1.tar.gz with SHA-256
# 1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce.
lua_commit="7579fc9d7ed90240487251dfb69168f8e64e9294"
lua_source_url="${AITHER_LUA_SOURCE_URL:-https://github.com/watashi-00/umbra.git}"

mkdir -p "${build_root}" "${dependency_root}/include" "${object_directory}"
git init --quiet "${source_directory}"
git -C "${source_directory}" remote add origin "${lua_source_url}"
git -C "${source_directory}" fetch --quiet --depth 1 origin "${lua_commit}"
git -C "${source_directory}" checkout --quiet FETCH_HEAD
fetched_commit="$(git -C "${source_directory}" rev-parse HEAD)"
if [[ "${fetched_commit}" != "${lua_commit}" ]]; then
    printf 'Lua source commit mismatch: expected %s, got %s\n' \
        "${lua_commit}" "${fetched_commit}" >&2
    exit 1
fi

# The fork keeps the flat development layout, so compile the same object
# list with the same flags the official release Makefile uses for its
# macosx target: -O2 -Wall -Wextra -DLUA_USE_MACOSX, plus MYCFLAGS.
# ltests.o is development-only and stays out, matching the release
# archive.
lua_objects=(
    lapi lcode lctype ldebug ldo ldump lfunc lgc llex lmem lobject
    lopcodes lparser lstate lstring ltable ltm lundump lvm lzio
    lauxlib lbaselib lcorolib ldblib liolib lmathlib loadlib loslib
    lstrlib ltablib lutf8lib linit
)
for object in "${lua_objects[@]}" lua; do
    "${CC:-cc}" -std=gnu99 -O2 -Wall -Wextra -DLUA_USE_MACOSX \
        -fPIC "-mmacosx-version-min=${deployment_target}" \
        -c "${source_directory}/${object}.c" \
        -o "${object_directory}/${object}.o"
done

library_objects=()
for object in "${lua_objects[@]}"; do
    library_objects+=("${object_directory}/${object}.o")
done

"${CC:-cc}" -o "${dependency_root}/lua" \
    "-mmacosx-version-min=${deployment_target}" \
    "${object_directory}/lua.o" "${library_objects[@]}" \
    -lm -lreadline

# Link the objects explicitly: ld drops unreferenced members of a static
# archive when building a dylib, which would produce an empty Lua
# runtime.
"${CC:-cc}" -dynamiclib \
    "-mmacosx-version-min=${deployment_target}" \
    -install_name "@rpath/liblua5.5.dylib" \
    -compatibility_version 5.5 -current_version 5.5.1 \
    -o "${dependency_root}/liblua5.5.dylib" \
    "${library_objects[@]}" -lm

for header in lua.h luaconf.h lauxlib.h lualib.h; do
    cp "${source_directory}/${header}" "${dependency_root}/include/${header}"
done

printf 'Lua 5.5.1 macOS shared runtime is ready in %s\n' "${dependency_root}"
