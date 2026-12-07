local Aither = require("aither")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local call_count = 0
local received
local provider = {
    supports_tools = true,
    chat = function(_, messages, options)
        call_count = call_count + 1
        if call_count == 1 then
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = { role = "assistant", content = "" },
                tool_calls = {
                    {
                        id = "call-1",
                        name = "get_time",
                        arguments = { zone = "UTC" }
                    }
                }
            }
        end
        received = messages
        return {
            model = "fake-model",
            finish_reason = "stop",
            message = { role = "assistant", content = "the time is ready" }
        }
    end
}

local runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = provider,
    tools = { allow = { "get_time" } }
})
runtime:register_tool({
    name = "get_time",
    description = "Get a time",
    input_schema = {
        type = "object",
        properties = { zone = { type = "string", enum = { "UTC" } } },
        required = { "zone" }
    },
    handler = function(arguments)
        assert(arguments.zone == "UTC")
        return "12:00 UTC"
    end,
    timeout = 1
})
runtime:start()

local response = runtime:chat({
    { role = "user", content = "what time is it?" }
})
assert(response.message.content == "the time is ready")
assert(call_count == 2)
assert(received[2].role == "assistant")
assert(received[3].role == "tool")
assert(received[3].content == "12:00 UTC")
assert(received[3].tool_call_id == "call-1")
assert(runtime:tool_events()[1].type == "tool_call_started")
assert(runtime:tool_events()[2].type == "tool_call_finished")
assert(runtime:tool_events()[2].ok == true)

local denied_provider_calls = 0
local denied_provider = {
    supports_tools = true,
    chat = function()
        denied_provider_calls = denied_provider_calls + 1
        if denied_provider_calls == 1 then
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = { role = "assistant", content = "" },
                tool_calls = {
                    { id = "call-2", name = "secret", arguments = {} }
                }
            }
        end
        return {
            model = "fake-model",
            finish_reason = "stop",
            message = { role = "assistant", content = "handled denial" }
        }
    end
}
local denied_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = denied_provider
})
denied_runtime:register_tool({
    name = "secret",
    input_schema = { type = "object" },
    handler = function() return "forbidden" end
})
denied_runtime:start()
assert(denied_runtime:chat({
    { role = "user", content = "call secret" }
}).message.content == "handled denial")

local limit_calls = 0
local limit_provider = {
    supports_tools = true,
    chat = function()
        limit_calls = limit_calls + 1
        return {
            model = "fake-model",
            finish_reason = "tool_calls",
            message = { role = "assistant", content = "" },
            tool_calls = {
                { id = "call-" .. tostring(limit_calls), name = "loop", arguments = {} }
            }
        }
    end
}
local limit_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = limit_provider,
    max_tool_steps = 2,
    tools = { allow = { "loop" } }
})
limit_runtime:register_tool({
    name = "loop",
    input_schema = { type = "object" },
    handler = function() return "again" end
})
limit_runtime:start()
assert_error(function()
    limit_runtime:chat({
        { role = "user", content = "loop" }
    })
end, "max_steps_exceeded")

print("Tool loop tests passed")
