local JSON = require("aither.codecs.json")
local Errors = require("aither.errors")
local CompatibleChat = require("aither.providers.openai_compatible.chat")
local ChatStream = require("aither.providers.openai_compatible.chat_stream")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
    return err
end

local function http_response(status, body)
    return table.concat({
        "HTTP/1.1 " .. status .. " Test",
        "Content-Type: application/json",
        "Content-Length: " .. #body,
        "Connection: close",
        "",
        body
    }, "\r\n")
end

-- Deterministic fake endpoint: queued raw HTTP responses, captured requests.
local function make_fake_transport(responses)
    local state = { requests = {}, queue = {} }
    for index, response in ipairs(responses) do
        state.queue[index] = response
    end
    local function open_channel()
        local response_bytes = table.remove(state.queue, 1)
        assert(response_bytes ~= nil, "fake endpoint ran out of responses")
        local position = 1
        return {
            send = function(_, bytes)
                state.requests[#state.requests + 1] = {
                    path = bytes:match("^%u+ ([^ ]+) HTTP/"),
                    authorization = bytes:match("\r\nAuthorization: ([^\r\n]+)"),
                    payload = JSON.decode(bytes:match("\r\n\r\n(.*)$"))
                }
            end,
            receive = function(_, capacity)
                if position > #response_bytes then
                    return nil
                end
                local chunk = response_bytes:sub(
                    position, position + math.min(capacity, 64) - 1)
                position = position + #chunk
                return chunk
            end,
            close = function() end
        }
    end
    return {
        open_tcp = open_channel,
        open_tls = open_channel,
        monotonic_ms = function() return 0 end
    }, state
end

local function make_provider(responses, overrides)
    local transport, state = make_fake_transport(responses)
    local options = {
        model = "compat-model",
        base_url = "http://127.0.0.1:8080/v1",
        transport = transport
    }
    for key, value in pairs(overrides or {}) do
        options[key] = value
    end
    return CompatibleChat.new(options), state
end

-- Simple chat, usage, no api_key header when key is omitted.
local provider, state = make_provider({
    http_response(200, JSON.encode({
        model = "compat-model",
        choices = { {
            message = { role = "assistant", content = "Hello there" },
            finish_reason = "stop"
        } },
        usage = { prompt_tokens = 9, completion_tokens = 3, total_tokens = 12 }
    }))
})
local response = provider:chat({ { role = "user", content = "hi" } })
assert(response.message.content == "Hello there")
assert(response.message.role == "assistant")
assert(response.finish_reason == "stop")
assert(response.model == "compat-model")
assert(response.usage.prompt_tokens == 9)
assert(response.usage.completion_tokens == 3)
assert(response.usage.total_tokens == 12)
assert(state.requests[1].path == "/v1/chat/completions")
assert(state.requests[1].authorization == nil)
assert(state.requests[1].payload.stream == false)
assert(state.requests[1].payload.messages[1].content == "hi")

-- api_key is sent as bearer when configured.
provider, state = make_provider({
    http_response(200, JSON.encode({
        choices = { {
            message = { role = "assistant", content = "ok" },
            finish_reason = "stop"
        } }
    }))
}, { api_key = "test-key" })
provider:chat({ { role = "user", content = "hi" } })
assert(state.requests[1].authorization == "Bearer test-key")

-- Complete tool call, tool definitions and structured output payload.
provider, state = make_provider({
    http_response(200, JSON.encode({
        model = "compat-model",
        choices = { {
            message = {
                role = "assistant",
                content = "",
                tool_calls = { {
                    id = "call_1",
                    type = "function",
                    ["function"] = {
                        name = "get_weather",
                        arguments = '{"city":"Lages"}'
                    }
                } }
            },
            finish_reason = "tool_calls"
        } },
        usage = { prompt_tokens = 20, completion_tokens = 8, total_tokens = 28 }
    }))
})
response = provider:chat(
    { { role = "user", content = "weather?" } },
    {
        tools = { {
            type = "function",
            ["function"] = {
                name = "get_weather",
                description = "Weather lookup",
                parameters = { type = "object", properties = {} }
            }
        } },
        response_format = {
            schema = { type = "object", properties = {} }
        },
        max_output_tokens = 64
    }
)
assert(response.finish_reason == "tool_calls")
assert(response.message.tool_calls[1].id == "call_1")
assert(response.message.tool_calls[1].name == "get_weather")
assert(response.message.tool_calls[1].arguments.city == "Lages")
local sent = state.requests[1].payload
assert(sent.tools[1]["function"].name == "get_weather")
assert(sent.response_format.type == "json_schema")
assert(sent.response_format.json_schema.name == "aither_response")
assert(sent.max_tokens == 64)

