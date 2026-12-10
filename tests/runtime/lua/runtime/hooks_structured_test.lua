local Aither = require("aither")
local JSON = require("aither.codecs.json")
local ChatCommon = require("aither.service.handlers.chat_common")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local response_format = {
    type = "json_schema",
    schema = {
        type = "object",
        properties = {
            answer = { type = "string" },
            confidence = { type = "number", minimum = 0, maximum = 1 }
        },
        required = { "answer", "confidence" },
        additionalProperties = false
    }
}
local client_options = JSON.encode({
    messages = JSON.array({
        { role = "user", content = "test" }
    }),
    options = {
        response_format = response_format
    }
})
local service_messages, service_options, service_error =
    ChatCommon.validate_request({ body = client_options }, {
        response_format = true,
        max_repairs = true
    })
assert(service_messages == nil)
assert(service_options == nil)
assert(service_error:find("unsupported key", 1, true))

local original_cpath = package.cpath
package.cpath = ""
package.loaded["aither.transport._native"] = nil
local plain_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = {
        chat = function()
            return {
                model = "plain",
                message = { role = "assistant", content = "no native transport" }
            }
        end
    }
})
plain_runtime:start()
assert(plain_runtime:chat({
    { role = "user", content = "plain chat" }
}).message.content == "no native transport")
plain_runtime:stop()
package.cpath = original_cpath

local calls = 0
local observed_messages
local provider = {
    supports_structured_output = true,
    chat = function(_, messages, options)
        calls = calls + 1
        assert(options.response_format.schema.properties.answer.type == "string")
        if calls == 1 then
            observed_messages = messages
            return {
                model = "hook-test",
                message = { role = "assistant", content = "not json" }
            }
        end
        assert(messages[#messages].role == "user")
        assert(messages[#messages].content:find("not valid JSON", 1, true))
        return {
            model = "hook-test",
            message = {
                role = "assistant",
                content = '{"answer":"ready","confidence":0.8}'
            }
        }
    end
}

local original_messages = {
    { role = "user", content = "original request" }
}
local hook_order = {}
local runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = provider
})
runtime:use_hook("before_provider", function(messages)
    hook_order[#hook_order + 1] = "before-1"
    messages[1].content = "changed by hook"
    return messages
end)
runtime:use_hook("before_provider", function(messages)
    hook_order[#hook_order + 1] = "before-2"
    assert(messages[1].content == "changed by hook")
end)
runtime:use_hook("after_provider", function(response)
    hook_order[#hook_order + 1] = "after"
    response.message.content = "observer mutation"
end)
runtime:use_hook("after_provider", function()
    error("observer failure")
end)
runtime:start()

local response = runtime:chat(original_messages, {
    response_format = response_format
})
assert(response.message.content == '{"answer":"ready","confidence":0.8}')
assert(response.parsed.answer == "ready")
assert(response.parsed.confidence == 0.8)
assert(calls == 2)
assert(original_messages[1].content == "original request")
assert(observed_messages[1].content == "changed by hook")
assert(table.concat(hook_order, ",") ==
    "before-1,before-2,after,before-1,before-2,after")
local hook_errors = runtime:hook_errors()
assert(#hook_errors == 2)
assert(hook_errors[1].point == "after_provider")
assert(hook_errors[1].error == "hook_failed")
local hook_events = 0
for _, event in ipairs((runtime:poll_events())) do
    if event.type == "hook" then
        assert(event.operation == "after_provider")
        assert(event.error_code == "hook_failed")
        hook_events = hook_events + 1
    end
end
assert(hook_events == 2)
assert_error(function()
    runtime:use_hook("before_provider", function() end)
end, "registry_frozen")
runtime:stop()

local blocked_calls = 0
local blocked_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = {
        chat = function()
            blocked_calls = blocked_calls + 1
            return { model = "blocked", message = { role = "assistant", content = "no" } }
        end
    }
})
blocked_runtime:use_hook("before_provider", function()
    return { abort = "policy denied" }
end)
blocked_runtime:start()
assert_error(function()
    blocked_runtime:chat({ { role = "user", content = "test" } })
end, "hook_aborted: policy denied")
assert(blocked_calls == 0)
blocked_runtime:stop()

local limited_calls = 0
local limited_runtime = Aither.new({
    debug = false,
    timeout = 3,
    limits = { max_instructions_per_call = 1000 },
    chat_provider = {
        chat = function()
            limited_calls = limited_calls + 1
            return { model = "limited", message = { role = "assistant", content = "no" } }
        end
    }
})
limited_runtime:use_hook("before_provider", function()
    while true do end
end)
limited_runtime:start()
assert_error(function()
    limited_runtime:chat({ { role = "user", content = "test" } })
end, "hook_failed: before_provider")
assert(limited_calls == 0)
limited_runtime:stop()

local unsupported_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = {
        chat = function()
            error("provider must not be called")
        end
    }
})
unsupported_runtime:start()
assert_error(function()
    unsupported_runtime:chat({
        { role = "user", content = "test" }
    }, {
        response_format = response_format
    })
end, "does not support structured output")
unsupported_runtime:stop()

local invalid_output_calls = 0
local invalid_output_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = {
        supports_structured_output = true,
        chat = function()
            invalid_output_calls = invalid_output_calls + 1
            return {
                model = "invalid-output",
                message = { role = "assistant", content = "not json" }
            }
        end
    }
})
invalid_output_runtime:start()
assert_error(function()
    invalid_output_runtime:chat({
        { role = "user", content = "test" }
    }, {
        response_format = response_format,
        max_repairs = 0
    })
end, "invalid_structured_output")
assert(invalid_output_calls == 1)
invalid_output_runtime:stop()

