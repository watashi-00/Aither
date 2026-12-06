local Aither = require("aither")
local JSON = require("aither.codecs.json")
local OllamaChat = require("aither.providers.ollama_chat")
local OllamaEmbeddings = require("aither.providers.ollama_embeddings")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

local function make_http_response(status, body)
    return table.concat({
        "HTTP/1.1 " .. status .. " Test",
        "Content-Length: " .. #body,
        "Connection: close",
        "",
        body
    }, "\r\n")
end

local function make_ollama_transport()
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
                local payload = JSON.decode(body)
                local request = {
                    path = path,
                    payload = payload,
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
                else
                    error("Unexpected Ollama path: " .. tostring(path))
                end

                response_bytes = make_http_response("200", JSON.encode(response))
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
    local transport, state = make_ollama_transport()
    local provider = OllamaChat.new({
        model = model,
        transport = transport
    })

    return provider, function()
        local request = state.last_request
        return request.payload.messages, request.payload, request
    end
end

local function run_chat_conformance(name, provider_factory, model)
    local provider, observe = provider_factory(model)
    local runtime = Aither.new({
        debug = false,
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
        assert(request.payload.options.temperature == 0.25, name .. ": generation option was lost")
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
    local transport, state = make_ollama_transport()
    local provider = OllamaEmbeddings.new({
        model = model,
        transport = transport
    })

    return provider, function()
        return state.requests
    end, "native"
end

local function run_embedding_conformance(name, provider_factory, model)
    local provider, observe, batch_mode = provider_factory(model)
    local runtime = Aither.new({
        debug = false,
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
    else
        assert(batch_mode == "sequential", name .. ": unexpected batch mode")
        assert(#calls == 3, "fake provider: batch should fall back to single embeddings")
        assert(calls[1] == "single" and calls[2] == "first" and calls[3] == "second-longer")
    end

    runtime:stop()
end

run_chat_conformance("fake provider", make_fake_chat_provider, "fake-chat-model")
run_chat_conformance("Ollama", make_ollama_chat_provider, "ollama-chat-model")
run_embedding_conformance("fake provider", make_fake_embedding_provider, "fake-embedding-model")
run_embedding_conformance("Ollama", make_ollama_embedding_provider, "ollama-embedding-model")

local async_transport, async_transport_state = make_ollama_transport()
local async_embedding_provider = OllamaEmbeddings.new({
    model = "ollama-async-embedding-model",
    transport = async_transport
})
local async_runtime = Aither.new({
    debug = false,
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

local non_streaming_provider = make_fake_chat_provider("no-stream-model")
local non_streaming_runtime = Aither.new({
    debug = false,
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
    debug = false,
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
    debug = false,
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
