#!/usr/bin/env lua
--[[
Agent loop overhead benchmark -- direct Lua Runtime path.

Compares the first-class agent loop against direct chat calls with a
synthetic provider that answers immediately, so the measured time is
Runtime orchestration only: no network, no model inference, no host
tool dispatch. Two shapes are measured:

    no tools    one provider call, final answer
    tool loop   three Lua tool steps, then the final answer

Usage:
    lua benchmarks/aither/agent_loop_overhead.lua [iterations]

Each workload runs a warmup plus five timed rounds; the reported
value is the median per-operation time across rounds. Run from the
repository root with LUA_PATH/LUA_CPATH set like the Lua test suite.
]]
local Aither = require("aither")

local iterations = tonumber(arg and arg[1]) or 2000
assert(iterations > 0, "iterations must be positive")
local warmup = math.min(200, iterations)
local rounds = 5

local function synthetic_provider(tool_steps)
    local provider = {
        supports_tools = true,
        supports_structured_output = true,
        calls = 0
    }
    function provider:chat()
        self.calls = self.calls + 1
        local position = (self.calls - 1) % (tool_steps + 1)
        if position < tool_steps then
            return {
                model = "synthetic",
                finish_reason = "tool_calls",
                usage = {
                    prompt_tokens = 16,
                    completion_tokens = 4,
                    total_tokens = 20
                },
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        {
                            id = "call-" .. position,
                            name = "echo",
                            arguments = { value = "ok" }
                        }
                    }
                }
            }
        end
        return {
            model = "synthetic",
            finish_reason = "stop",
            usage = {
                prompt_tokens = 16,
                completion_tokens = 4,
                total_tokens = 20
            },
            message = { role = "assistant", content = "done" }
        }
    end
    return provider
end

local function make_runtime(tool_steps)
    local runtime = Aither.new({
        debug = false,
        timeout = 5,
        chat_provider = synthetic_provider(tool_steps),
        tools = { allow = { "echo" } }
    })
    runtime:register_tool({
        name = "echo",
        description = "Echo",
        input_schema = { type = "object" },
        handler = function(arguments)
            return arguments.value
        end,
        timeout = 1000
    })
    runtime:start()
    return runtime
end

local messages = { { role = "user", content = "go" } }

local function measure(label, runtime, operation)
    for _ = 1, warmup do
        operation(runtime)
    end
    local samples = {}
    for round = 1, rounds do
        local started = os.clock()
        for _ = 1, iterations do
            operation(runtime)
        end
        samples[round] = (os.clock() - started) / iterations * 1000000
    end
    table.sort(samples)
    local median = samples[math.ceil(rounds / 2)]
    print(string.format("%-18s %10.2f us/op", label, median))
    return median
end

local plain = make_runtime(0)
local direct_chat = measure("direct chat", plain, function(runtime)
    local response = runtime:chat(messages)
    assert(response.message.content == "done")
end)
local agent_plain = measure("agent, no tools", plain, function(runtime)
    local result = runtime:run_agent(messages)
    assert(result.stop_reason == "completed")
end)
plain:stop()

local tool_runtime = make_runtime(3)
local chat_tools = measure("chat tool loop", tool_runtime, function(runtime)
    local response = runtime:chat(messages)
    assert(response.message.content == "done")
end)
local agent_tools = measure("agent tool loop", tool_runtime, function(runtime)
    local result = runtime:run_agent(messages, { max_steps = 8 })
    assert(result.stop_reason == "completed")
    assert(result.tool_calls == 3)
end)
tool_runtime:stop()

print(string.format(
    "agent overhead vs direct chat: %+.1f%% (no tools), %+.1f%% (3 tool steps)",
    (agent_plain / direct_chat - 1) * 100,
    (agent_tools / chat_tools - 1) * 100
))
print(string.format("iterations per round: %d, rounds: %d", iterations, rounds))
