#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

# Lua tests import fixtures from tests/ (for example
# fixtures.lua.memory_vector_store), so both src/ and tests/ must be on
# LUA_PATH. Set it here so the suite behaves the same without depending on
# the caller exporting it first.
export LUA_PATH="${repo_root}/src/?.lua;${repo_root}/src/?/init.lua;${repo_root}/tests/?.lua;${repo_root}/tests/?/init.lua;;"

mapfile -t lua_tests < <(find tests/runtime/lua -type f -name '*_test.lua' -print | sort)
if ((${#lua_tests[@]} == 0)); then
    echo "No Lua test files found in tests/runtime/lua." >&2
    exit 1
fi

for test in "${lua_tests[@]}"; do
    echo "Running ${test}..."
    lua "${test}"
done
