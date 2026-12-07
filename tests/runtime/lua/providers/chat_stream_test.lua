local Aither = require("aither")
local JSON = require("aither.codecs.json")
local OllamaChat = require("aither.providers.ollama.chat")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

local function make_chunked_response(body)
    local chunks = { "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" }
    local position = 1
    while position <= #body do
        local chunk = body:sub(position, position + 10)
        chunks[#chunks + 1] = string.format("%X\r\n", #chunk)
        chunks[#chunks + 1] = chunk .. "\r\n"
        position = position + #chunk
    end
    chunks[#chunks + 1] = "0\r\n\r\n"
    return table.concat(chunks)
end

local function make_fake_transport(response_bytes, behavior)
    behavior = behavior or {}
    local state = {
        now_ms = 0,
        receive_count = 0,
        receive_timeouts = {},
        trickle_count = 0
    }
    local function open_channel(_, _, timeout_ms, total_timeout_ms)
        state.position = 1
        state.timeout_ms = timeout_ms
        state.total_timeout_ms = total_timeout_ms
        state.closed = false
        return {
            send = function(_, bytes)
                state.request = bytes
            end,
            receive = function(_, capacity, receive_timeout_ms)
                assert(receive_timeout_ms <= state.timeout_ms)
                state.receive_count = state.receive_count + 1
                state.receive_timeouts[state.receive_count] = receive_timeout_ms
                local after_response = state.position > #response_bytes
                if not behavior.trickle_after_response or after_response then
                    state.now_ms = state.now_ms + (behavior.receive_delay_ms or 0)
                end
                if behavior.trickle_reads and not behavior.trickle_after_response
                    and state.receive_count <= behavior.trickle_reads then
                    return "x"
                end
                if after_response then
                    if behavior.trickle_after_response
                        and state.trickle_count < behavior.trickle_reads then
                        state.trickle_count = state.trickle_count + 1
                        return "x"
                    end
                    return nil
                end
                local size = math.min(capacity, behavior.chunk_size or 7)
                local chunk = response_bytes:sub(
                    state.position,
                    state.position + size - 1
                )
                state.position = state.position + #chunk
                return chunk
            end,
            close = function()
                state.closed = true
            end
        }
    end
    return {
        open_tcp = open_channel,
        open_tls = open_channel,
        monotonic_ms = function()
            return state.now_ms
        end
    }, state
end

local chunks = {
    JSON.encode({
        model = "qwen3:latest",
        message = { role = "assistant", content = "Hello " },
        done = false
    }) .. "\n",
    JSON.encode({
        model = "qwen3:latest",
        message = { role = "assistant", content = "world" },
        done = false
    }) .. "\n",
    JSON.encode({
        model = "qwen3:latest",
        message = { role = "assistant", content = "" },
        done = true,
        done_reason = "stop",
        prompt_eval_count = 12,
        eval_count = 4
    }) .. "\n"
}
local transport, transport_state = make_fake_transport(
    make_chunked_response(table.concat(chunks))
)
local runtime = Aither.new({
    max_resident_aitherons = 1,
    debug = false,
    timeout = 9,
    chat_provider = OllamaChat.new({
        model = "qwen3:latest",
        transport = transport
    })
})
runtime:start()

local stream = runtime:chat_stream({
    { role = "user", content = "Say hello." }
})
local first_delta = stream:next()
assert(first_delta.type == "delta")
assert(first_delta.content == "Hello ")
local second_delta = stream:next()
assert(second_delta.type == "delta")
assert(second_delta.content == "world")
local completed = stream:next()
assert(completed.type == "completed")
assert(completed.response.message.content == "Hello world")
assert(completed.response.finish_reason == "stop")
assert(completed.response.usage.prompt_tokens == 12)
assert(completed.response.usage.completion_tokens == 4)
assert(stream:next() == nil)
assert(transport_state.closed)
assert(transport_state.total_timeout_ms == 9000)
local request_body = transport_state.request:match("\r\n\r\n(.*)$")
assert(JSON.decode(request_body).stream == true)
assert(transport_state.request:find("POST /api/chat HTTP/1.1", 1, true))
runtime:stop()

local trickle_transport, trickle_state = make_fake_transport(
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
    {
        receive_delay_ms = 1000,
        trickle_reads = 4,
        trickle_after_response = true,
        chunk_size = 8192
    }
)
local deadline_runtime = Aither.new({
    max_resident_aitherons = 1,
    debug = false,
    timeout = 5,
    total_timeout = 2.5,
    chat_provider = OllamaChat.new({
        model = "qwen3:latest",
        transport = trickle_transport
    })
})
deadline_runtime:start()
local deadline_stream = deadline_runtime:chat_stream({
    { role = "user", content = "Keep the connection open." }
})
assert(trickle_state.total_timeout_ms == 2500)
assert_error(function()
    deadline_stream:next()
end, "total_timeout_ms")
assert(trickle_state.receive_count == 4)
assert(trickle_state.receive_timeouts[2] == 2500)
assert(trickle_state.receive_timeouts[3] == 1500)
assert(trickle_state.receive_timeouts[4] == 500)
assert(trickle_state.closed)
deadline_runtime:stop()

local unsupported_body = JSON.encode({
    message = {
        role = "assistant",
        content = "",
        tool_calls = {
            {
                id = "call-stream-1",
                ["function"] = {
                    name = "get_time",
                    arguments = { zone = "UTC" }
                }
            }
        }
    },
    done = true
}) .. "\n"
local unsupported_transport, unsupported_state = make_fake_transport(
    make_chunked_response(unsupported_body)
)
local unsupported_stream = OllamaChat.new({
    model = "qwen3:latest",
    transport = unsupported_transport
}):chat_stream({}, {})
local tool_event = unsupported_stream:next()
assert(tool_event.type == "completed")
assert(tool_event.response.finish_reason == "tool_calls")
assert(tool_event.response.message.tool_calls[1].name == "get_time")
assert(tool_event.response.message.tool_calls[1].arguments.zone == "UTC")
assert(unsupported_state.closed)

local cleanup_transport, cleanup_state = make_fake_transport(
    make_chunked_response(table.concat(chunks))
)
local cleanup_runtime = Aither.new({
    max_resident_aitherons = 1,
    debug = false,
    timeout = 9,
    chat_provider = OllamaChat.new({
        model = "qwen3:latest",
        transport = cleanup_transport
    })
})
cleanup_runtime:start()
cleanup_runtime:chat_stream({
    { role = "user", content = "Stop before reading." }
})
cleanup_runtime:stop()
assert(cleanup_state.closed)

local captured_messages
local fake_provider = {
    chat = function(_, messages)
        captured_messages = messages
        return {
            message = { role = "assistant", content = "after stream" },
            model = "fake-model"
        }
    end,
    chat_stream = function(_, messages)
        assert(messages[#messages].role == "user")
        local events = {
            { type = "delta", content = "streamed " },
            { type = "delta", content = "reply" },
            {
                type = "completed",
                response = {
                    message = { role = "assistant", content = "streamed reply" },
                    model = "fake-model",
                    finish_reason = "stop"
                }
            }
        }
        local position = 0
        return {
            next = function()
                position = position + 1
                return events[position]
            end,
            close = function() end
        }
    end
}
local agent_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    max_aitheron_history_turns = 1,
    debug = false,
    timeout = 5,
    chat_provider = fake_provider
})
agent_runtime:start()
local agent_id = agent_runtime:create_aitheron({
    name = "assistant",
    instructions = "Be concise."
})
local agent_stream = agent_runtime:aitheron_chat_stream(agent_id, {
    role = "user",
    content = "first question"
})
assert(agent_stream:next().content == "streamed ")
assert_error(function()
    agent_runtime:aitheron_chat(agent_id, { role = "user", content = "overlap" })
end, "active chat stream")
assert_error(function()
    agent_runtime:clear_aitheron_history(agent_id)
end, "history while a chat stream is active")
assert(agent_stream:next().content == "reply")
assert(agent_stream:next().type == "completed")
assert(agent_stream:next() == nil)

agent_runtime:aitheron_chat(agent_id, { role = "user", content = "second question" })
assert(#captured_messages == 4)
assert(captured_messages[1].role == "system")
assert(captured_messages[2].content == "first question")
assert(captured_messages[3].content == "streamed reply")
assert(captured_messages[4].content == "second question")

local bounded_stream = agent_runtime:aitheron_chat_stream(agent_id, {
    role = "user",
    content = "third question"
})
while bounded_stream:next() ~= nil do end
agent_runtime:aitheron_chat(agent_id, {
    role = "user",
    content = "fourth question"
})
assert(#captured_messages == 4)
assert(captured_messages[2].content == "third question")
assert(captured_messages[3].content == "streamed reply")
assert(captured_messages[4].content == "fourth question")

local stream_id = agent_runtime:open_chat_stream({
    { role = "user", content = "finish and release" }
})
local final_event
repeat
    final_event = agent_runtime:next_chat_stream(stream_id)
until final_event.type == "completed"
assert_error(function()
    agent_runtime:next_chat_stream(stream_id)
end, "not active")

local cancelled = agent_runtime:aitheron_chat_stream(agent_id, {
    role = "user",
    content = "cancel me"
})
cancelled:close()
assert(cancelled:next() == nil)
agent_runtime:aitheron_chat(agent_id, {
    role = "user",
    content = "after cancellation"
})
assert(#captured_messages == 4)
assert(captured_messages[2].content == "fourth question")
assert(captured_messages[3].content == "after stream")
assert(captured_messages[4].content == "after cancellation")
for _, message in ipairs(captured_messages) do
    assert(message.content ~= "cancel me")
end
agent_runtime:stop()

print("chat streaming tests passed")
