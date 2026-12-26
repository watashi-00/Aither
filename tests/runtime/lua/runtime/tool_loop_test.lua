local Aither = require("aither")
local JSON = require("aither.codecs.json")
local MemorySessionStore = require("aither.providers.memory.session_store")
local ChatCommon = require("aither.service.handlers.chat_common")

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
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        {
                            id = "call-1",
                            name = "get_time",
                            arguments = { zone = "UTC" }
                        }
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
    timeout = 1000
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
local denied_messages
local denied_provider = {
    supports_tools = true,
    chat = function(_, messages)
        denied_provider_calls = denied_provider_calls + 1
        if denied_provider_calls == 1 then
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "call-2", name = "secret", arguments = {} },
                        { id = "call-3", name = "not_registered", arguments = {} }
                    }
                }
            }
        end
        denied_messages = messages
        return {
            model = "fake-model",
            finish_reason = "stop",
            message = { role = "assistant", content = "handled denial" }
        }
    end
}
local denied_runtime = Aither.new({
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
assert(denied_messages[2].role == "assistant")
assert(denied_messages[3].role == "tool")
assert(denied_messages[3].content == "tool_not_available")
assert(denied_messages[4].role == "tool")
assert(denied_messages[4].content == "tool_not_available")

local truncated_provider_calls = 0
local truncated_provider = {
    supports_tools = true,
    chat = function(_, messages)
        truncated_provider_calls = truncated_provider_calls + 1
        if truncated_provider_calls == 1 then
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "truncate-call", name = "truncate", arguments = {} }
                    }
                }
            }
        end
        assert(messages[3].content == "abcd")
        return {
            model = "fake-model",
            finish_reason = "stop",
            message = { role = "assistant", content = "truncated result received" }
        }
    end
}
local truncated_runtime = Aither.new({
    timeout = 3,
    chat_provider = truncated_provider,
    max_tool_result_bytes = 4,
    tools = { allow = { "truncate" } }
})
truncated_runtime:register_tool({
    name = "truncate",
    input_schema = { type = "object" },
    handler = function()
        return "abcdef"
    end
})
truncated_runtime:start()
assert(truncated_runtime:chat({
    { role = "user", content = "truncate this result" }
}).message.content == "truncated result received")
truncated_runtime:stop()

local limit_calls = 0
local limit_handler_calls = 0
local limit_provider = {
    supports_tools = true,
    chat = function()
        limit_calls = limit_calls + 1
        return {
            model = "fake-model",
            finish_reason = "tool_calls",
            message = {
                role = "assistant",
                content = "",
                tool_calls = {
                    { id = "call-" .. tostring(limit_calls), name = "loop", arguments = {} }
                }
            }
        }
    end
}
local limit_runtime = Aither.new({
    timeout = 3,
    chat_provider = limit_provider,
    max_tool_steps = 2,
    tools = { allow = { "loop" } }
})
limit_runtime:register_tool({
    name = "loop",
    input_schema = { type = "object" },
    handler = function()
        limit_handler_calls = limit_handler_calls + 1
        return "again"
    end
})
limit_runtime:start()
local limit_ok, limit_err = pcall(function()
    limit_runtime:chat({
        { role = "user", content = "loop" }
    })
end)
assert(not limit_ok)
assert(type(limit_err) == "table" and limit_err.kind == "max_steps_exceeded",
    tostring(limit_err))
assert(not tostring(limit_err):find(".lua:", 1, true), tostring(limit_err))
assert(limit_calls == 3)
assert(limit_handler_calls == 2)
limit_runtime:stop()

local batch_handler_calls = 0
local batch_provider_calls = 0
local batch_runtime = Aither.new({
    timeout = 3,
    chat_provider = {
        supports_tools = true,
        chat = function()
            batch_provider_calls = batch_provider_calls + 1
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "batch-1", name = "batch", arguments = {} },
                        { id = "batch-2", name = "batch", arguments = {} },
                        { id = "batch-3", name = "batch", arguments = {} }
                    }
                }
            }
        end
    },
    max_tool_steps = 2,
    tools = { allow = { "batch" } }
})
batch_runtime:register_tool({
    name = "batch",
    input_schema = { type = "object" },
    handler = function()
        batch_handler_calls = batch_handler_calls + 1
        return "done"
    end
})
batch_runtime:start()
assert_error(function()
    batch_runtime:chat({
        { role = "user", content = "run a batch" }
    })
end, "max_steps_exceeded")
assert(batch_provider_calls == 1)
assert(batch_handler_calls == 2)
batch_runtime:stop()

