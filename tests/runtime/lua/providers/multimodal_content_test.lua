local Content = require("aither.core.chat.content")
local Contract = require("aither.core.chat.contract")
local Errors = require("aither.errors")
local JSON = require("aither.codecs.json")
local Observability = require("aither.core.observability")
local AnthropicChat = require("aither.providers.anthropic.chat")
local CompatibleChat = require("aither.providers.openai_compatible.chat")
local FakeChat = require("aither.providers.fake.chat")
local Fixture = require("aither.providers.fake.fixture")
local OllamaChat = require("aither.providers.ollama.chat")
local OpenAIChat = require("aither.providers.openai.chat")

local IMAGE_DATA = "aGVsbG8=" -- "hello", valid base64 payload

local function assert_error_kind(callback, kind, needle)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(Errors.is(err, kind), tostring(err))
    if needle then
        assert(tostring(err):find(needle, 1, true), tostring(err))
    end
    return err
end

local function http_response(body, content_type)
    return table.concat({
        "HTTP/1.1 200 Test",
        "Content-Type: " .. (content_type or "application/json"),
        "Content-Length: " .. #body,
        "Connection: close",
        "",
        body
    }, "\r\n")
end

-- Queued-response fake endpoint capturing request payloads.
local function make_transport(responses)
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

local function image_message()
    return {
        role = "user",
        content = {
            { type = "text", text = "What is this?" },
            {
                type = "image",
                media_type = "image/png",
                data = IMAGE_DATA
            }
        }
    }
end

-- Contract: text stays text, malformed parts and oversize media fail
-- with stable codes before any provider is contacted.
Contract.validate_messages({ { role = "user", content = "hi" } })
Contract.validate_messages({ image_message() })
assert_error_kind(function()
    Contract.validate_messages({
        { role = "user", content = { { type = "video", data = "x" } } }
    })
end, "invalid_content")
assert_error_kind(function()
    Contract.validate_messages({
        {
            role = "user",
            content = {
                { type = "image", media_type = "image/png", data = "!!" }
            }
        }
    })
end, "invalid_content", "base64")
assert_error_kind(function()
    Contract.validate_messages({
        {
            role = "assistant",
            content = {
                { type = "image", media_type = "image/png", data = IMAGE_DATA }
            }
        }
    })
end, "unsupported_content", "user-only")
assert_error_kind(function()
    local oversized = string.rep("QUJD", Content.MAX_INLINE_BYTES // 3 + 1)
    Contract.validate_messages({
        {
            role = "user",
            content = {
                { type = "image", media_type = "image/png", data = oversized }
            }
        }
    })
end, "content_too_large")

-- Audio media types are exactly the wav/mp3 family a bundled provider
-- can represent; ogg and flac fail central validation instead of being
-- accepted and then rejected by every real provider.
for _, media_type in ipairs({
    "audio/wav", "audio/x-wav", "audio/mpeg", "audio/mp3"
}) do
    Contract.validate_messages({
        {
            role = "user",
            content = {
                { type = "audio", media_type = media_type, data = IMAGE_DATA }
            }
        }
    })
end
for _, media_type in ipairs({ "audio/ogg", "audio/flac" }) do
    assert_error_kind(function()
        Contract.validate_messages({
            {
                role = "user",
                content = {
                    {
                        type = "audio",
                        media_type = media_type,
                        data = IMAGE_DATA
                    }
                }
            }
        })
    end, "invalid_content", media_type)
end
assert(Content.text_of({
    { type = "reasoning", text = "secret", provider = "fake" },
    { type = "text", text = "visible" }
}) == "visible")

-- Anthropic: image blocks out, thinking block in, signature round trip.
do
    local transport, state = make_transport({
        http_response(JSON.encode({
            id = "msg-1",
            type = "message",
            role = "assistant",
            model = "anthropic-model",
            stop_reason = "tool_use",
            content = {
                {
                    type = "thinking",
                    thinking = "checking",
                    signature = "sig-1"
                },
                {
                    type = "tool_use",
                    id = "call-1",
                    name = "lookup",
                    input = { query = "cat" }
                }
            },
            usage = { input_tokens = 3, output_tokens = 2 }
        })),
        http_response(JSON.encode({
            id = "msg-2",
            type = "message",
            role = "assistant",
            model = "anthropic-model",
            stop_reason = "end_turn",
            content = { { type = "text", text = "a cat" } },
            usage = { input_tokens = 4, output_tokens = 2 }
        }))
    })
    local provider = AnthropicChat.new({
        model = "anthropic-model",
        base_url = "http://127.0.0.1:11434",
        api_key = "test-key",
        transport = transport
    })
    local response = provider:chat({ image_message() }, {
        options = { thinking = { type = "enabled", budget_tokens = 128 } }
    })
    local sent = state.requests[1].payload
    assert(sent.thinking.budget_tokens == 128)
    assert(sent.messages[1].content[2].type == "image")
    assert(sent.messages[1].content[2].source.type == "base64")
    assert(sent.messages[1].content[2].source.data == IMAGE_DATA)
    assert(response.message.content[1].type == "reasoning")
    assert(response.message.content[1].text == "checking")
    assert(response.message.content[1].provider_state.signature == "sig-1")
    assert(response.message.tool_calls[1].name == "lookup")

    local followup = provider:chat({
        image_message(),
        response.message,
        { role = "tool", content = "cat", tool_call_id = "call-1" }
    })
    assert(followup.message.content == "a cat")
    local resent = state.requests[2].payload.messages[2].content
    assert(resent[1].type == "thinking")
    assert(resent[1].thinking == "checking")
    assert(resent[1].signature == "sig-1")
    assert(resent[2].type == "tool_use")

    -- Audio is explicit unsupported, never dropped.
    assert_error_kind(function()
        provider:chat({
            {
                role = "user",
                content = {
                    {
                        type = "audio",
                        media_type = "audio/wav",
                        data = IMAGE_DATA
                    }
                }
            }
        })
    end, "unsupported_content", "anthropic")
end

-- Anthropic streaming: thinking deltas are their own event type and the
-- signature delta lands in the completed reasoning part.
do
    local events = table.concat({
        'event: message_start',
        'data: {"type":"message_start","message":{"id":"m","model":"anthropic-model","usage":{"input_tokens":1}}}',
        "",
        'event: content_block_start',
        'data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}',
        "",
        'event: content_block_delta',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"thin"}}',
        "",
        'event: content_block_delta',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig-9"}}',
        "",
        'event: content_block_stop',
        'data: {"type":"content_block_stop","index":0}',
        "",
        'event: content_block_start',
        'data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}',
        "",
        'event: content_block_delta',
        'data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"done"}}',
        "",
        'event: content_block_stop',
        'data: {"type":"content_block_stop","index":1}',
        "",
        'event: message_delta',
        'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}',
        "",
        'event: message_stop',
        'data: {"type":"message_stop"}',
        "",
        ""
    }, "\n")
    local transport = make_transport({
        http_response(events, "text/event-stream")
    })
    local provider = AnthropicChat.new({
        model = "anthropic-model",
        base_url = "http://127.0.0.1:11434",
        api_key = "test-key",
        transport = transport
    })
    local stream = provider:chat_stream({ { role = "user", content = "hi" } })
    local first = stream:next()
    assert(first.type == "reasoning_delta" and first.content == "thin")
    local second = stream:next()
    assert(second.type == "delta" and second.content == "done")
    local completed = stream:next()
    assert(completed.type == "completed")
    local part = completed.response.message.content[1]
    assert(part.type == "reasoning" and part.text == "thin")
    assert(part.provider_state.signature == "sig-9")