-- Tool result and assistant tool-call history round-trip into messages.
provider, state = make_provider({
    http_response(200, JSON.encode({
        choices = { {
            message = { role = "assistant", content = "sunny" },
            finish_reason = "stop"
        } }
    }))
})
provider:chat({
    { role = "user", content = "weather?" },
    {
        role = "assistant",
        content = "",
        tool_calls = { {
            id = "call_1",
            name = "get_weather",
            arguments = { city = "Lages" }
        } }
    },
    { role = "tool", tool_call_id = "call_1", content = "sunny" }
})
sent = state.requests[1].payload
assert(sent.messages[2].tool_calls[1].id == "call_1")
assert(sent.messages[2].tool_calls[1]["function"].name == "get_weather")
assert(sent.messages[3].role == "tool")
assert(sent.messages[3].tool_call_id == "call_1")

-- HTTP error surfaces as upstream_http with status.
provider = make_provider({
    http_response(400, JSON.encode({
        error = { message = "bad request here" }
    }))
})
local err = assert_error(function()
    provider:chat({ { role = "user", content = "hi" } })
end, "bad request here")
assert(Errors.is(err, "upstream_http"))
assert(err.status == 400)

-- Error payload inside a 200 response fails explicitly.
provider = make_provider({
    http_response(200, JSON.encode({
        error = { message = "model unavailable" }
    }))
})
assert_error(function()
    provider:chat({ { role = "user", content = "hi" } })
end, "model unavailable")

