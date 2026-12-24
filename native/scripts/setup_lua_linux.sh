#!/usr/bin/env bash
set -euo pipefail

script_directory="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dependency_root="${script_directory}/../.deps/lua-5.5.1"
build_root="$(mktemp -d "${TMPDIR:-/tmp}/aither-lua-5.5.1.XXXXXX")"
trap 'rm -rf "${build_root}"' EXIT
source_directory="${build_root}/lua"
object_directory="${build_root}/objects"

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

lua_my_cflags="${LUA_MY_CFLAGS:--fPIC}"
lua_my_ldflags_value="${LUA_MY_LDFLAGS:-}"
compiler_command=("${CC:-cc}")
if [[ -n "${lua_my_ldflags_value//[[:space:]]/}" ]]; then
    read -r -a lua_my_ldflags <<< "${lua_my_ldflags_value}"
    compiler_command+=("${lua_my_ldflags[@]}")
fi
read -r -a lua_my_cflags_list <<< "${lua_my_cflags}"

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
# linux target: gcc -std=gnu99, -O2 -Wall -Wextra -DLUA_USE_LINUX, plus
# MYCFLAGS. ltests.o is development-only and stays out, matching the
# release archive.
lua_objects=(
    lapi lcode lctype ldebug ldo ldump lfunc lgc llex lmem lobject
    lopcodes lparser lstate lstring ltable ltm lundump lvm lzio
    lauxlib lbaselib lcorolib ldblib liolib lmathlib loadlib loslib
    lstrlib ltablib lutf8lib linit
)
for object in "${lua_objects[@]}" lua; do
    gcc -std=gnu99 -O2 -Wall -Wextra -DLUA_USE_LINUX \
        "${lua_my_cflags_list[@]}" \
        -c "${source_directory}/${object}.c" \
        -o "${object_directory}/${object}.o"
done

library_objects=()
for object in "${lua_objects[@]}"; do
    library_objects+=("${object_directory}/${object}.o")
done

lua_link_command=(gcc -o "${dependency_root}/lua")
if [[ -n "${lua_my_ldflags_value//[[:space:]]/}" ]]; then
    lua_link_command+=("${lua_my_ldflags[@]}")
fi
lua_link_command+=(
    "${object_directory}/lua.o" "${library_objects[@]}" -Wl,-E -ldl -lm
)
"${lua_link_command[@]}"

"${compiler_command[@]}" -shared -Wl,-soname,liblua5.5.so.0 \
    -o "${dependency_root}/liblua5.5.so.0" "${library_objects[@]}" -lm -ldl

for header in lua.h luaconf.h lauxlib.h lualib.h; do
    cp "${source_directory}/${header}" "${dependency_root}/include/${header}"
done

printf 'Lua 5.5.1 Linux shared runtime is ready in %s\n' "${dependency_root}"