end

-- Anthropic streaming with many small deltas: block text and tool input
-- are accumulated as parts and joined at block close, preserving any
-- initial block text ahead of the deltas.
do
    local lines = {
        'event: message_start',
        'data: {"type":"message_start","message":{"id":"m","model":"anthropic-model","usage":{"input_tokens":1}}}',
        "",
        'event: content_block_start',
        'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"start-"}}',
        ""
    }
    for _ = 1, 500 do
        lines[#lines + 1] = 'event: content_block_delta'
        lines[#lines + 1] = 'data: {"type":"content_block_delta","index":0,'
            .. '"delta":{"type":"text_delta","text":"x"}}'
        lines[#lines + 1] = ""
    end
    lines[#lines + 1] = 'event: content_block_stop'
    lines[#lines + 1] = 'data: {"type":"content_block_stop","index":0}'
    lines[#lines + 1] = ""
    lines[#lines + 1] = 'event: content_block_start'
    lines[#lines + 1] = 'data: {"type":"content_block_start","index":1,'
        .. '"content_block":{"type":"tool_use","id":"t1","name":"lookup","input":{}}}'
    lines[#lines + 1] = ""
    for _, fragment in ipairs({ '{"ci', 'ty":"Par', 'is"}' }) do
        lines[#lines + 1] = 'event: content_block_delta'
        lines[#lines + 1] = 'data: {"type":"content_block_delta","index":1,'
            .. '"delta":{"type":"input_json_delta","partial_json":'
            .. JSON.encode(fragment) .. '}}'
        lines[#lines + 1] = ""
    end
    lines[#lines + 1] = 'event: content_block_stop'
    lines[#lines + 1] = 'data: {"type":"content_block_stop","index":1}'
    lines[#lines + 1] = ""
    lines[#lines + 1] = 'event: message_delta'
    lines[#lines + 1] = 'data: {"type":"message_delta",'
        .. '"delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":2}}'
    lines[#lines + 1] = ""
    lines[#lines + 1] = 'event: message_stop'
    lines[#lines + 1] = 'data: {"type":"message_stop"}'
    lines[#lines + 1] = ""
    lines[#lines + 1] = ""
    local transport = make_transport({
        http_response(table.concat(lines, "\n"), "text/event-stream")
    })
    local provider = AnthropicChat.new({
        model = "anthropic-model",
        base_url = "http://127.0.0.1:11434",
        api_key = "test-key",
        transport = transport
    })
    local stream = provider:chat_stream({ { role = "user", content = "hi" } })
    local completed
    while true do
        local event = stream:next()
        assert(event ~= nil, "stream ended before completion")
        if event.type == "completed" then
            completed = event
            break
        end
    end
    assert(completed.response.message.content
        == "start-" .. string.rep("x", 500), "joined block text mismatch")
    assert(completed.response.message.tool_calls[1].arguments.city == "Paris",
        "joined tool input mismatch")
end

-- OpenAI Responses: input_image out, reasoning item in and back out.
do
    local transport, state = make_transport({
        http_response(JSON.encode({
            id = "resp-1",
            model = "openai-model",
            status = "completed",
            output = {
                {
                    type = "reasoning",
                    id = "rs-1",
                    encrypted_content = "enc-1",
                    summary = {
                        { type = "summary_text", text = "looking" }
                    }
                },
                {
                    type = "function_call",
                    call_id = "call-1",
                    name = "lookup",
                    arguments = '{"query":"cat"}'
                }
            },
            usage = { input_tokens = 3, output_tokens = 2, total_tokens = 5 }
        })),
        http_response(JSON.encode({
            id = "resp-2",
            model = "openai-model",
            status = "completed",
            output = {
                {
                    type = "message",
                    role = "assistant",
                    content = {
                        { type = "output_text", text = "a cat" }
                    }
                }
            },
            usage = { input_tokens = 4, output_tokens = 2, total_tokens = 6 }
        }))
    })
    local provider = OpenAIChat.new({
        model = "openai-model",
        base_url = "http://127.0.0.1:11434/v1",
        api_key = "test-key",
        transport = transport
    })
    local response = provider:chat({ image_message() }, {
        options = { reasoning = { effort = "low", summary = "auto" } }
    })
    local sent = state.requests[1].payload
    assert(sent.include[1] == "reasoning.encrypted_content")
    assert(sent.input[1].content[2].type == "input_image")
    assert(sent.input[1].content[2].image_url
        == "data:image/png;base64," .. IMAGE_DATA)
    assert(response.message.content[1].type == "reasoning")
    assert(response.message.content[1].text == "looking")
    assert(response.message.content[1].provider_state.encrypted_content
        == "enc-1")

    local followup = provider:chat({
        image_message(),
        response.message,
        { role = "tool", content = "cat", tool_call_id = "call-1" }
    })
    assert(followup.message.content == "a cat")
    local resent = state.requests[2].payload.input
    assert(resent[2].type == "reasoning")
    assert(resent[2].id == "rs-1")
    assert(resent[2].encrypted_content == "enc-1")
    assert(resent[3].type == "function_call")
end

-- OpenAI-compatible: image_url and input_audio out, reasoning_content
-- in and back out.
do
    local transport, state = make_transport({
        http_response(JSON.encode({
            model = "compat-model",
            choices = { {
                message = {
                    role = "assistant",
                    content = "a cat",
                    reasoning_content = "looking"
                },
                finish_reason = "stop"
            } },
            usage = { prompt_tokens = 3, completion_tokens = 2, total_tokens = 5 }
        })),
        http_response(JSON.encode({
            model = "compat-model",
            choices = { {
                message = { role = "assistant", content = "again" },
                finish_reason = "stop"
            } }
        }))
    })
    local provider = CompatibleChat.new({
        model = "compat-model",
        base_url = "http://127.0.0.1:8080/v1",
        transport = transport
    })
    local response = provider:chat({
        {
            role = "user",
            content = {
                { type = "text", text = "listen" },
                {
                    type = "audio",
                    media_type = "audio/wav",
                    data = IMAGE_DATA
                }
            }
        }
    })
    local sent = state.requests[1].payload.messages[1].content
    assert(sent[2].type == "input_audio")
    assert(sent[2].input_audio.format == "wav")
    assert(response.message.content[1].type == "reasoning")
    assert(response.message.content[1].text == "looking")
    assert(Content.text_of(response.message.content) == "a cat")

    provider:chat({
        { role = "user", content = "hi" },
        response.message,
        { role = "user", content = "again?" }
    })
    local resent = state.requests[2].payload.messages[2]
    assert(resent.reasoning_content == "looking")
    assert(resent.content == "a cat")
end

-- Ollama: images array out, thinking in and back out; url images fail.
do
    local transport, state = make_transport({
        http_response(JSON.encode({
            model = "ollama-model",
            message = {
                role = "assistant",
                content = "a cat",
                thinking = "looking"
            },
            done_reason = "stop",
            prompt_eval_count = 3,
            eval_count = 2
        })),
        http_response(JSON.encode({
            model = "ollama-model",
            message = { role = "assistant", content = "again" },
            done_reason = "stop"
        }))
    })
    local provider = OllamaChat.new({
        model = "ollama-model",
        transport = transport
    })
    local response = provider:chat({ image_message() })
    local sent = state.requests[1].payload.messages[1]
    assert(sent.content == "What is this?")
    assert(sent.images[1] == IMAGE_DATA)
    assert(response.message.content[1].type == "reasoning")
    assert(response.message.content[1].provider == "ollama")

    provider:chat({
        { role = "user", content = "hi" },
        response.message,
        { role = "user", content = "again?" }
    })
    local resent = state.requests[2].payload.messages[2]
    assert(resent.thinking == "looking")
    assert(resent.content == "a cat")

    assert_error_kind(function()
        provider:chat({
            {
                role = "user",
                content = {
                    { type = "image", url = "https://example.com/cat.png" }
                }
            }
        })
    end, "unsupported_content", "ollama")
end

-- Reasoning state issued by one provider cannot replay to another.
do
    local transport = make_transport({})
    local provider = OllamaChat.new({
        model = "ollama-model",
        transport = transport
    })
    assert_error_kind(function()
        provider:chat({
            { role = "user", content = "hi" },
            {
                role = "assistant",
                content = {
                    {
                        type = "reasoning",
                        text = "checking",
                        provider = "anthropic",
                        provider_state = { signature = "sig-1" }
                    },
                    { type = "text", text = "a cat" }
                }
            },
            { role = "user", content = "again?" }
        })
    end, "unsupported_content", "anthropic")
end

-- Fake provider exercises image input, reasoning, and state round trip.
do
    local provider = FakeChat.new({
        script = {
            {
                reasoning = "looking",
                provider_state = { signature = "fake-sig" },
                content = "",
                tool_calls = {
                    { name = "lookup", arguments = { query = "cat" } }
                }
            },
            {
                content = "a cat",
                match_history_provider_state = "fake-sig"
            }
        }
    })
    local response = provider:chat({ image_message() })
    assert(response.message.content[1].type == "reasoning")
    local followup = provider:chat({
        image_message(),
        response.message,
        { role = "tool", content = "cat", tool_call_id = "fake-call-1-1" }
    })
    assert(followup.message.content == "a cat")

    local streaming = FakeChat.new({
        script = {
            {
                reasoning_deltas = { "look", "ing" },
                deltas = { "a ", "cat" },
                content = "a cat"
            }
        }
    })
    local stream = streaming:chat_stream({
        { role = "user", content = "hi" }
    })
    assert(stream:next().type == "reasoning_delta")
    assert(stream:next().content == "ing")
    assert(stream:next().type == "delta")
    assert(stream:next().content == "cat")
    local completed = stream:next()
    assert(completed.response.message.content[1].text == "looking")
end

-- Redaction: observability payloads and recorded fixtures never carry
-- inline media, reasoning text, or provider state.
do
    local payload = Observability.bounded_payload({
            image_message(),
            {
                role = "assistant",
                content = {
                    {
                        type = "reasoning",
                        text = "secret-thought",
                        provider = "anthropic",
                        provider_state = { signature = "sig-secret" }
                    },
                    { type = "text", text = "visible" }
                }
            }
    })
    local encoded = JSON.encode(payload)
    assert(not encoded:find(IMAGE_DATA, 1, true), encoded)
    assert(not encoded:find("secret-thought", 1, true), encoded)
    assert(not encoded:find("sig-secret", 1, true), encoded)
    assert(encoded:find("visible", 1, true), encoded)

    local redacted = Fixture.redact({
        messages = {
            image_message(),
            {
                role = "assistant",
                content = {
                    {
                        type = "reasoning",
                        text = "secret-thought",
                        provider = "anthropic",
                        provider_state = { signature = "sig-secret" }
                    }
                }
            }
        }
    })
    encoded = JSON.encode(redacted)
    assert(not encoded:find(IMAGE_DATA, 1, true), encoded)
    assert(not encoded:find("secret-thought", 1, true), encoded)
    assert(not encoded:find("sig-secret", 1, true), encoded)
    -- Replay verification treats redacted sensitive fields as wildcards.
    assert(Fixture.deep_equal(
        { image_message() },
        { redacted.messages[1] }))
end

print("multimodal content tests passed")