-- Streaming: text deltas, fragmented tool call, usage chunk, [DONE].
local function sse(events)
    local lines = {}
    for _, event in ipairs(events) do
        if event == "[DONE]" then
            lines[#lines + 1] = "data: [DONE]"
        else
            lines[#lines + 1] = "data: " .. JSON.encode(event)
        end
        lines[#lines + 1] = ""
    end
    return table.concat(lines, "\n") .. "\n"
end

provider, state = make_provider({
    http_response(200, sse({
        {
            model = "compat-model",
            choices = { { delta = { role = "assistant", content = "Hel" } } }
        },
        {
            model = "compat-model",
            choices = { { delta = { content = "lo" } } }
        },
        {
            model = "compat-model",
            choices = { { delta = { tool_calls = { {
                index = 0,
                id = "call_9",
                type = "function",
                ["function"] = { name = "get_", arguments = "" }
            } } } } }
        },
        {
            model = "compat-model",
            choices = { { delta = { tool_calls = { {
                index = 0,
                ["function"] = { name = "weather", arguments = '{"ci' }
            } } } } }
        },
        {
            model = "compat-model",
            choices = { { delta = { tool_calls = { {
                index = 0,
                ["function"] = { arguments = 'ty":"Lages"}' }
            } } } } }
        },
        {
            model = "compat-model",
            choices = { { delta = {}, finish_reason = "tool_calls" } }
        },
        {
            model = "compat-model",
            choices = {},
            usage = { prompt_tokens = 11, completion_tokens = 7, total_tokens = 18 }
        },
        "[DONE]"
    }))
})
local stream = provider:chat_stream({ { role = "user", content = "hi" } })
local first = stream:next()
assert(first.type == "delta" and first.content == "Hel")
local second = stream:next()
assert(second.type == "delta" and second.content == "lo")
local completed = stream:next()
assert(completed.type == "completed")
assert(completed.response.message.content == "Hello")
assert(completed.response.finish_reason == "tool_calls")
assert(completed.response.message.tool_calls[1].id == "call_9")
assert(completed.response.message.tool_calls[1].name == "get_weather")
assert(completed.response.message.tool_calls[1].arguments.city == "Lages")
assert(completed.response.usage.total_tokens == 18)
assert(stream:next() == nil)
assert(state.requests[1].payload.stream == true)
assert(state.requests[1].payload.stream_options.include_usage == true)

-- Stream error event fails explicitly.
local function line_response(lines)
    local index = 0
    return {
        read_line = function()
            index = index + 1
            return lines[index]
        end,
        close = function() end
    }
end

err = assert_error(function()
    ChatStream.new(line_response({
        'data: {"error":{"message":"stream exploded"}}',
        ""
    }), "compat-model"):next()
end, "stream exploded")
assert(Errors.is(err, "provider"))

-- Truncated stream without finish reason or [DONE] fails explicitly.
assert_error(function()
    local truncated = ChatStream.new(line_response({
        'data: {"choices":[{"delta":{"content":"partial"}}]}',
        ""
    }), "compat-model")
    assert(truncated:next().content == "partial")
    truncated:next()
end, "ended before completion")

-- Configuration validation: api_key over plain HTTP non-loopback fails,
-- unsupported generation option fails explicitly.
assert_error(function()
    CompatibleChat.new({
        model = "compat-model",
        base_url = "http://example.com/v1",
        api_key = "test-key",
        transport = { monotonic_ms = function() return 0 end }
    })
end, "HTTPS")

provider = make_provider({})
assert_error(function()
    provider:chat(
        { { role = "user", content = "hi" } },
        { options = { presence_penalty = 1 } }
    )
end, "does not support generation option")

-- Explicit JSON nulls on intermediate chunks mean "absent": standard
-- OpenAI/vLLM/llama.cpp streams carry finish_reason and usage as null
-- until the final chunk.
do
    local null_stream = ChatStream.new(line_response({
        'data: {"model":"compat-model","choices":[{"delta":{"content":"Hel"},"finish_reason":null}],"usage":null,"error":null}',
        "",
        'data: {"model":"compat-model","choices":[{"delta":{"content":null,"tool_calls":null},"finish_reason":null}],"usage":null}',
        "",
        'data: {"model":"compat-model","choices":[{"delta":{"content":"lo"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":2,"total_tokens":3}}',
        "",
        "data: [DONE]",
        ""
    }), "compat-model")
    assert(null_stream:next().content == "Hel")
    assert(null_stream:next().content == "lo")
    local done = null_stream:next()
    assert(done.type == "completed")
    assert(done.response.message.content == "Hello")
    assert(done.response.usage.total_tokens == 3)
end

-- Cancellation is not retryable: a cancelled transport must not be
-- retried or fall back after the caller cancelled.
do
    local attempts = 0
    local cancelling_transport = {
        open_tcp = function()
            attempts = attempts + 1
            error("Asynchronous transport was cancelled", 0)
        end,
        open_tls = function()
            attempts = attempts + 1
            error("Asynchronous transport was cancelled", 0)
        end,
        monotonic_ms = function() return 0 end,
        sleep_ms = function() end
    }
    local cancelling = CompatibleChat.new({
        model = "compat-model",
        base_url = "http://127.0.0.1:8080/v1",
        transport = cancelling_transport
    })
    local ok, err = pcall(function()
        return cancelling:chat({ { role = "user", content = "hi" } }, {
            retry_max_attempts = 3,
            retry_base_delay = 0.001,
            retry_max_delay = 0.001,
            retry_jitter = 0
        })
    end)
    assert(not ok)
    assert(attempts == 1, "cancelled transport was retried")
    assert(type(err) == "table" and err.retryable == false)
    assert(err.kind == "cancelled")
end

-- Malformed provider responses fail explicitly (issue #240): a broken
-- upstream must never surface as an empty successful turn.
do
    local malformed_streams = {
        { "invalid streaming event", { "data: {not json}", "" } },
        { "invalid streaming choices",
            { 'data: {"choices":"x"}', "", "data: [DONE]", "" } },
        { "invalid streaming choice",
            { 'data: {"choices":[42]}', "", "data: [DONE]", "" } },
        { "non-text streaming content", {
            'data: {"choices":[{"delta":{"content":42}}]}', "",
            "data: [DONE]", "" } },
        { "invalid tool call arguments", {
            'data: {"choices":[{"delta":{"tool_calls":[{"index":0,'
                .. '"id":"call_1","function":{"name":"lookup",'
                .. '"arguments":"{bad"}}]},"finish_reason":"tool_calls"}]}',
            "", "data: [DONE]", "" } },
        { "ended before completion", { "data: [1,2]", "" } }
    }
    for _, case in ipairs(malformed_streams) do
        local stream = ChatStream.new(line_response(case[2]), "compat-model")
        assert_error(function()
            for _ = 1, 10 do
                if stream:next() == nil then
                    break
                end
            end
        end, case[1])
    end

    local malformed_bodies = {
        { "returned invalid JSON", "hello" },
        { "returned no choices", "[1,2]" },
        { "returned no choices", '{"choices":[]}' },
        { "returned no choices", '{"model":"compat-model"}' },
        { "non-text message content",
            '{"choices":[{"message":{"role":"assistant","content":42},'
                .. '"finish_reason":"stop"}]}' },
        { "invalid tool call arguments",
            '{"choices":[{"message":{"role":"assistant","content":"",'
                .. '"tool_calls":[{"id":"call_1","type":"function",'
                .. '"function":{"name":"lookup","arguments":"{bad"}}]},'
                .. '"finish_reason":"tool_calls"}]}' },
        { "invalid token usage",
            '{"choices":[{"message":{"role":"assistant","content":"ok"},'
                .. '"finish_reason":"stop"}],"usage":"x"}' }
    }
    for _, case in ipairs(malformed_bodies) do
        local malformed = make_provider({ http_response(200, case[2]) })
        assert_error(function()
            return malformed:chat({ { role = "user", content = "hi" } })
        end, case[1])
    end
end

print("openai_compatible_test ok")
