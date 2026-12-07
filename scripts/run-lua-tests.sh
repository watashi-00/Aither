#!/usr/bin/env bash
set -euo pipefail

mapfile -t lua_tests < <(find tests/runtime/lua -type f -name '*_test.lua' -print | sort)
if ((${#lua_tests[@]} == 0)); then
    echo "No Lua test files found in tests/runtime/lua." >&2
    exit 1
fi

for test in "${lua_tests[@]}"; do
    echo "Running ${test}..."
    lua "${test}"
done