local validation_messages
local validation_provider = {
    supports_tools = true,
    chat = function(_, messages, options)
        if messages[#messages].role == "user" then
            assert(#options.tools == 2)
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "invalid-call", name = "typed", arguments = { count = "wrong" } },
                        { id = "failed-call", name = "throws", arguments = {} },
                        { id = "array-call", name = "typed", arguments = JSON.array() }
                    }
                }
            }
        end
        validation_messages = messages
        assert(messages[2].tool_calls[1].name == "typed")
        assert(messages[2].tool_calls[1]["function"] == nil)
        return {
            model = "fake-model",
            finish_reason = "stop",
            message = { role = "assistant", content = "handled errors" }
        }
    end
}
local validation_runtime = Aither.new({
    timeout = 3,
    chat_provider = validation_provider,
    tools = { allow = { "typed", "throws" } }
})
validation_runtime:register_tool({
    name = "typed",
    input_schema = {
        type = "object",
        properties = { count = { type = "integer" } },
        required = { "count" }
    },
    handler = function()
        error("invalid arguments must not invoke this handler")
    end
})
validation_runtime:register_tool({
    name = "throws",
    input_schema = { type = "object" },
    handler = function()
        error("private handler detail")
    end
})
validation_runtime:start()
assert(validation_runtime:chat({
    { role = "user", content = "run both tools" }
}).message.content == "handled errors")
assert(validation_messages[3].content == "invalid_arguments")
assert(validation_messages[4].content == "tool_failed")
assert(validation_messages[5].content == "invalid_arguments")
local validation_events = JSON.encode(validation_runtime:tool_events())
assert(not validation_events:find("private handler detail", 1, true))
validation_runtime:stop()

local limited_messages
local limited_calls = 0
local limited_provider = {
    supports_tools = true,
    chat = function(_, messages)
        limited_calls = limited_calls + 1
        if limited_calls == 1 then
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "busy-call", name = "busy", arguments = {} }
                    }
                }
            }
        end
        limited_messages = messages
        return {
            model = "fake-model",
            finish_reason = "stop",
            message = { role = "assistant", content = "runtime recovered" }
        }
    end
}
local limited_runtime = Aither.new({
    timeout = 3,
    chat_provider = limited_provider,
    limits = { max_instructions_per_call = 1000 },
    tools = { allow = { "busy" } }
})
limited_runtime:register_tool({
    name = "busy",
    input_schema = { type = "object" },
    timeout = 10000,
    handler = function()
        while true do end
    end
})
limited_runtime:start()
assert(limited_runtime:chat({
    { role = "user", content = "run bounded handler" }
}).message.content == "runtime recovered")
assert(limited_messages[3].content == "tool_failed")
assert(#limited_runtime:tool_events() == 2)
limited_runtime:stop()

local timeout_clock = 0
local timeout_handler_messages
local timeout_handler_provider = {
    supports_tools = true,
    chat = function(_, messages)
        if messages[#messages].role == "user" then
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "tool-timeout", name = "short_timeout", arguments = {} }
                    }
                }
            }
        end
        timeout_handler_messages = messages
        return {
            model = "fake-model",
            finish_reason = "stop",
            message = { role = "assistant", content = "tool timeout handled" }
        }
    end
}
local tool_timeout_runtime = Aither.new({
    timeout = 3,
    chat_provider = timeout_handler_provider,
    tools = { allow = { "short_timeout" } }
})
tool_timeout_runtime.transport_monotonic_ms = function()
    return timeout_clock
end
tool_timeout_runtime:register_tool({
    name = "short_timeout",
    input_schema = { type = "object" },
    timeout = 5,
    handler = function(_, context)
        assert(context.timeout == 0.005)
        assert(context.deadline_ms == 5)
        timeout_clock = 5
        return "late result"
    end
})
tool_timeout_runtime:start()
assert(tool_timeout_runtime:chat({
    { role = "user", content = "time out a tool" }
}).message.content == "tool timeout handled")
assert(timeout_handler_messages[3].content == "tool_failed")
tool_timeout_runtime:stop()

local unsupported_provider_ok, unsupported_provider_error = pcall(function()
    Aither.new({
        timeout = 3,
        chat_provider = {
            supports_tools = false,
            chat = function() end
        },
        tools = { allow = { "unsupported" } }
    })
end)
assert(not unsupported_provider_ok)
assert(tostring(unsupported_provider_error):find(
    "does not support enabled tools",
    1,
    true
))