local streamed = false
local streaming_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = {
        supports_structured_output = true,
        chat = function()
            error("non-streaming chat should not be called")
        end,
        chat_stream = function(_, _, options)
            streamed = true
            assert(options.max_repairs == nil)
            assert(options.response_format.schema.properties.answer.type == "string")
            local events = {
                { type = "delta", content = '{"answer":"streamed","confidence":0.5}' },
                {
                    type = "completed",
                    response = {
                        model = "streamed",
                        message = {
                            role = "assistant",
                            content = '{"answer":"streamed","confidence":0.5}'
                        }
                    }
                }
            }
            local index = 0
            return {
                next = function()
                    index = index + 1
                    return events[index]
                end,
                close = function() end
            }
        end
    }
})
streaming_runtime:start()
local stream = streaming_runtime:chat_stream({
    { role = "user", content = "test" }
}, {
    response_format = response_format
})
assert(stream:next().type == "delta")
local completed = stream:next()
assert(completed.type == "completed")
assert(completed.response.parsed.answer == "streamed")
assert(streamed)
assert_error(function()
    streaming_runtime:chat_stream({
        { role = "user", content = "test" }
    }, {
        response_format = response_format,
        max_repairs = 1
    })
end, "does not support repairs")
streaming_runtime:stop()

local tool_arguments
local tool_provider_calls = 0
local tool_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = {
        supports_tools = true,
        chat = function(_, _, options)
            tool_provider_calls = tool_provider_calls + 1
            if tool_provider_calls == 1 then
                return {
                    model = "hook-tool",
                    finish_reason = "tool_calls",
                    message = {
                        role = "assistant",
                        content = "",
                        tool_calls = {
                            {
                                id = "call-1",
                                name = "lookup",
                                arguments = { key = "raw" }
                            }
                        }
                    }
                }
            end
            return {
                model = "hook-tool",
                message = { role = "assistant", content = "done" }
            }
        end
    },
    tools = { allow = { "lookup" } }
})
tool_runtime:register_tool({
    name = "lookup",
    input_schema = {
        type = "object",
        properties = { key = { type = "string" } },
        required = { "key" }
    },
    handler = function(arguments)
        tool_arguments = arguments.key
        return "found"
    end
})
tool_runtime:use_hook("before_tool", function(arguments, context)
    assert(context.name == "lookup")
    return { key = "replaced" }
end)
tool_runtime:use_hook("after_tool", function()
    error("observer failure")
end)
tool_runtime:start()
assert(tool_runtime:chat({
    { role = "user", content = "lookup" }
}).message.content == "done")
assert(tool_arguments == "replaced")
assert(tool_runtime:hook_errors()[1].point == "after_tool")
tool_runtime:stop()

local aitheron_provider_content
local history_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    debug = false,
    timeout = 3,
    chat_provider = {
        chat = function(_, messages)
            aitheron_provider_content = messages[#messages].content
            return {
                model = "history-hook",
                message = { role = "assistant", content = "stored" }
            }
        end
    }
})
history_runtime:use_hook("before_provider", function(messages)
    messages[#messages].content = "hooked request"
    return messages
end)
history_runtime:start()
local aitheron_id = history_runtime:create_aitheron({ name = "history" })
history_runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "original request"
})
assert(aitheron_provider_content == "hooked request")
local history = history_runtime.aitherons.aitherons[aitheron_id].history
assert(history[1].content == "original request")
assert(history[2].content == "stored")
history_runtime:stop()

local extension_runtime = Aither.new({
    debug = false,
    timeout = 3,
    chat_provider = {
        chat = function(_, messages)
            assert(messages[1].content == "extension hook")
            return {
                model = "extension-hook",
                message = { role = "assistant", content = "registered" }
            }
        end
    }
})
extension_runtime:load_extension("tests/fixtures/extensions-hooks/manifest.lua")
extension_runtime:start()
assert(extension_runtime:chat({
    { role = "user", content = "before" }
}).message.content == "registered")
extension_runtime:stop()

print("Hooks and structured output tests passed")
