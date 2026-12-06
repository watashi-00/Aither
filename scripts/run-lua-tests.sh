#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

lua_tests=(src/tests/*_test.lua)
if ((${#lua_tests[@]} == 0)); then
    echo "No Lua test files found in src/tests." >&2
    exit 1
fi

for test in "${lua_tests[@]}"; do
    # The worker-pool test is launched by its Python integration harness.
    if [[ "$test" == "src/tests/worker_pool_integration_test.lua" ]]; then
        continue
    fi

    echo "Running ${test}..."
    lua "${test}"
done