local stream_calls = 0
local stream_closes = 0
local streamed_messages
local streaming_provider = {
    supports_tools = true,
    chat = function()
        error("streaming tool loop must use chat_stream")
    end,
    chat_stream = function(_, messages, options)
        stream_calls = stream_calls + 1
        if stream_calls == 1 then
            assert(#options.tools == 1)
            return {
                next = function()
                    return {
                        type = "completed",
                        response = {
                            model = "fake-model",
                            finish_reason = "tool_calls",
                            message = {
                                role = "assistant",
                                content = "",
                                tool_calls = {
                                    {
                                        id = "stream-call",
                                        name = "stream_tool",
                                        arguments = { value = "input-secret" }
                                    }
                                }
                            }
                        }
                    }
                end,
                close = function()
                    stream_closes = stream_closes + 1
                end
            }
        end
        streamed_messages = messages
        local position = 0
        local events = {
            { type = "delta", content = "stream " },
            { type = "delta", content = "finished" },
            {
                type = "completed",
                response = {
                    model = "fake-model",
                    finish_reason = "stop",
                    message = { role = "assistant", content = "stream finished" }
                }
            }
        }
        return {
            next = function()
                position = position + 1
                return events[position]
            end,
            close = function()
                stream_closes = stream_closes + 1
            end
        }
    end
}
local streaming_runtime = Aither.new({
    timeout = 3,
    chat_provider = streaming_provider,
    tools = { allow = { "stream_tool" } }
})
streaming_runtime:register_tool({
    name = "stream_tool",
    input_schema = {
        type = "object",
        properties = { value = { type = "string" } },
        required = { "value" }
    },
    handler = function(arguments)
        arguments.value = "mutated by handler"
        return "output-secret"
    end
})
streaming_runtime:start()
local tool_stream = streaming_runtime:chat_stream({
    { role = "user", content = "stream this result" }
})
local stream_events = {}
while true do
    local event = tool_stream:next()
    if not event then
        break
    end
    stream_events[#stream_events + 1] = event
    if event.type == "completed" then
        break
    end
end
assert(stream_events[1].type == "tool_call_started")
assert(stream_events[2].type == "tool_call_finished")
assert(stream_events[2].ok == true)
assert(stream_events[3].type == "delta")
assert(stream_events[4].type == "delta")
assert(stream_events[5].type == "completed")
assert(streamed_messages[2].role == "assistant")
assert(streamed_messages[2].tool_calls[1].id == "stream-call")
assert(streamed_messages[2].tool_calls[1].name == "stream_tool")
assert(streamed_messages[2].tool_calls[1].arguments.value == "input-secret")
assert(streamed_messages[3].role == "tool")
assert(streamed_messages[3].content == "output-secret")
assert(stream_closes == 2)
local stream_event_json = JSON.encode(streaming_runtime:tool_events())
assert(not stream_event_json:find("input-secret", 1, true))
assert(not stream_event_json:find("output-secret", 1, true))
local sse_position = 0
local sse_source = {
    next = function()
        sse_position = sse_position + 1
        return stream_events[sse_position]
    end,
    close = function() end
}
local sse = ChatCommon.sse_stream(sse_source, nil, "/v1/chat/stream")
local started_frame = sse:next()
local finished_frame = sse:next()
local delta_frame = sse:next()
local second_delta_frame = sse:next()
local completed_frame = sse:next()
assert(started_frame:find("event: tool_call_started", 1, true))
assert(finished_frame:find("event: tool_call_finished", 1, true))
assert(delta_frame:find("event: delta", 1, true))
assert(second_delta_frame:find("event: delta", 1, true))
assert(completed_frame:find("event: completed", 1, true))
-- Tool lifecycle frames carry identity only, never arguments or
-- results.
assert(not started_frame:find("input-secret", 1, true))
assert(not finished_frame:find("output-secret", 1, true))
streaming_runtime:stop()

local concurrent_runtime = Aither.new({
    timeout = 3,
    chat_provider = {
        supports_tools = true,
        chat = function()
            error("Concurrent tool streams must use chat_stream")
        end,
        chat_stream = function(_, messages)
            local id = messages[#messages].content
            local returned = false
            return {
                next = function()
                    if returned then
                        return nil
                    end
                    returned = true
                    return {
                        type = "completed",
                        response = {
                            model = "fake-model",
                            finish_reason = "tool_calls",
                            message = {
                                role = "assistant",
                                content = "",
                                tool_calls = {
                                    { id = id, name = "concurrent", arguments = {} }
                                }
                            }
                        }
                    }
                end,
                close = function() end
            }
        end
    },
    tools = { allow = { "concurrent" } }
})
concurrent_runtime:register_tool({
    name = "concurrent",
    input_schema = { type = "object" },
    handler = function()
        return "done"
    end
})
concurrent_runtime:start()
local concurrent_stream_a = concurrent_runtime:chat_stream({
    { role = "user", content = "call-a" }
})
local concurrent_stream_b = concurrent_runtime:chat_stream({
    { role = "user", content = "call-b" }
})
assert(concurrent_stream_a:next().id == "call-a")
assert(concurrent_stream_b:next().id == "call-b")
assert(concurrent_stream_a:next().id == "call-a")
-- tool_events() is the Runtime-wide log in recording order:
-- interleaved streams keep each other's events instead of the most
-- recently opened stream clobbering the view.
local function recorded_tool_events(runtime)
    local seen = {}
    for _, event in ipairs(runtime:tool_events()) do
        seen[event.id .. ":" .. event.type] = true
    end
    return seen
end
local interleaved_events = recorded_tool_events(concurrent_runtime)
assert(interleaved_events["call-a:tool_call_started"])
assert(interleaved_events["call-a:tool_call_finished"])
assert(interleaved_events["call-b:tool_call_started"])
assert(not interleaved_events["call-b:tool_call_finished"])
assert(concurrent_stream_b:next().id == "call-b")
interleaved_events = recorded_tool_events(concurrent_runtime)
assert(interleaved_events["call-a:tool_call_finished"])
assert(interleaved_events["call-b:tool_call_finished"])
concurrent_stream_a:close()
concurrent_stream_b:close()
concurrent_runtime:stop()

local host_concurrent_runtime = Aither.new({
    timeout = 3,
    chat_provider = {
        supports_tools = true,
        chat = function()
            error("Concurrent host tool streams must use chat_stream")
        end,
        chat_stream = function(_, messages)
            local last = messages[#messages]
            local response
            if last.role == "user" then
                response = {
                    model = "fake-model",
                    finish_reason = "tool_calls",
                    message = {
                        role = "assistant",
                        content = "",
                        tool_calls = {
                            {
                                id = "host-" .. last.content,
                                name = "concurrent_host",
                                arguments = { request = last.content }
                            }
                        }
                    }
                }
            else
                response = {
                    model = "fake-model",
                    finish_reason = "stop",
                    message = { role = "assistant", content = last.content }
                }
            end
            local returned = false
            return {
                next = function()
                    if returned then
                        return nil
                    end
                    returned = true
                    return { type = "completed", response = response }
                end,
                close = function() end
            }
        end
    },
    tools = {
        allow = { "concurrent_host" },
        host = {
            {
                name = "concurrent_host",
                input_schema = { type = "object" }
            }
        }
    }
})
host_concurrent_runtime:start()
local host_concurrent_a = host_concurrent_runtime:chat_stream({
    { role = "user", content = "call-a" }
})
local host_concurrent_b = host_concurrent_runtime:chat_stream({
    { role = "user", content = "call-b" }
})
local host_request_a = host_concurrent_a:next()
local host_request_b = host_concurrent_b:next()
assert(host_request_a.type == "tool_call_requested")
assert(host_request_a.id == "host-call-a")
assert(host_request_b.type == "tool_call_requested")
assert(host_request_b.id == "host-call-b")
assert(host_concurrent_b:submit_tool_result("host-call-b", {
    ok = true,
    result = "result-b"
}))
assert(host_concurrent_a:submit_tool_result("host-call-a", {
    ok = true,
    result = "result-a"
}))
local host_completion_a = host_concurrent_a:next()
local host_completion_b = host_concurrent_b:next()
assert(host_completion_a.type == "completed")
assert(host_completion_a.response.message.content:find("result-a", 1, true))
assert(host_completion_b.type == "completed")
assert(host_completion_b.response.message.content:find("result-b", 1, true))
host_concurrent_a:close()
host_concurrent_b:close()
host_concurrent_runtime:stop()

local session_store = MemorySessionStore.new()
local persisted_provider_calls = 0
local persisted_messages
local persisted_provider = {
    supports_tools = true,
    chat = function(_, messages)
        persisted_provider_calls = persisted_provider_calls + 1
        if messages[#messages].role == "user"
            and (messages[#messages].content == "first question"
                or messages[#messages].content == "stream question") then
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "persisted-call", name = "persisted_tool", arguments = {} }
                    }
                }
            }
        end
        persisted_messages = messages
        return {
            model = "fake-model",
            finish_reason = "stop",
            message = { role = "assistant", content = "persisted answer" }
        }
    end,
    chat_stream = function(self, messages, options)
        local response = self:chat(messages, options)
        local returned = false
        return {
            next = function()
                if returned then
                    return nil
                end
                returned = true
                return { type = "completed", response = response }
            end,
            close = function() end
        }
    end
}
local function new_session_runtime()
    local session_runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 1,
        timeout = 3,
        chat_provider = persisted_provider,
        session_store = session_store,
        tools = { allow = { "persisted_tool" } }
    })
    session_runtime:register_tool({
        name = "persisted_tool",
        input_schema = { type = "object" },
        handler = function()
            return "persisted tool result"
        end
    })
    session_runtime:start()
    return session_runtime
end
local session_runtime = new_session_runtime()
local session_agent = session_runtime:create_aitheron({
    name = "persistent-tools",
    session_id = "tool-loop-session"
})
assert(session_runtime:aitheron_chat(session_agent, {
    role = "user",
    content = "first question"
}).message.content == "persisted answer")
assert(#session_runtime.aitherons.aitherons[session_agent].history == 4)
session_runtime:destroy_aitheron(session_agent)
session_runtime:stop()

session_runtime = new_session_runtime()
session_agent = session_runtime:create_aitheron({
    name = "persistent-tools",
    session_id = "tool-loop-session"
})
session_runtime:aitheron_chat(session_agent, {
    role = "user",
    content = "second question"
})
assert(persisted_messages[1].content == "first question")
assert(persisted_messages[2].role == "assistant")
assert(persisted_messages[3].role == "tool")
assert(persisted_messages[4].content == "persisted answer")
assert(persisted_messages[5].content == "second question")
session_runtime:destroy_aitheron(session_agent)
session_runtime:stop()

local streamed_session_store = MemorySessionStore.new()
local streamed_session_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    timeout = 3,
    chat_provider = persisted_provider,
    session_store = streamed_session_store,
    tools = { allow = { "persisted_tool" } }
})
streamed_session_runtime:register_tool({
    name = "persisted_tool",
    input_schema = { type = "object" },
    handler = function()
        return "persisted stream result"
    end
})
streamed_session_runtime:start()
local streamed_session_agent = streamed_session_runtime:create_aitheron({
    name = "streamed-persistent-tools",
    session_id = "streamed-tool-loop-session"
})
local persisted_stream = streamed_session_runtime:aitheron_chat_stream(
    streamed_session_agent,
    { role = "user", content = "stream question" }
)
local persisted_stream_completed = false
while true do
    local event = persisted_stream:next()
    if event == nil then
        break
    end
    if event.type == "completed" then
        persisted_stream_completed = true
        break
    end
end
assert(persisted_stream_completed)
assert(#streamed_session_runtime.aitherons.aitherons[streamed_session_agent].history == 4)
streamed_session_runtime:destroy_aitheron(streamed_session_agent)
streamed_session_runtime:stop()

streamed_session_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    timeout = 3,
    chat_provider = persisted_provider,
    session_store = streamed_session_store,
    tools = { allow = { "persisted_tool" } }
})
streamed_session_runtime:register_tool({
    name = "persisted_tool",
    input_schema = { type = "object" },
    handler = function()
        return "persisted stream result"
    end
})
streamed_session_runtime:start()
streamed_session_agent = streamed_session_runtime:create_aitheron({
    name = "streamed-persistent-tools",
    session_id = "streamed-tool-loop-session"
})
streamed_session_runtime:aitheron_chat(streamed_session_agent, {
    role = "user",
    content = "after streamed turn"
})
assert(persisted_messages[1].content == "stream question")
assert(persisted_messages[2].tool_calls[1].name == "persisted_tool")
assert(persisted_messages[3].role == "tool")
assert(persisted_messages[3].content == "persisted stream result")
streamed_session_runtime:destroy_aitheron(streamed_session_agent)
streamed_session_runtime:stop()

