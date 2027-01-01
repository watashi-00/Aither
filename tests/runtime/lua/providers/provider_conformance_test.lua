local Aither = require("aither")
local Errors = require("aither.errors")
local JSON = require("aither.codecs.json")
local OllamaChat = require("aither.providers.ollama.chat")
local OllamaEmbeddings = require("aither.providers.ollama.embeddings")
local OpenAIChat = require("aither.providers.openai.chat")
local OpenAIEmbeddings = require("aither.providers.openai.embeddings")
local CompatibleEmbeddings =
    require("aither.providers.openai_compatible.embeddings")
local AnthropicChat = require("aither.providers.anthropic.chat")
local OpenAIChatResponse = require("aither.providers.openai.chat_response")
local AnthropicChatResponse = require("aither.providers.anthropic.chat_response")
local OllamaChatResponse = require("aither.providers.ollama.chat_response")
local OpenAIChatStream = require("aither.providers.openai.chat_stream")
local AnthropicChatStream = require("aither.providers.anthropic.chat_stream")
local OllamaChatStream = require("aither.providers.ollama.chat_stream")
local ProviderHTTP = require("aither.providers.commons.provider_http")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

local function assert_error_kind(callback, expected_kind, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(Errors.is(err, expected_kind), tostring(err))
    if expected_message then
        assert(tostring(err):find(expected_message, 1, true), tostring(err))
    end
end

local function make_line_response(lines)
    local index = 0
    return {
        read_line = function()
            index = index + 1
            return lines[index]
        end,
        close = function() end
    }
end

assert_error_kind(function()
    OpenAIChatResponse.normalize({
        status = "failed",
        error = { message = "request failed" }
    }, "openai-model")
end, "provider", "request failed")
assert_error_kind(function()
    AnthropicChatResponse.normalize({
        type = "error",
        error = { message = "request failed" }
    }, "anthropic-model")
end, "provider", "request failed")
assert_error_kind(function()
    OllamaChatResponse.normalize({
        error = "model not found"
    }, "ollama-model")
end, "provider", "model not found")

assert_error_kind(function()
    OpenAIChatStream.new(make_line_response({
        "event: error",
        'data: {"error":{"message":"stream failed"}}',
        ""
    }), "openai-model"):next()
end, "provider", "stream failed")
assert_error_kind(function()
    AnthropicChatStream.new(make_line_response({
        "event: error",
        'data: {"type":"error","error":{"message":"stream failed"}}',
        ""
    }), "anthropic-model"):next()
end, "provider", "stream failed")
assert_error_kind(function()
    OllamaChatStream.new(make_line_response({
        '{"error":"stream failed"}'
    }), "ollama-model"):next()
end, "provider", "stream failed")

local function make_http_response(status, body)
    return table.concat({
        "HTTP/1.1 " .. status .. " Test",
        "Content-Length: " .. #body,
        "Connection: close",
        "",
        body
    }, "\r\n")
end

local upstream_error_ok, upstream_error = pcall(function()
    ProviderHTTP.decode_json_response(
        503,
        '{"error":{"message":"provider unavailable"}}',
        "OpenAI chat provider"
    )
end)
assert(not upstream_error_ok)
assert(Errors.is(upstream_error, "upstream_http"))
assert(upstream_error.status == 503)
assert(upstream_error.retryable)

local client_error_ok, client_error = pcall(function()
    ProviderHTTP.decode_json_response(
        400,
        '{"error":{"message":"invalid request"}}',
        "Anthropic chat provider"
    )
end)
assert(not client_error_ok)
assert(Errors.is(client_error, "upstream_http"))
assert(client_error.status == 400)
assert(not client_error.retryable)

-- Credential and rate-limit statuses carry their registry codes so
-- hosts branch on category instead of parsing HTTP status text
-- (#357); other statuses keep the legacy upstream_http kind above.
for _, status in ipairs({ 401, 403 }) do
    local auth_ok, auth_error = pcall(function()
        ProviderHTTP.decode_json_response(
            status,
            '{"error":{"message":"bad credentials"}}',
            "OpenAI chat provider"
        )
    end)
    assert(not auth_ok)
    assert(Errors.is(auth_error, "provider_auth_failed"))
    assert(auth_error.status == status)
    assert(not auth_error.retryable)
end
local rate_ok, rate_error = pcall(function()
    ProviderHTTP.decode_json_response(
        429,
        '{"error":{"message":"slow down"}}',
        "OpenAI chat provider",
        { ["Retry-After"] = "7" }
    )
end)
assert(not rate_ok)
assert(Errors.is(rate_error, "rate_limited"))
assert(rate_error.status == 429)
assert(rate_error.retryable)
assert(rate_error.retry_after == 7)

local failed_transport_provider = OpenAIChat.new({
    model = "openai-transport-failure-model",
    base_url = "http://127.0.0.1:11434",
    transport = {
        monotonic_ms = function()
            return 1
        end,
        open_tcp = function()
            error("connection refused")
        end
    }
})
local transport_error_ok, transport_error = pcall(function()
    failed_transport_provider:chat({
        { role = "user", content = "hello" }
    })
end)
assert(not transport_error_ok)
assert(Errors.is(transport_error, "transport"))
assert(transport_error.retryable)

local function make_provider_transport()
    local state = {
        requests = {}
    }

    local function open_channel(_, _, timeout_ms)
        local position = 1
        local response_bytes
        local closed = false

        return {
            send = function(_, bytes)
                local path = bytes:match("^%u+ ([^ ]+) HTTP/")
                local body = bytes:match("\r\n\r\n(.*)$")
                local payload = body ~= "" and JSON.decode(body) or {}
                local request = {
                    path = path,
                    payload = payload,
                    authorization = bytes:match("\r\nAuthorization: ([^\r\n]+)"),
                    api_key = bytes:match("\r\nx%-api%-key: ([^\r\n]+)"),
                    anthropic_version = bytes:match(
                        "\r\nanthropic%-version: ([^\r\n]+)"
                    ),
                    timeout_ms = timeout_ms
                }
                state.requests[#state.requests + 1] = request
                state.last_request = request

                local response
                if path == "/api/chat" then
                    local last_user_message
                    for _, message in ipairs(payload.messages) do
                        if message.role == "user" then
                            last_user_message = message.content
                        end
                    end
                    response = {
                        model = payload.model,
                        message = {
                            role = "assistant",
                            content = "reply:" .. last_user_message
                        },
                        done_reason = "stop",
                        prompt_eval_count = 2,
                        eval_count = 3
                    }
                elseif path == "/api/embed" then
                    local inputs = payload.input
                    if type(inputs) ~= "table" then
                        inputs = { inputs }
                    end
                    local embeddings = {}
                    for index, input in ipairs(inputs) do
                        embeddings[index] = { #input, 0.5 }
                    end
                    response = {
                        model = payload.model,
                        embeddings = embeddings
                    }
                elseif path == "/v1/responses" then
                    local last_user_message
                    for _, item in ipairs(payload.input) do
                        if item.role == "user" then
                            last_user_message = item.content
                        end
                    end
                    if payload.stream then
                        local stream_response = {
                            id = "resp-conformance",
                            model = payload.model,
                            status = "completed",
                            output = {
                                {
                                    type = "message",
                                    role = "assistant",
                                    content = {
                                        { type = "output_text", text = "streamed" }
                                    }
                                }
                            },
                            usage = {
                                input_tokens = 1,
                                output_tokens = 1,
                                total_tokens = 2
                            }
                        }
                        response = table.concat({
                            "event: response.output_text.delta",
                            'data: {"type":"response.output_text.delta","delta":"streamed"}',
                            "",
                            "event: response.completed",
                            'data: {"type":"response.completed","response":'
                                .. JSON.encode(stream_response) .. "}",
                            "",
                            ""
                        }, "\r\n")
                    elseif type(payload.tools) == "table" and #payload.tools > 0 then
                        response = {
                            id = "resp-conformance",
                            model = payload.model,
                            status = "completed",
                            output = {
                                {
                                    type = "function_call",
                                    call_id = "call-openai",
                                    name = payload.tools[1].name,
                                    arguments = '{"query":"weather"}'
                                }
                            }
                        }
                    else
                        response = {
                            id = "resp-conformance",
                            model = payload.model,
                            status = "completed",
                            output = {
                                {
                                    type = "message",
                                    role = "assistant",
                                    content = {
                                        {
                                            type = "output_text",
                                            text = "reply:" .. (last_user_message or "tool")
                                        }
                                    }
                                }
                            },
                            usage = {
                                input_tokens = 2,
                                output_tokens = 3,
                                total_tokens = 5
                            }
                        }
                    end
                elseif path == "/v1/embeddings" then
                    local data = {}
                    for index = #payload.input, 1, -1 do
                        data[#data + 1] = {
                            index = index - 1,
                            embedding = { #payload.input[index], 0.5 }
                        }
                    end
                    response = {
                        model = payload.model,
                        data = data
                    }
                elseif path == "/v1/messages" then
                    local last_user_message
                    for _, message in ipairs(payload.messages) do
                        if message.role == "user" then
                            if type(message.content) == "string" then
                                last_user_message = message.content
                            else
                                for _, block in ipairs(message.content) do
                                    if block.type == "text" then
                                        last_user_message = block.text
                                    elseif block.type == "tool_result" then
                                        last_user_message = "tool"
                                    end
                                end
                            end
                        end
                    end

                    if payload.stream then
                        local stream_message = {
                            type = "message_start",
                            message = {
                                id = "msg-conformance",
                                type = "message",
                                role = "assistant",
                                model = payload.model,
                                content = {},
                                usage = { input_tokens = 2, output_tokens = 0 }
                            }
                        }
                        response = table.concat({
                            "event: message_start",
                            "data: " .. JSON.encode(stream_message),
                            "",
                            "event: content_block_start",
                            'data: {"type":"content_block_start","index":0,'
                                .. '"content_block":{"type":"text","text":""}}',
                            "",
                            "event: content_block_delta",
                            'data: {"type":"content_block_delta","index":0,'
                                .. '"delta":{"type":"text_delta","text":"streamed"}}',
                            "",
                            "event: content_block_stop",
                            'data: {"type":"content_block_stop","index":0}',
                            "",
                            "event: message_delta",
                            'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},'
                                .. '"usage":{"output_tokens":3}}',
                            "",
                            "event: message_stop",
                            'data: {"type":"message_stop"}',
                            "",
                            ""
                        }, "\r\n")
                    elseif state.force_tool_call then
                        state.force_tool_call = false
                        response = {
                            id = "msg-conformance",
                            type = "message",
                            role = "assistant",
                            model = payload.model,
                            content = {
                                {
                                    type = "tool_use",
                                    id = "toolu-openai",
                                    name = payload.tools[1].name,
                                    input = { query = "weather" }
                                }
                            },
                            stop_reason = "tool_use",
                            usage = { input_tokens = 2, output_tokens = 3 }
                        }
                    else
                        response = {
                            id = "msg-conformance",
                            type = "message",
                            role = "assistant",
                            model = payload.model,
                            content = {
                                { type = "text", text = "reply:" .. (last_user_message or "tool") }
                            },
                            stop_reason = "end_turn",
                            usage = { input_tokens = 2, output_tokens = 3 }
                        }
                    end
                elseif path:match("^/v1/models/") then
                    local model_id = path:match("^/v1/models/(.+)$")
                    response = {
                        id = model_id == "anthropic-model-alias"
                            and "claude-canonical-model-2026-01-01"
                            or model_id
                    }
                else
                    error("Unexpected Ollama path: " .. tostring(path))
                end

                local response_body = state.response_override
                local response_status = state.response_status or "200"
                if response_body then
                    state.response_override = nil
                    state.response_status = nil
                else
                    response_body = type(response) == "string"
                        and response or JSON.encode(response)
                end
                response_bytes = make_http_response(response_status, response_body)
            end,
            receive = function(_, capacity, receive_timeout_ms)
                assert(receive_timeout_ms <= timeout_ms)
                if position > #response_bytes then
                    return nil
                end

                local chunk = response_bytes:sub(position, position + capacity - 1)
                position = position + #chunk
                return chunk
            end,
            close = function()
                closed = true
            end,
            is_closed = function()
                return closed
            end
        }
    end

    return {
        open_tcp = open_channel,
        open_tls = open_channel,
        monotonic_ms = function()
            return math.floor(os.clock() * 1000)
        end
    }, state
end

local function make_fake_chat_provider(model)
    local state = {}
    local provider = {
        chat = function(_, messages, options)
            state.messages = messages
            state.options = options
            local latest_user_message
            for _, message in ipairs(messages) do
                if message.role == "user" then
                    latest_user_message = message.content
                end
            end
            return {
                message = {
                    role = "assistant",
                    content = "reply:" .. latest_user_message
                },
                model = model,
                finish_reason = "stop",
                usage = {
                    prompt_tokens = 2,
                    completion_tokens = 3,
                    total_tokens = 5
                }
            }
        end
    }

    return provider, function()
        return state.messages, state.options
    end
end

local function make_ollama_chat_provider(model)
    local transport, state = make_provider_transport()
    local provider = OllamaChat.new({
        model = model,
        transport = transport
    })

    return provider, function()
        local request = state.last_request
        return request.payload.messages, request.payload, request
    end
end

local function make_openai_chat_provider(model, api_key)
    local transport, state = make_provider_transport()
    local provider = OpenAIChat.new({
        model = model,
        base_url = "http://127.0.0.1:11434/v1",
        api_key = api_key,
        transport = transport
    })

    return provider, function()
        local request = state.last_request
        return request.payload.input, request.payload, request
    end, state, transport
end

local function make_openai_stream_provider(model)
    local transport, state = make_provider_transport()
    local provider = OpenAIChat.new({
        model = model,
        base_url = "http://127.0.0.1:11434/v1",
        transport = transport
    })
    return provider, state, transport
end

local function make_anthropic_chat_provider(model, api_key)
    local transport, state = make_provider_transport()
    local provider = AnthropicChat.new({
        model = model,
        api_key = api_key,
        base_url = "http://127.0.0.1:11434",
        max_tokens = 96,
        transport = transport
    })
    return provider, state, transport
end

local function run_chat_conformance(name, provider_factory, model)
    local provider, observe = provider_factory(model)
    local runtime = Aither.new({
        timeout = 3,
        aitherons_enabled = true,
        max_resident_aitherons = 1,
        chat_provider = provider
    })
    runtime:start()

    local response = runtime:chat({
        { role = "system", content = "Be concise." },
        { role = "user", content = "hello" }
    }, {
        options = { temperature = 0.25 }
    })
    assert(response.model == model, name .. ": model was not preserved")
    assert(response.message.role == "assistant", name .. ": invalid assistant role")
    assert(response.message.content == "reply:hello", name .. ": response was not normalized")
    assert(response.finish_reason == "stop", name .. ": finish reason was not preserved")
    assert(response.usage.prompt_tokens == 2, name .. ": prompt usage was not normalized")
    assert(response.usage.completion_tokens == 3, name .. ": completion usage was not normalized")
    assert(response.usage.total_tokens == 5, name .. ": total usage was not normalized")

    local messages, options, request = observe()
    assert(#messages == 2, name .. ": messages were not passed to the provider")
    assert(messages[2].content == "hello", name .. ": input order/content changed")
    if request then
        local temperature = request.payload.options
            and request.payload.options.temperature
            or request.payload.temperature
        assert(temperature == 0.25, name .. ": generation option was lost")
        assert(request.timeout_ms == 3000, name .. ": configured timeout was not applied")
    else
        assert(options.timeout == 3, name .. ": configured timeout was not applied")
        assert(options.options.temperature == 0.25, name .. ": generation option was lost")
    end

    local aitheron_id = runtime:create_aitheron({
        name = "conformance",
        instructions = "Remember the conversation."
    })
    runtime:aitheron_chat(aitheron_id, { role = "user", content = "first" })
    local second_response = runtime:aitheron_chat(
        aitheron_id,
        { role = "user", content = "second" }
    )
    assert(second_response.message.content == "reply:second", name .. ": Aitheron chat failed")

    messages = observe()
    assert(#messages == 4, name .. ": Aitheron history was not retained")
    assert(messages[1].role == "system", name .. ": Aitheron instructions were omitted")
    assert(messages[2].content == "first", name .. ": first user turn was omitted")
    assert(messages[3].content == "reply:first", name .. ": first assistant turn was omitted")
    assert(messages[4].content == "second", name .. ": latest user turn was omitted")
    runtime:stop()
end

local function make_fake_embedding_provider(model)
    local state = {
        inputs = {}
    }
    local provider = {
        embed = function(_, input, options)
            assert(options.timeout == 3)
            state.inputs[#state.inputs + 1] = input
            return {
                vector = { #input, 0.5 },
                model = model
            }
        end
    }

    return provider, function()
        return state.inputs
    end, "sequential"
end

local function make_ollama_embedding_provider(model)
    local transport, state = make_provider_transport()
    local provider = OllamaEmbeddings.new({
        model = model,
        transport = transport
    })

    return provider, function()
        return state.requests
    end, "native"
end

local function make_openai_embedding_provider(model)
    local transport, state = make_provider_transport()
    local provider = OpenAIEmbeddings.new({
        model = model,
        base_url = "http://127.0.0.1:11434/v1",
        transport = transport
    })

    return provider, function()
        return state.requests
    end, "embeddings_api"
end

local function make_compatible_embedding_provider(model)
    local transport, state = make_provider_transport()
    local provider = CompatibleEmbeddings.new({
        model = model,
        base_url = "http://127.0.0.1:11434/v1",
        transport = transport
    })

    return provider, function()
        return state.requests
    end, "embeddings_api"
end

local function run_embedding_conformance(name, provider_factory, model)
    local provider, observe, batch_mode = provider_factory(model)
    local runtime = Aither.new({
        timeout = 3,
        embedding_provider = provider
    })
    runtime:start()

    local single = runtime:embed("single")
    assert(single.model == model, name .. ": model was not preserved")
    assert(single.dimensions == 2, name .. ": dimensions were not normalized")
    assert(single.vector[1] == #"single", name .. ": single embedding was incorrect")

    local batch = runtime:embed_many({ "first", "second-longer" })
    assert(#batch == 2, name .. ": batch result count changed")
    assert(batch[1].vector[1] == #"first", name .. ": first result was out of order")
    assert(batch[2].vector[1] == #"second-longer", name .. ": second result was out of order")
    assert(batch[1].model == model and batch[2].model == model, name .. ": batch model changed")

    local calls = observe()
    if batch_mode == "native" then
        assert(#calls == 2, "Ollama: batch should use one native request")
        assert(calls[1].payload.input == "single", "Ollama: single input shape changed")
        assert(calls[2].payload.input[1] == "first", "Ollama: first batch input changed")
        assert(calls[2].payload.input[2] == "second-longer", "Ollama: second batch input changed")
    elseif batch_mode == "embeddings_api" then
        assert(#calls == 2, name .. ": batch should use one native request")
        assert(calls[1].payload.input[1] == "single", name .. ": single input shape changed")
        assert(calls[2].payload.input[1] == "first", name .. ": first batch input changed")
        assert(calls[2].payload.input[2] == "second-longer", name .. ": second batch input changed")
    else
        assert(batch_mode == "sequential", name .. ": unexpected batch mode")
        assert(#calls == 3, "fake provider: batch should fall back to single embeddings")
        assert(calls[1] == "single" and calls[2] == "first" and calls[3] == "second-longer")
    end

    runtime:stop()
end

run_chat_conformance("fake provider", make_fake_chat_provider, "fake-chat-model")
run_chat_conformance("Ollama", make_ollama_chat_provider, "ollama-chat-model")
run_chat_conformance("OpenAI", make_openai_chat_provider, "openai-chat-model")

local ollama_options_provider, observe_ollama_options =
    make_ollama_chat_provider("ollama-options-model")
ollama_options_provider:chat({
    { role = "user", content = "use a supported option" }
}, {
    options = { repeat_penalty = 1.1 }
})
local _, ollama_options_payload = observe_ollama_options()
assert(ollama_options_payload.options.repeat_penalty == 1.1)
assert_error(function()
    ollama_options_provider:chat({
        { role = "user", content = "reject an unsupported option" }
    }, {
        options = { unsupported_parameter = true }
    })
end, "does not support generation option: unsupported_parameter")
assert_error(function()
    ollama_options_provider:chat({
        { role = "user", content = "use the streaming method" }
    }, {
        stream = true
    })
end, "use chat_stream")

run_embedding_conformance("fake provider", make_fake_embedding_provider, "fake-embedding-model")
run_embedding_conformance("Ollama", make_ollama_embedding_provider, "ollama-embedding-model")
run_embedding_conformance("OpenAI", make_openai_embedding_provider, "openai-embedding-model")
run_embedding_conformance(
    "OpenAI-compatible",
    make_compatible_embedding_provider,
    "compatible-embedding-model"
)

local ollama_embedding_error_transport, ollama_embedding_error_state =
    make_provider_transport()
local ollama_embedding_error_provider = OllamaEmbeddings.new({
    model = "ollama-embedding-error-model",
    transport = ollama_embedding_error_transport
})
ollama_embedding_error_state.response_override =
    '{"error":"embedding model failed"}'
assert_error_kind(function()
    ollama_embedding_error_provider:embed("test")
end, "provider", "embedding model failed")

local openai_embedding_error_transport, openai_embedding_error_state =
    make_provider_transport()
local openai_embedding_error_provider = OpenAIEmbeddings.new({
    model = "openai-embedding-error-model",
    base_url = "http://127.0.0.1:11434/v1",
    transport = openai_embedding_error_transport
})
openai_embedding_error_state.response_override =
    '{"error":{"message":"embedding request failed"}}'
assert_error_kind(function()
    openai_embedding_error_provider:embed("test")
end, "provider", "embedding request failed")

local openai_stream_provider, openai_stream_state, openai_stream_transport =
    make_openai_stream_provider("openai-stream-model")
local openai_stream = openai_stream_provider:chat_stream({
    { role = "user", content = "stream" }
}, {
    options = { temperature = 0.2 }
})
local first_stream_event = openai_stream:next()
assert(first_stream_event.type == "delta")
assert(first_stream_event.content == "streamed")
local completed_stream_event = openai_stream:next()
assert(completed_stream_event.type == "completed")
assert(completed_stream_event.response.message.content == "streamed")
assert(openai_stream:next() == nil)
assert(openai_stream_state.last_request.payload.store == false)
assert(openai_stream_state.last_request.payload.temperature == 0.2)

local tool_provider, tool_state = make_openai_stream_provider("openai-tool-model")
local tool_response = tool_provider:chat({
    {
        role = "assistant",
        content = "",
        tool_calls = {
            {
                id = "call-input",
                name = "lookup",
                arguments = { query = "weather" }
            }
        }
    },
    {
        role = "tool",
        tool_call_id = "call-input",
        content = { temperature = 20 }
    }
}, {
    tools = {
        {
            type = "function",
            ["function"] = {
                name = "lookup",
                description = "Look up a value",
                parameters = { type = "object" }
            }
        }
    },
    response_format = {
        type = "json_schema",
        schema = { type = "object" }
    },
    options = { max_output_tokens = 42 }
})
assert(tool_response.message.tool_calls[1].id == "call-openai")
assert(tool_response.message.tool_calls[1].name == "lookup")
assert(tool_response.message.tool_calls[1].arguments.query == "weather")
local tool_payload = tool_state.last_request.payload
assert(tool_payload.input[1].type == "function_call")
assert(tool_payload.input[2].type == "function_call_output")
assert(tool_payload.input[2].output == '{"temperature":20}')
assert(tool_payload.tools[1].name == "lookup")
assert(tool_payload.text.format.name == "aither_response")
assert(tool_payload.max_output_tokens == 42)
assert_error(function()
    tool_provider:chat({
        { role = "user", content = "unsupported option" }
    }, {
        options = { frequency_penalty = 0.5 }
    })
end, "does not support generation option: frequency_penalty")

local readiness_provider = make_openai_stream_provider("openai-readiness-model")
assert(readiness_provider:ready_async({
    timeout = 1,
    total_timeout = 1,
    _aither_transport = openai_stream_transport
}))

local anthropic_provider, anthropic_state, anthropic_transport =
    make_anthropic_chat_provider("anthropic-chat-model", "test-anthropic-key")
assert(anthropic_provider.supports_tools)
assert(anthropic_provider.supports_structured_output)
assert(not anthropic_provider.service_option_allowlist.temperature)
local anthropic_runtime = Aither.new({
    timeout = 3,
    chat_provider = anthropic_provider
})
anthropic_runtime:start()
local anthropic_response = anthropic_runtime:chat({
    { role = "system", content = "Be concise." },
    { role = "user", content = "hello" }
})
assert(anthropic_response.message.content == "reply:hello")
assert(anthropic_response.finish_reason == "stop")
assert(anthropic_response.usage.prompt_tokens == 2)
assert(anthropic_response.usage.completion_tokens == 3)
local anthropic_request = anthropic_state.last_request
assert(anthropic_request.path == "/v1/messages")
assert(anthropic_request.payload.system == "Be concise.")
assert(#anthropic_request.payload.messages == 1)
assert(anthropic_request.payload.messages[1].role == "user")
assert(anthropic_request.payload.max_tokens == 96)
assert(anthropic_provider.supported_chat_options.max_output_tokens)
assert(anthropic_provider.service_option_allowlist.max_output_tokens)
-- The provider-neutral max_output_tokens maps onto the Messages API
-- max_tokens field, at the top level and in the nested service form.
anthropic_runtime:chat({
    { role = "user", content = "hello" }
}, { max_output_tokens = 42 })
assert(anthropic_state.last_request.payload.max_tokens == 42)
anthropic_runtime:chat({
    { role = "user", content = "hello" }
}, { options = { max_output_tokens = 43 } })
assert(anthropic_state.last_request.payload.max_tokens == 43)
-- Both names with the same value agree; differing values conflict
-- explicitly instead of one silently winning.
anthropic_runtime:chat({
    { role = "user", content = "hello" }
}, { max_output_tokens = 44, max_tokens = 44 })
assert(anthropic_state.last_request.payload.max_tokens == 44)
assert_error(function()
    anthropic_runtime:chat({
        { role = "user", content = "hello" }
    }, { max_output_tokens = 44, max_tokens = 45 })
end, "max_output_tokens and max_tokens conflict")
assert_error(function()
    anthropic_provider:chat({
        { role = "user", content = "hello" }
    }, { options = { max_output_tokens = 44, max_tokens = 45 } })
end, "max_output_tokens and max_tokens conflict")
assert(anthropic_request.api_key == "test-anthropic-key")
assert(anthropic_request.anthropic_version == "2026-10-21")

local anthropic_tool_provider, anthropic_tool_state =
    make_anthropic_chat_provider("anthropic-tool-model")
anthropic_tool_state.force_tool_call = true
local anthropic_tool_runtime = Aither.new({
    timeout = 3,
    chat_provider = anthropic_tool_provider,
    tools = { allow = { "lookup" } }
})
anthropic_tool_runtime:register_tool({
    name = "lookup",
    description = "Look up a value",
    input_schema = { type = "object" },
    handler = function(arguments)
        assert(arguments.query == "weather")
        return { temperature = 20 }
    end
})
anthropic_tool_runtime:start()
local anthropic_tool_result = anthropic_tool_runtime:chat({
    { role = "user", content = "What is the weather?" }
})
assert(anthropic_tool_result.message.content == "reply:tool")
assert(#anthropic_tool_state.requests == 2)
local anthropic_runtime_followup =
    anthropic_tool_state.requests[2].payload.messages
assert(anthropic_runtime_followup[2].role == "assistant")
assert(anthropic_runtime_followup[2].content[1].type == "tool_use")
assert(anthropic_runtime_followup[3].role == "user")
assert(anthropic_runtime_followup[3].content[1].type == "tool_result")
assert(anthropic_runtime_followup[3].content[1].content == '{"temperature":20}')
anthropic_tool_runtime:stop()

anthropic_state.force_tool_call = true
local anthropic_tool_response = anthropic_provider:chat({
    { role = "user", content = "What is the weather?" }
}, {
    tools = {
        {
            type = "function",
            ["function"] = {
                name = "lookup",
                description = "Look up a value",
                parameters = { type = "object" }
            }
        }
    },
    options = { max_tokens = 64 }
})
assert(anthropic_tool_response.finish_reason == "tool_calls")
assert(anthropic_tool_response.message.tool_calls[1].id == "toolu-openai")
assert(anthropic_tool_response.message.tool_calls[1].arguments.query == "weather")
local anthropic_tool_request = anthropic_state.last_request
assert(anthropic_tool_request.payload.tools[1].input_schema.type == "object")
assert(anthropic_tool_request.payload.max_tokens == 64)

anthropic_provider:chat({
    {
        role = "assistant",
        content = "",
        tool_calls = {
            {
                id = "toolu-previous",
                name = "lookup",
                arguments = { query = "weather" }
            }
        }
    },
    {
        role = "tool",
        tool_call_id = "toolu-previous",
        content = { temperature = 20 }
    }
}, {
    tools = {
        {
            type = "function",
            ["function"] = {
                name = "lookup",
                parameters = { type = "object" }
            }
        }
    }
})
local anthropic_followup = anthropic_state.last_request.payload.messages
assert(anthropic_followup[1].role == "assistant")
assert(anthropic_followup[1].content[1].type == "tool_use")
assert(anthropic_followup[2].role == "user")
assert(anthropic_followup[2].content[1].type == "tool_result")
assert(anthropic_followup[2].content[1].content == '{"temperature":20}')

anthropic_provider:chat({
    { role = "user", content = "Return JSON." }
}, {
    response_format = {
        type = "json_schema",
        schema = { type = "object" }
    },
    options = { max_tokens = 80 }
})
local structured_request = anthropic_state.last_request.payload
assert(structured_request.output_config.format.type == "json_schema")
assert(structured_request.output_config.format.schema.type == "object")

assert_error(function()
    anthropic_provider:chat({
        { role = "user", content = "temperature?" }
    }, {
        options = { temperature = 0.2 }
    })
end, "does not support generation option: temperature")

local anthropic_stream = anthropic_provider:chat_stream({
    { role = "user", content = "stream" }
}, {
    options = { max_tokens = 48 }
})
local anthropic_delta = anthropic_stream:next()
assert(anthropic_delta.type == "delta")
assert(anthropic_delta.content == "streamed")
local anthropic_completed = anthropic_stream:next()
assert(anthropic_completed.type == "completed")
assert(anthropic_completed.response.message.content == "streamed")
assert(anthropic_completed.response.usage.total_tokens == 5)
assert(anthropic_stream:next() == nil)

assert(anthropic_provider:ready_async({
    timeout = 1,
    total_timeout = 1,
    _aither_transport = anthropic_transport
}))
local anthropic_alias_provider, _, anthropic_alias_transport =
    make_anthropic_chat_provider("anthropic-model-alias", "test-anthropic-key")
assert(anthropic_alias_provider:ready_async({
    timeout = 1,
    total_timeout = 1,
    _aither_transport = anthropic_alias_transport
}))
anthropic_runtime:stop()

local keyed_provider, keyed_observe = make_openai_chat_provider(
    "openai-keyed-model",
    "test-api-key"
)
keyed_provider:chat({ { role = "user", content = "auth" } })
local _, _, keyed_request = keyed_observe()
assert(keyed_request.authorization == "Bearer test-api-key")

local error_provider, _, error_state = make_openai_chat_provider("openai-error-model")
error_state.response_override = '{"error":{"message":"invalid API key"}}'
error_state.response_status = "401"
assert_error(function()
    error_provider:chat({ { role = "user", content = "auth" } })
end, "OpenAI chat provider API returned HTTP 401: invalid API key")

local async_transport, async_transport_state = make_provider_transport()
local async_embedding_provider = OllamaEmbeddings.new({
    model = "ollama-async-embedding-model",
    transport = async_transport
})
local async_runtime = Aither.new({
    timeout = 3,
    embedding_provider = async_embedding_provider
})
async_runtime:start()
local async_embedding
local async_coroutine = coroutine.create(function()
    async_embedding = async_runtime:embed_async("async-input", async_transport)
end)
local async_ok, async_error = coroutine.resume(async_coroutine)
assert(async_ok, tostring(async_error))
assert(coroutine.status(async_coroutine) == "dead")
assert(async_embedding.model == "ollama-async-embedding-model")
assert(async_embedding.vector[1] == #"async-input")
assert(#async_transport_state.requests == 1)
async_runtime:stop()

local async_openai_transport, async_openai_state = make_provider_transport()
local async_openai_provider = OpenAIEmbeddings.new({
    model = "openai-async-embedding-model",
    base_url = "http://127.0.0.1:11434/v1",
    transport = async_openai_transport
})
local async_openai_runtime = Aither.new({
    timeout = 3,
    embedding_provider = async_openai_provider
})
async_openai_runtime:start()
local async_openai_embedding
local async_openai_coroutine = coroutine.create(function()
    async_openai_embedding =
        async_openai_runtime:embed_async("async-openai-input", async_openai_transport)
end)
local async_openai_ok, async_openai_error = coroutine.resume(async_openai_coroutine)
assert(async_openai_ok, tostring(async_openai_error))
assert(coroutine.status(async_openai_coroutine) == "dead")
assert(async_openai_embedding.model == "openai-async-embedding-model")
assert(async_openai_embedding.vector[1] == #"async-openai-input")
assert(#async_openai_state.requests == 1)
local async_openai_batch
local async_openai_batch_coroutine = coroutine.create(function()
    async_openai_batch = async_openai_runtime:embed_many_async(
        { "async-first", "async-second" },
        async_openai_transport
    )
end)
local async_batch_ok, async_batch_error = coroutine.resume(async_openai_batch_coroutine)
assert(async_batch_ok, tostring(async_batch_error))
assert(coroutine.status(async_openai_batch_coroutine) == "dead")
assert(#async_openai_batch == 2)
assert(async_openai_batch[1].vector[1] == #"async-first")
assert(async_openai_batch[2].vector[1] == #"async-second")
assert(#async_openai_state.requests == 2)
async_openai_runtime:stop()

local non_streaming_provider = make_fake_chat_provider("no-stream-model")
local non_streaming_runtime = Aither.new({
    timeout = 3,
    chat_provider = non_streaming_provider
})
non_streaming_runtime:start()
assert_error(function()
    non_streaming_runtime:chat_stream({
        { role = "user", content = "stream unsupported" }
    })
end, "does not support streaming")
non_streaming_runtime:stop()

local invalid_embedding_runtime = Aither.new({
    timeout = 3,
    embedding_provider = {
        embed = function()
            return {
                vector = { 0.1, [3] = 0.3 },
                model = "invalid-model"
            }
        end
    }
})
invalid_embedding_runtime:start()
assert_error(function()
    invalid_embedding_runtime:embed("invalid")
end, "invalid vector shape")
invalid_embedding_runtime:stop()

local invalid_chat_runtime = Aither.new({
    timeout = 3,
    chat_provider = {
        chat = function()
            return {
                message = { role = "user", content = "not an assistant response" },
                model = "invalid-chat-model"
            }
        end
    }
})
invalid_chat_runtime:start()
assert_error(function()
    invalid_chat_runtime:chat({
        { role = "user", content = "invalid response" }
    })
end, "invalid assistant message")
invalid_chat_runtime:stop()

print("provider conformance tests passed")
