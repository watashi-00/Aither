local Aither = require("aither")
local JSON = require("aither.codecs.json")
local OllamaChat = require("aither.providers.ollama.chat")

local function chunked_response(chunks)
    local response = {
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
    }
    for _, chunk in ipairs(chunks) do
        response[#response + 1] = string.format("%X\r\n", #chunk)
        response[#response + 1] = chunk .. "\r\n"
    end
    response[#response + 1] = "0\r\n\r\n"
    return table.concat(response)
end

local function make_transport(responses, streaming)
    local state = {
        requests = {},
        closed = 0
    }
    local function open_channel(_, _, timeout_ms, total_timeout_ms)
        local position = 1
        local response_bytes
        return {
            send = function(_, request)
                state.requests[#state.requests + 1] = request
                local response = assert(responses[#state.requests])
                local body
                if streaming then
                    local lines = {}
                    for _, event in ipairs(response) do
                        lines[#lines + 1] = JSON.encode(event) .. "\n"
                    end
                    body = chunked_response(lines)
                else
                    body = JSON.encode(response)
                    response_bytes = "HTTP/1.1 200 OK\r\nContent-Length: "
                        .. #body .. "\r\n\r\n" .. body
                end
                if streaming then
                    response_bytes = body
                end
                state.timeout_ms = timeout_ms
                state.total_timeout_ms = total_timeout_ms
            end,
            receive = function(_, capacity, receive_timeout_ms)
                assert(receive_timeout_ms <= state.timeout_ms)
                if position > #response_bytes then
                    return nil
                end
                local size = math.min(capacity, 11)
                local chunk = response_bytes:sub(position, position + size - 1)
                position = position + #chunk
                return chunk
            end,
            close = function()
                state.closed = state.closed + 1
            end
        }
    end
    return {
        open_tcp = open_channel,
        open_tls = open_channel,
        monotonic_ms = function()
            return 0
        end
    }, state
end

local function tool_call_response(streaming)
    local message = {
        role = "assistant",
        content = "",
        tool_calls = {
            {
                id = "call-time",
                ["function"] = {
                    name = "get_time",
                    arguments = { zone = "UTC" }
                }
            }
        }
    }
    local response = {
        model = "qwen3:latest",
        message = message,
        done = true,
        done_reason = "tool_calls"
    }
    if streaming then
        -- Real Ollama streaming sends tool_calls in a non-final chunk and
        -- closes with an empty done chunk.
        return {
            {
                model = "qwen3:latest",
                message = message,
                done = false
            },
            {
                model = "qwen3:latest",
                message = { role = "assistant", content = "" },
                done = true,
                done_reason = "stop"
            }
        }
    end
    return response
end

local sync_transport, sync_state = make_transport({
    tool_call_response(false),
    {
        model = "qwen3:latest",
        message = { role = "assistant", content = "The time is 12:00 UTC." },
        done = true,
        done_reason = "stop"
    }
}, false)
local sync_runtime = Aither.new({
    debug = false,
    timeout = 5,
    chat_provider = OllamaChat.new({
        model = "qwen3:latest",
        transport = sync_transport
    }),
    tools = { allow = { "get_time" } }
})
sync_runtime:register_tool({
    name = "get_time",
    description = "Return the current time",
    input_schema = {
        type = "object",
        properties = { zone = { type = "string", enum = { "UTC" } } },
        required = { "zone" }
    },
    handler = function(arguments)
        assert(arguments.zone == "UTC")
        return "12:00 UTC"
    end
})
sync_runtime:start()
local sync_response = sync_runtime:chat({
    { role = "user", content = "What time is it?" }
})
assert(sync_response.message.content == "The time is 12:00 UTC.")
assert(#sync_state.requests == 2)
local sync_first = JSON.decode(sync_state.requests[1]:match("\r\n\r\n(.*)$"))
local sync_second = JSON.decode(sync_state.requests[2]:match("\r\n\r\n(.*)$"))
assert(sync_first.tools[1]["function"].name == "get_time")
assert(sync_first.messages[1].role == "user")
assert(sync_second.messages[2].role == "assistant")
assert(sync_second.messages[2].tool_calls[1]["function"].name == "get_time")
assert(sync_second.messages[3].role == "tool")
assert(sync_second.messages[3].content == "12:00 UTC")
sync_runtime:stop()

local stream_transport, stream_state = make_transport({
    tool_call_response(true),
    {
        {
            model = "qwen3:latest",
            message = { role = "assistant", content = "The time is " },
            done = false
        },
        {
            model = "qwen3:latest",
            message = { role = "assistant", content = "12:00 UTC." },
            done = true,
            done_reason = "stop"
        }
    }
}, true)
local stream_runtime = Aither.new({
    debug = false,
    timeout = 5,
    chat_provider = OllamaChat.new({
        model = "qwen3:latest",
        transport = stream_transport
    }),
    tools = { allow = { "get_time" } }
})
stream_runtime:register_tool({
    name = "get_time",
    input_schema = { type = "object" },
    handler = function()
        return "12:00 UTC"
    end
})
stream_runtime:start()
local stream = stream_runtime:chat_stream({
    { role = "user", content = "What time is it?" }
})
local event_types = {}
local final_response
while true do
    local event = stream:next()
    if event == nil then
        break
    end
    event_types[#event_types + 1] = event.type
    if event.type == "completed" then
        final_response = event.response
        break
    end
end
assert(table.concat(event_types, ",") ==
    "tool_call_started,tool_call_finished,delta,delta,completed")
assert(final_response.message.content == "The time is 12:00 UTC.")
assert(#stream_state.requests == 2)
local stream_second = JSON.decode(stream_state.requests[2]:match("\r\n\r\n(.*)$"))
assert(stream_second.messages[2].tool_calls[1]["function"].name == "get_time")
assert(stream_second.messages[3].role == "tool")
assert(stream_second.messages[3].content == "12:00 UTC")
stream_runtime:stop()

local structured_schema = {
    type = "object",
    properties = { answer = { type = "string" } },
    required = { "answer" },
    additionalProperties = false
}
local structured_transport, structured_state = make_transport({
    {
        model = "qwen3:latest",
        message = {
            role = "assistant",
            content = '{"answer":"structured"}'
        },
        done = true,
        done_reason = "stop"
    }
}, false)
local structured_runtime = Aither.new({
    debug = false,
    timeout = 5,
    chat_provider = OllamaChat.new({
        model = "qwen3:latest",
        transport = structured_transport
    })
})
structured_runtime:start()
local structured_response = structured_runtime:chat({
    { role = "user", content = "Return structured data." }
}, {
    response_format = {
        type = "json_schema",
        schema = structured_schema
    }
})
assert(structured_response.parsed.answer == "structured")
local structured_request = JSON.decode(
    structured_state.requests[1]:match("\r\n\r\n(.*)$")
)
assert(structured_request.format.type == "object")
assert(structured_request.format.properties.answer.type == "string")
assert(structured_request.format.additionalProperties == false)
structured_runtime:stop()

print("Ollama tool loop tests passed")