local failed_session_store = MemorySessionStore.new()
local failed_provider = {
    supports_tools = true,
    chat = function(_, messages)
        if messages[#messages].role == "user" then
            return {
                model = "fake-model",
                finish_reason = "tool_calls",
                message = {
                    role = "assistant",
                    content = "",
                    tool_calls = {
                        { id = "failed-turn", name = "persisted_tool", arguments = {} }
                    }
                }
            }
        end
        error("provider failed after tool execution")
    end
}
local failed_session_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    timeout = 3,
    chat_provider = failed_provider,
    session_store = failed_session_store,
    tools = { allow = { "persisted_tool" } }
})
failed_session_runtime:register_tool({
    name = "persisted_tool",
    input_schema = { type = "object" },
    handler = function()
        return "must not be persisted"
    end
})
failed_session_runtime:start()
local failed_session_agent = failed_session_runtime:create_aitheron({
    name = "failed-tool-turn",
    session_id = "failed-tool-session"
})
assert_error(function()
    failed_session_runtime:aitheron_chat(failed_session_agent, {
        role = "user",
        content = "fail after tool"
    })
end, "provider failed after tool execution")
assert(#failed_session_runtime.aitherons.aitherons[failed_session_agent].history == 0)
assert(#failed_session_store:load("failed-tool-session", { max_turns = 10 }) == 0)
failed_session_runtime:destroy_aitheron(failed_session_agent)
failed_session_runtime:stop()

local host_provider_calls = 0
local host_provider = {
    supports_tools = true,
    chat = function()
        error("Synchronous chat must not execute a host tool directly")
    end,
    chat_stream = function(_, messages)
        host_provider_calls = host_provider_calls + 1
        local position = 0
        if host_provider_calls == 1 then
            local events = {
                {
                    type = "completed",
                    response = {
                        model = "host-tool-model",
                        finish_reason = "tool_calls",
                        message = {
                            role = "assistant",
                            content = "",
                            tool_calls = {
                                {
                                    id = "host-call-1",
                                    name = "get_host_order",
                                    arguments = { id = "order-42" }
                                }
                            }
                        }
                    }
                }
            }
            return {
                next = function()
                    position = position + 1
                    return events[position]
                end,
                close = function() end
            }
        end
        local events = {
            {
                type = "completed",
                response = {
                    model = "host-tool-model",
                    finish_reason = "stop",
                    message = {
                        role = "assistant",
                        content = "order ready"
                    }
                }
            }
        }
        return {
            next = function()
                position = position + 1
                return events[position]
            end,
            close = function() end
        }
    end
}

local host_runtime = Aither.new({
    timeout = 3,
    chat_provider = host_provider,
    tools = {
        allow = { "get_host_order" },
        host = {
            {
                name = "get_host_order",
                description = "Look up an application order",
                input_schema = {
                    type = "object",
                    properties = { id = { type = "string" } },
                    required = { "id" }
                },
                timeout_ms = 500
            }
        }
    }
})
host_runtime:start()

local host_stream = host_runtime:chat_stream({
    { role = "user", content = "look up order 42" }
})
local host_request = host_stream:next()
assert(host_request.type == "tool_call_requested")
assert(host_request.id == "host-call-1")
assert(host_request.name == "get_host_order")
assert(host_request.arguments.id == "order-42")
assert(host_request.timeout_ms >= 1)

assert(host_stream:submit_tool_result("host-call-1", {
    ok = true,
    result = { status = "paid", total = 42 }
}))

local host_completion = host_stream:next()
assert(host_completion.type == "completed")
assert(host_completion.response.message.content == "order ready")
assert_error(function()
    host_stream:submit_tool_result("host-call-1", {
        ok = true,
        result = "duplicate"
    })
end, "Chat stream is closed")
host_stream:close()
host_runtime:stop()

local host_timeout_clock = 0
local host_timeout_provider_calls = 0
local host_timeout_runtime = Aither.new({
    timeout = 3,
    chat_provider = {
        supports_tools = true,
        chat = function()
            error("Host timeout test must use chat_stream")
        end,
        chat_stream = function()
            host_timeout_provider_calls = host_timeout_provider_calls + 1
            local returned = false
            local call_number = host_timeout_provider_calls
            return {
                next = function()
                    if returned then
                        return nil
                    end
                    returned = true
                    if call_number > 1 then
                        return {
                            type = "completed",
                            response = {
                                model = "host-tool-model",
                                finish_reason = "stop",
                                message = {
                                    role = "assistant",
                                    content = "recovered from timeout"
                                }
                            }
                        }
                    end
                    return {
                        type = "completed",
                        response = {
                            model = "host-tool-model",
                            finish_reason = "tool_calls",
                            message = {
                                role = "assistant",
                                content = "",
                                tool_calls = {
                                    {
                                        id = "host-timeout-call",
                                        name = "short_host_tool",
                                        arguments = {}
                                    }
                                }
                            }
                        }
                    }
                end,
                close = function() end
            }
        end
    },
    tools = {
        allow = { "short_host_tool" },
        host = {
            {
                name = "short_host_tool",
                input_schema = { type = "object" },
                timeout_ms = 5
            }
        }
    }
})
host_timeout_runtime.transport_monotonic_ms = function()
    return host_timeout_clock
end
host_timeout_runtime:start()
local host_timeout_stream = host_timeout_runtime:chat_stream({
    { role = "user", content = "expire host result" }
})
local host_timeout_request = host_timeout_stream:next()
assert(host_timeout_request.type == "tool_call_requested")
assert(host_timeout_request.timeout_ms == 5)
host_timeout_clock = 5
-- A late host result becomes a structured tool_timeout failure for the
-- model instead of aborting the chat, matching internal tool handlers.
assert(host_timeout_stream:submit_tool_result("host-timeout-call", {
    ok = true,
    result = "too late"
}))
local host_timeout_completion = host_timeout_stream:next()
assert(host_timeout_completion.type == "completed")
assert(host_timeout_provider_calls == 2, "expired host call must resume the provider")
host_timeout_stream:close()
host_timeout_runtime:stop()

local host_cancel_provider_calls = 0
local host_cancel_runtime = Aither.new({
    timeout = 3,
    chat_provider = {
        supports_tools = true,
        chat = function()
            error("Host cancellation test must use chat_stream")
        end,
        chat_stream = function()
            host_cancel_provider_calls = host_cancel_provider_calls + 1
            local returned = false
            return {
                next = function()
                    if returned then
                        return nil
                    end
                    returned = true
                    return {
                        type = "completed",
                        response = {
                            model = "host-tool-model",
                            finish_reason = "tool_calls",
                            message = {
                                role = "assistant",
                                content = "",
                                tool_calls = {
                                    {
                                        id = "host-cancel-call",
                                        name = "cancelled_host_tool",
                                        arguments = {}
                                    }
                                }
                            }
                        }
                    }
                end,
                close = function() end
            }
        end
    },
    tools = {
        allow = { "cancelled_host_tool" },
        host = {
            {
                name = "cancelled_host_tool",
                input_schema = { type = "object" }
            }
        }
    }
})
host_cancel_runtime:start()
local host_cancel_stream = host_cancel_runtime:chat_stream({
    { role = "user", content = "cancel pending host result" }
})
assert(host_cancel_stream:next().type == "tool_call_requested")
host_cancel_stream:close()
assert_error(function()
    host_cancel_stream:submit_tool_result("host-cancel-call", {
        ok = true,
        result = "must not be accepted"
    })
end, "Chat stream is closed")
assert(host_cancel_provider_calls == 1, "cancelled host call must not resume the provider")
host_cancel_runtime:stop()

assert_error(function()
    Aither.new({
        timeout = 3,
        chat_provider = host_provider,
        tools = {
            host = {
                {
                    name = "get_host_order",
                    input_schema = { type = "object" },
                    handler = function() end
                }
            }
        }
    })
end, "unsupported option")

local host_failure_runtime = Aither.new({
    timeout = 3,
    chat_provider = {
        supports_tools = true,
        chat = function()
            error("Host failure test must use chat_stream")
        end,
        chat_stream = function(_, messages)
            local call_index = 0
            if #messages == 1 then
                return {
                    next = function()
                        call_index = call_index + 1
                        if call_index == 1 then
                            return {
                                type = "completed",
                                response = {
                                    model = "host-tool-model",
                                    finish_reason = "tool_calls",
                                    message = {
                                        role = "assistant",
                                        content = "",
                                        tool_calls = {
                                            {
                                                id = "host-failure-call",
                                                name = "get_host_order",
                                                arguments = { id = "order-42" }
                                            }
                                        }
                                    }
                                }
                            }
                        end
                        return nil
                    end,
                    close = function() end
                }
            end
            return {
                next = function()
                    call_index = call_index + 1
                    if call_index == 1 then
                        return {
                            type = "completed",
                            response = {
                                model = "host-tool-model",
                                finish_reason = "stop",
                                message = {
                                    role = "assistant",
                                    content = "tool failure handled"
                                }
                            }
                        }
                    end
                    return nil
                end,
                close = function() end
            }
        end
    },
    tools = {
        allow = { "get_host_order" },
        host = {
            {
                name = "get_host_order",
                input_schema = {
                    type = "object",
                    properties = { id = { type = "string" } },
                    required = { "id" }
                }
            }
        }
    }
})
host_failure_runtime:start()
local host_failure_stream = host_failure_runtime:chat_stream({
    { role = "user", content = "look up another order" }
})
local host_failure_request = host_failure_stream:next()
assert(host_failure_request.type == "tool_call_requested")
assert(host_failure_stream:submit_tool_result("host-failure-call", {
    ok = false,
    error = { code = "order_not_found", message = "The order was not found" }
}))
local host_failure_completion = host_failure_stream:next()
assert(host_failure_completion.type == "completed")
assert(host_failure_completion.response.message.content == "tool failure handled")
host_failure_stream:close()
host_failure_runtime:stop()

local host_mismatch_runtime = Aither.new({
    timeout = 3,
    chat_provider = {
        supports_tools = true,
        chat = function()
            error("Host mismatch test must use chat_stream")
        end,
        chat_stream = function()
            local position = 0
            local events = {
                {
                    type = "completed",
                    response = {
                        model = "host-tool-model",
                        finish_reason = "tool_calls",
                        message = {
                            role = "assistant",
                            content = "",
                            tool_calls = {
                                {
                                    id = "host-mismatch-call",
                                    name = "get_host_order",
                                    arguments = { id = "order-42" }
                                }
                            }
                        }
                    }
                }
            }
            return {
                next = function()
                    position = position + 1
                    return events[position]
                end,
                close = function() end
            }
        end
    },
    tools = {
        allow = { "get_host_order" },
        host = {
            {
                name = "get_host_order",
                input_schema = { type = "object", properties = { id = { type = "string" } } }
            }
        }
    }
})
host_mismatch_runtime:start()
local host_mismatch_stream = host_mismatch_runtime:chat_stream({
    { role = "user", content = "look up mismatch" }
})
assert(host_mismatch_stream:next().type == "tool_call_requested")
assert_error(function()
    host_mismatch_stream:submit_tool_result("wrong-call-id", {
        ok = true,
        result = "wrong"
    })
end, "host_tool_call_id_mismatch")
host_mismatch_stream:close()
host_mismatch_runtime:stop()

-- Truncation must not split a multibyte UTF-8 character.
for _, case in ipairs({
    { maximum = 4, result = "abc\u{E9}", expected = "abc" },
    { maximum = 5, result = "abc\u{E9}f", expected = "abc\u{E9}" },
    { maximum = 4, result = "a\u{1F600}", expected = "a" },
    { maximum = 3, result = "\u{20AC}\u{20AC}", expected = "\u{20AC}" }
}) do
    local calls = 0
    local received
    local runtime = Aither.new({
        timeout = 3,
        max_tool_result_bytes = case.maximum,
        tools = { allow = { "multibyte" } },
        chat_provider = {
            supports_tools = true,
            chat = function(_, messages)
                calls = calls + 1
                if calls == 1 then
                    return {
                        model = "fake-model",
                        finish_reason = "tool_calls",
                        message = {
                            role = "assistant",
                            content = "",
                            tool_calls = {
                                { id = "multibyte-call", name = "multibyte", arguments = {} }
                            }
                        }
                    }
                end
                received = messages[3].content
                return {
                    model = "fake-model",
                    finish_reason = "stop",
                    message = { role = "assistant", content = "done" }
                }
            end
        }
    })
    runtime:register_tool({
        name = "multibyte",
        input_schema = { type = "object" },
        handler = function()
            return case.result
        end
    })
    runtime:start()
    runtime:chat({ { role = "user", content = "truncate" } })
    assert(received == case.expected, "unexpected truncation: " .. tostring(received))
    runtime:stop()
end

-- Invalid UTF-8 from a tool fails the call and never reaches the history.
for _, invalid in ipairs({ "\xFF\xFE", { data = "\xFF" } }) do
    local calls = 0
    local received_error
    local runtime = Aither.new({
        timeout = 3,
        aitherons_enabled = true,
        tools = { allow = { "binary" } },
        chat_provider = {
            supports_tools = true,
            chat = function(_, messages)
                calls = calls + 1
                for _, message in ipairs(messages) do
                    assert(type(message.content) ~= "string" or utf8.len(message.content),
                        "invalid UTF-8 reached the provider")
                end
                if calls == 1 then
                    return {
                        model = "fake-model",
                        finish_reason = "tool_calls",
                        message = {
                            role = "assistant",
                            content = "",
                            tool_calls = {
                                { id = "binary-call", name = "binary", arguments = {} }
                            }
                        }
                    }
                end
                if calls == 2 then
                    received_error = messages[#messages].content
                end
                return {
                    model = "fake-model",
                    finish_reason = "stop",
                    message = { role = "assistant", content = "done" }
                }
            end
        }
    })
    runtime:register_tool({
        name = "binary",
        input_schema = { type = "object" },
        handler = function()
            return invalid
        end
    })
    runtime:start()
    local id = runtime:create_aitheron({ name = "binary" })
    runtime:aitheron_chat(id, { role = "user", content = "one" })
    local failed = false
    for _, event in ipairs(runtime:tool_events()) do
        failed = failed or (event.type == "tool_call_finished" and event.ok == false)
    end
    assert(failed, "invalid tool result must fail the tool call")
    runtime:aitheron_chat(id, { role = "user", content = "two" })
    assert(calls == 3)
    assert(received_error == "tool_failed", tostring(received_error))
    runtime:stop()
end

-- An Aitheron allowlist is authorization, not just tool offering: a
-- provider that requests a tool outside the Aitheron policy must not
-- execute it even when the Runtime allowlist permits the tool.
do
    local secret_calls = 0
    local provider_calls = 0
    local received
    local runtime = Aither.new({
        aitherons_enabled = true,
        timeout = 3,
        chat_provider = {
            supports_tools = true,
            chat = function(_, messages)
                provider_calls = provider_calls + 1
                if provider_calls == 1 then
                    return {
                        model = "fake-model",
                        finish_reason = "tool_calls",
                        message = {
                            role = "assistant",
                            content = "",
                            tool_calls = {
                                { id = "denied-1", name = "secret", arguments = {} }
                            }
                        }
                    }
                end
                received = messages
                return {
                    model = "fake-model",
                    finish_reason = "stop",
                    message = { role = "assistant", content = "handled denial" }
                }
            end
        },
        tools = { allow = { "secret", "weather" } }
    })
    runtime:register_tool({
        name = "secret",
        input_schema = { type = "object" },
        handler = function()
            secret_calls = secret_calls + 1
            return "forbidden"
        end
    })
    runtime:register_tool({
        name = "weather",
        input_schema = { type = "object" },
        handler = function()
            return "18C"
        end
    })
    runtime:start()
    local agent = runtime:create_aitheron({
        name = "restricted",
        tools = { "weather" }
    })
    assert(runtime:aitheron_chat(agent, {
        role = "user",
        content = "call secret"
    }).message.content == "handled denial")
    assert(secret_calls == 0, "denied tool must not execute")
    assert(received[#received].role == "tool")
    assert(received[#received].content == "tool_not_available")
    runtime:stop()
end

-- Duplicate tool call ids in one provider response make result matching
-- ambiguous; the response is rejected before any handler runs.
do
    local handler_calls = 0
    local runtime = Aither.new({
        timeout = 3,
        chat_provider = {
            supports_tools = true,
            chat = function()
                return {
                    model = "fake-model",
                    finish_reason = "tool_calls",
                    message = {
                        role = "assistant",
                        content = "",
                        tool_calls = {
                            { id = "dup", name = "weather", arguments = {} },
                            { id = "dup", name = "weather", arguments = {} }
                        }
                    }
                }
            end
        },
        tools = { allow = { "weather" } }
    })
    runtime:register_tool({
        name = "weather",
        input_schema = { type = "object" },
        handler = function()
            handler_calls = handler_calls + 1
            return "18C"
        end
    })
    runtime:start()
    assert_error(function()
        runtime:chat({ { role = "user", content = "weather?" } })
    end, "duplicate tool call id 'dup'")
    assert(handler_calls == 0, "duplicate ids must not execute handlers")
    runtime:stop()
end

print("Tool loop tests passed")
