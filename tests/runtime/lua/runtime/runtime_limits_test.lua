local Aither = require("aither")

local runtime = Aither.new({
    debug = false,
    timeout = 1
})
assert(runtime.config.limits.max_memory_bytes == 64 * 1024 * 1024)
assert(runtime.config.limits.max_instructions_per_call == 10000000)

local configured_runtime = Aither.new({
    debug = false,
    timeout = 1,
    limits = {
        max_memory_bytes = 8 * 1024 * 1024,
        max_instructions_per_call = 250000
    }
})
assert(configured_runtime.config.limits.max_memory_bytes == 8 * 1024 * 1024)
assert(configured_runtime.config.limits.max_instructions_per_call == 250000)

for _, invalid_limits in ipairs({
    "invalid",
    { max_memory_bytes = -1 },
    { max_memory_bytes = "1024" },
    { max_memory_bytes = 0 },
    { max_instructions_per_call = -1 },
    { max_instructions_per_call = "1000" },
    { max_instructions_per_call = 0 },
    { max_instructions_per_call = math.huge },
    { unsupported = 1 }
}) do
    local ok, err = pcall(function()
        Aither.new({
            debug = false,
            timeout = 1,
            limits = invalid_limits
        })
    end)
    assert(not ok, "invalid limits were accepted")
    assert(tostring(err):find("limits", 1, true), tostring(err))
end

print("Runtime limit configuration tests passed")
