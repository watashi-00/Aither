#!/usr/bin/env bash
set -euo pipefail

script_directory="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dependency_root="${script_directory}/../.deps/lua-5.5.1"
build_root="$(mktemp -d "${TMPDIR:-/tmp}/aither-lua-5.5.1.XXXXXX")"
trap 'rm -rf "${build_root}"' EXIT
archive_path="${build_root}/lua-5.5.1.tar.gz"
source_directory="${build_root}/lua-5.5.1"
shared_object_directory="${build_root}/shared-objects"
archive_sha256="1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce"
lua_my_cflags="${LUA_MY_CFLAGS:--fPIC}"
lua_my_ldflags_value="${LUA_MY_LDFLAGS:-}"
compiler_command=("${CC:-cc}")
if [[ -n "${lua_my_ldflags_value//[[:space:]]/}" ]]; then
    read -r -a lua_my_ldflags <<< "${lua_my_ldflags_value}"
    compiler_command+=("${lua_my_ldflags[@]}")
fi

mkdir -p "${build_root}" "${dependency_root}/include"
curl --location --fail --silent --show-error \
    --output "${archive_path}" \
    "https://www.lua.org/ftp/lua-5.5.1.tar.gz"
echo "${archive_sha256}  ${archive_path}" | sha256sum --check

tar --extract --gzip --file "${archive_path}" --directory "${build_root}"

make --directory "${source_directory}" linux \
    "MYCFLAGS=${lua_my_cflags}" \
    "MYLDFLAGS=${lua_my_ldflags_value}"
cp "${source_directory}/src/lua" "${dependency_root}/lua"

mkdir -p "${shared_object_directory}"
(
    cd "${shared_object_directory}"
    ar -x "${source_directory}/src/liblua.a"
    "${compiler_command[@]}" -shared -Wl,-soname,liblua5.5.so.0 \
        -o "${dependency_root}/liblua5.5.so.0" ./*.o -lm -ldl
)

for header in lua.h luaconf.h lauxlib.h lualib.h; do
    cp "${source_directory}/src/${header}" "${dependency_root}/include/${header}"
done

printf 'Lua 5.5.1 Linux shared runtime is ready in %s\n' "${dependency_root}"
