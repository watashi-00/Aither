local Aither = require("aither")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

local provider = {
    embed = function(_, input, options)
        assert(input == "hello")
        assert(options.timeout == 3)
        return {
            vector = { 0.1, 0.2, 0.3 },
            model = "fake-embeddings-v1"
        }
    end
}

local runtime = Aither.new({
    max_agents = 10,
    debug = false,
    timeout = 3,
    embedding_provider = provider
})

assert(runtime:status() == "CREATED")
assert_error(function() runtime:embed("hello") end, "RUNNING")

runtime:start()
assert(runtime:status() == "RUNNING")

local result = runtime:embed("hello")
assert(result.model == "fake-embeddings-v1")
assert(result.dimensions == 3)
assert(#result.vector == 3)

assert_error(function() runtime:embed("  ") end, "non-empty string")

runtime:stop()
assert(runtime:status() == "STOPPED")
assert_error(function() runtime:embed("hello") end, "RUNNING")

local no_provider = Aither.new({
    max_agents = 1,
    debug = false,
    timeout = 1
})
no_provider:start()
assert_error(function() no_provider:embed("hello") end, "No embedding provider")

assert_error(function()
    Aither.new({ max_agents = 0, debug = false, timeout = 1 })
end, "max_agents")

local invalid_provider = {
    embed = function()
        return {
            vector = { 0.1, [3] = 0.3 },
            model = "invalid-vector"
        }
    end
}
local invalid_runtime = Aither.new({
    max_agents = 1,
    debug = false,
    timeout = 1,
    embedding_provider = invalid_provider
})
invalid_runtime:start()
assert_error(function() invalid_runtime:embed("hello") end, "invalid vector shape")

print("runtime tests passed")

