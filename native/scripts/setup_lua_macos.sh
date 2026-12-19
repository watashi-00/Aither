#!/usr/bin/env bash
# Builds the pinned Lua 5.5.1 runtime for macOS arm64 as a dylib whose
# install name is @rpath/liblua5.5.dylib, so SDK bundles resolve it next
# to the shim instead of through an absolute build-machine path.
set -euo pipefail

script_directory="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dependency_root="${script_directory}/../.deps/lua-5.5.1"
build_root="$(mktemp -d "${TMPDIR:-/tmp}/aither-lua-5.5.1.XXXXXX")"
trap 'rm -rf "${build_root}"' EXIT
archive_path="${build_root}/lua-5.5.1.tar.gz"
source_directory="${build_root}/lua-5.5.1"
archive_sha256="1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce"
deployment_target="${MACOSX_DEPLOYMENT_TARGET:-11.0}"
export MACOSX_DEPLOYMENT_TARGET="${deployment_target}"

mkdir -p "${build_root}" "${dependency_root}/include"
curl --location --fail --silent --show-error \
    --output "${archive_path}" \
    "https://www.lua.org/ftp/lua-5.5.1.tar.gz"
echo "${archive_sha256}  ${archive_path}" | shasum -a 256 --check

tar --extract --gzip --file "${archive_path}" --directory "${build_root}"

make --directory "${source_directory}" macosx \
    "MYCFLAGS=-fPIC -mmacosx-version-min=${deployment_target}" \
    "MYLDFLAGS=-mmacosx-version-min=${deployment_target}"
cp "${source_directory}/src/lua" "${dependency_root}/lua"

# Link the extracted objects explicitly: ld drops unreferenced members
# of a static archive when building a dylib, which would produce an
# empty Lua runtime.
shared_object_directory="${build_root}/shared-objects"
mkdir -p "${shared_object_directory}"
(
    cd "${shared_object_directory}"
    ar -x "${source_directory}/src/liblua.a"
    "${CC:-cc}" -dynamiclib \
        -mmacosx-version-min="${deployment_target}" \
        -install_name "@rpath/liblua5.5.dylib" \
        -compatibility_version 5.5 -current_version 5.5.1 \
        -o "${dependency_root}/liblua5.5.dylib" \
        ./*.o -lm
)

for header in lua.h luaconf.h lauxlib.h lualib.h; do
    cp "${source_directory}/src/${header}" "${dependency_root}/include/${header}"
done

printf 'Lua 5.5.1 macOS shared runtime is ready in %s\n' "${dependency_root}"
