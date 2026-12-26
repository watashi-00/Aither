local Aither = require("aither")
local HostBootstrap = require("aither.host.bootstrap")
local HTTP = require("aither.protocols.http")
local HTTPResponse = require("aither.protocols.http.response")
local JSON = require("aither.codecs.json")
local OllamaChat = require("aither.providers.ollama.chat")
local OllamaEmbeddings = require("aither.providers.ollama.embeddings")
local Extensions = require("aither.core.extensions")
local ExtensionFunctions = require("aither.core.extensions.functions")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

assert(Extensions.COMPATIBILITY_VERSION == 1)

local valid_manifest, validated_entrypoint, valid_info =
    Extensions.validate_manifest({
        name = "example.manifest-v2",
        version = "1.0.0",
        aither_version = "0.7.0",
        compatibility = 1,
        entrypoint = "init",
        requires = { "com.acme.base >= 1.0" },
        provides = {
            chat_provider = { "ollama" },
            embedding_provider = { "ollama" }
        }
    })
assert(valid_manifest)
assert(validated_entrypoint == "init")
assert(valid_info.aither_version == "0.7.0")
assert(valid_info.compatibility == 1)
assert(valid_info.deprecated == false)
assert(valid_info.warning == nil)

-- An older aither_version alone does not deprecate: compatibility gates
-- loading, aither_version only records what the extension targets.
local older_target_valid, _, older_target_info =
    Extensions.validate_manifest({
        name = "example.older-target",
        version = "1.0.0",
        aither_version = "0.1.0",
        compatibility = 1,
        entrypoint = "init"
    })
assert(older_target_valid)
assert(older_target_info.deprecated == false)
assert(older_target_info.warning == nil)

-- Compatibility below the current level is deprecated, not rejected.
local deprecated_valid, _, deprecated_info = Extensions.validate_manifest({
    name = "example.deprecated",
    version = "1.0.0",
    aither_version = "0.6.0",
    compatibility = 0,
    entrypoint = "init"
})
assert(deprecated_valid)
assert(deprecated_info.compatibility == 0)
assert(deprecated_info.deprecated == true)
assert(deprecated_info.warning:find("example.deprecated", 1, true))
assert(deprecated_info.warning:find("deprecated", 1, true))
assert(deprecated_info.warning:find("still loads", 1, true))
assert(deprecated_info.warning:find("compatibility 1", 1, true))

-- Compatibility above the current level needs a newer Runtime.
local future_valid, future_error = Extensions.validate_manifest({
    name = "example.future",
    version = "1.0.0",
    aither_version = "0.8.0",
    compatibility = 2,
    entrypoint = "init"
})
assert(not future_valid)
assert(future_error:find("requires Aither compatibility 2", 1, true))
assert(future_error:find("provides compatibility 1", 1, true))
assert(future_error:find("update Aither", 1, true))

-- The legacy aither_api range is gone, alone or beside the new fields.
for _, legacy_manifest in ipairs({
    {
        name = "example.legacy-api",
        version = "1.0.0",
        aither_api = ">=1, <2",
        entrypoint = "init"
    },
    {
        name = "example.legacy-api-beside-new",
        version = "1.0.0",
        aither_version = "0.7.0",
        compatibility = 1,
        aither_api = ">=1, <2",
        entrypoint = "init"
    }
}) do
    local legacy_valid, legacy_error =
        Extensions.validate_manifest(legacy_manifest)
    assert(not legacy_valid)
    assert(legacy_error:find("aither_api is no longer supported", 1, true))
    assert(legacy_error:find("aither_version and compatibility", 1, true))
end

for _, invalid_version_manifest in ipairs({
    {
        manifest = {
            name = "example.missing-aither-version",
            version = "1.0.0",
            compatibility = 1,
            entrypoint = "init"
        },
        expected = "requires aither_version"
    },
    {
        manifest = {
            name = "example.invalid-aither-version",
            version = "1.0.0",
            aither_version = 7,
            compatibility = 1,
            entrypoint = "init"
        },
        expected = "requires aither_version"
    },
    {
        manifest = {
            name = "example.missing-compatibility",
            version = "1.0.0",
            aither_version = "0.7.0",
            entrypoint = "init"
        },
        expected = "compatibility must be a non-negative integer"
    },
    {
        manifest = {
            name = "example.string-compatibility",
            version = "1.0.0",
            aither_version = "0.7.0",
            compatibility = "1",
            entrypoint = "init"
        },
        expected = "compatibility must be a non-negative integer"
    },
    {
        manifest = {
            name = "example.fractional-compatibility",
            version = "1.0.0",
            aither_version = "0.7.0",
            compatibility = 1.5,
            entrypoint = "init"
        },
        expected = "compatibility must be a non-negative integer"
    },
    {
        manifest = {
            name = "example.negative-compatibility",
            version = "1.0.0",
            aither_version = "0.7.0",
            compatibility = -1,
            entrypoint = "init"
        },
        expected = "compatibility must be a non-negative integer"
    }
}) do
    local invalid_valid, invalid_error =
        Extensions.validate_manifest(invalid_version_manifest.manifest)
    assert(not invalid_valid, invalid_version_manifest.manifest.name)
    assert(
        invalid_error:find(invalid_version_manifest.expected, 1, true),
        invalid_error
    )
end

local invalid_requires_manifest = {
    name = "example.invalid-requires",
    version = "1.0.0",
    aither_version = "0.7.0",
    compatibility = 1,
    entrypoint = "init",
    requires = "com.acme.base >= 1.0"
}
local valid_requires, requires_error = Extensions.validate_manifest(invalid_requires_manifest)
assert(not valid_requires)
assert(requires_error:find("requires", 1, true))

local default_host_runtime = HostBootstrap({})
assert(default_host_runtime.aitherons == nil)
assert(default_host_runtime.config.chat_provider == nil)
assert(default_host_runtime.config.embedding_provider == nil)
assert(default_host_runtime.config.vector_store == nil)
assert(not default_host_runtime.config.aitherons_enabled)
assert(default_host_runtime.config.max_aitheron_history_turns == 100)
assert_error(function()
    Aither.new({
        timeout = 3,
        max_aitheron_history_turns = 0
    })
end, "max_aitheron_history_turns must be a positive integer")

local custom_provider_module_path = assert(package.searchpath(
    "fixtures.lua.custom_chat_provider",
    package.path
))
local custom_provider_runtime = HostBootstrap({
    timeout = 3,
    chat = {
        provider = "custom",
        module_path = custom_provider_module_path,
        model = "custom-test-model"
    }
})
custom_provider_runtime:start()
local custom_provider_response = custom_provider_runtime:chat({
    { role = "user", content = "hello" }
})
assert(custom_provider_response.model == "custom-test-model")
assert(custom_provider_response.message.content == "custom:hello")
custom_provider_runtime:stop()

local custom_embedding_runtime = HostBootstrap({
    timeout = 3,
    embedding = {
        provider = "custom",
        module_path = custom_provider_module_path,
        model = "custom-embedding-model"
    }
})
custom_embedding_runtime:start()
local custom_embedding = custom_embedding_runtime:embed("custom")
assert(custom_embedding.model == "custom-embedding-model")
assert(custom_embedding.vector[1] == #"custom")
custom_embedding_runtime:stop()

local custom_vector_store_module_path = assert(package.searchpath(
    "fixtures.lua.custom_vector_store",
    package.path
))
local custom_vector_store_runtime = HostBootstrap({
    timeout = 3,
    vector_store = {
        provider = "custom",
        module_path = custom_vector_store_module_path,
        namespace = "conformance"
    }
})
local custom_vector_store = custom_vector_store_runtime.config.vector_store
assert(type(custom_vector_store.upsert) == "function")
assert(type(custom_vector_store.search) == "function")
assert(custom_vector_store.options.namespace == "conformance")
assert(custom_vector_store.options.module_path == nil)

assert_error(function()
    Aither.new({
        timeout = 3,
        vector_store = {
            upsert = function() end
        }
    })
end, "vector_store must expose upsert and search functions")

local missing_provider_module_path = custom_provider_module_path:gsub(
    "custom_chat_provider%.lua$",
    "missing_chat_provider.lua"
)
assert_error(function()
    HostBootstrap({
        timeout = 3,
        chat = {
            provider = "missing",
            module_path = missing_provider_module_path
        }
    })
end, "Unable to load custom chat provider module")

assert_error(function()
    HostBootstrap({
        timeout = 3,
        chat = {
            provider = "invalid",
            module_path = custom_provider_module_path:gsub(
                "custom_chat_provider%.lua$",
                "invalid_provider.lua"
            )
        }
    })
end, "Custom chat provider module must return a table with a new function")

local provider = {
    embed = function(_, input, options)
        assert(input == "hello")
        assert(options.timeout == 3)
        return {
            vector = { 0.1, 0.2, 0.3 },
            model = "fake-embeddings-v1"
        }
    end
}

local runtime = Aither.new({
    max_resident_aitherons = 10,
    timeout = 3,
    embedding_provider = provider
})

assert(runtime.aitherons == nil)
assert(runtime:status() == "CREATED")
assert_error(function() runtime:embed("hello") end, "RUNNING")

runtime:start()
assert(runtime:status() == "RUNNING")
assert_error(function()
    runtime:create_aitheron({ name = "not-enabled" })
end, "Aitheron management is not enabled")
assert_error(function() runtime:chat({ { role = "user", content = "hello" } }) end, "No chat provider")

local result = runtime:embed("hello")
assert(result.model == "fake-embeddings-v1")
assert(result.dimensions == 3)
assert(#result.vector == 3)

assert_error(function() runtime:embed("  ") end, "non-empty string")

runtime:stop()
assert(runtime:status() == "STOPPED")
assert_error(function() runtime:embed("hello") end, "RUNNING")
assert_error(function()
    runtime:chat({ { role = "user", content = "hello" } })
end, "RUNNING")

local no_provider = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
no_provider:start()
assert_error(function() no_provider:embed("hello") end, "No embedding provider")

assert_error(function()
    Aither.new({ max_resident_aitherons = 0, timeout = 1 })
end, "max_resident_aitherons")
for _, legacy_key in ipairs({ "agentic", "max_resident_agents", "max_agents", "debug", "events" }) do
    local legacy_config = { timeout = 1 }
    legacy_config[legacy_key] = true
    assert_error(function() Aither.new(legacy_config) end, "not a supported")
    assert_error(function() HostBootstrap(legacy_config) end, "not a supported")
end
---@type any
local invalid_aitherons_config = {
    aitherons_enabled = "yes",
    timeout = 1
}
assert_error(function()
    Aither.new(invalid_aitherons_config)
end, "aitherons_enabled")
---@type any
local invalid_chat_provider = {
    chat = function() return {} end,
    chat_stream = true
}
assert_error(function()
    Aither.new({
        timeout = 1,
        chat_provider = invalid_chat_provider
    })
end, "chat_provider.chat_stream must be a function")
assert_error(function()
    Aither.new({
        max_resident_aitherons = 1,
        timeout = 1,
        total_timeout = 0
    })
end, "total_timeout")

local invalid_provider = {
    embed = function()
        return {
            vector = { 0.1, [3] = 0.3 },
            model = "invalid-vector"
        }
    end
}
local invalid_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1,
    embedding_provider = invalid_provider
})
invalid_runtime:start()
assert_error(function() invalid_runtime:embed("hello") end, "invalid vector shape")

local fallback_inputs = {}
local fallback_runtime = Aither.new({
    timeout = 2,
    embedding_provider = {
        embed = function(_, input)
            fallback_inputs[#fallback_inputs + 1] = input
            if input == "fail" then
                error("fake embedding failure")
            end
            return {
                vector = { #input },
                model = "fallback-model"
            }
        end
    }
})
fallback_runtime:start()
assert(#fallback_runtime:embed_many({}) == 0)
assert(#fallback_inputs == 0)
local fallback_batch = fallback_runtime:embed_many({ "first", "second" })
assert(#fallback_batch == 2)
assert(fallback_batch[1].vector[1] == #"first")
assert(fallback_batch[2].vector[1] == #"second")
assert(fallback_inputs[1] == "first")
assert(fallback_inputs[2] == "second")
local batch_ok, batch_error = pcall(function()
    return fallback_runtime:embed_many({ "before", "fail", "after" })
end)
assert(not batch_ok)
assert(tostring(batch_error):find("fake embedding failure", 1, true))
assert(fallback_inputs[3] == "before")
assert(fallback_inputs[4] == "fail")
assert(fallback_inputs[5] == nil)
fallback_runtime:stop()

local native_batch_calls = 0
local native_batch_runtime = Aither.new({
    timeout = 2,
    embedding_provider = {
        embed = function()
            error("native embedding batch unexpectedly used single embedding")
        end,
        embed_many = function(_, inputs, options)
            native_batch_calls = native_batch_calls + 1
            assert(options.timeout == 2)
            if #inputs == 1 then
                return {}
            end
            return {
                { vector = { #inputs[1] }, model = "native-batch-model" },
                { vector = { #inputs[2] }, model = "native-batch-model" }
            }
        end
    }
})
native_batch_runtime:start()
local native_batch = native_batch_runtime:embed_many({ "third", "fourth" })
assert(native_batch_calls == 1)
assert(native_batch[1].vector[1] == #"third")
assert(native_batch[2].vector[1] == #"fourth")
assert_error(function()
    native_batch_runtime:embed_many({ "missing second result" })
end, "one response per input")
native_batch_runtime:stop()

local function make_http_response(status, body, headers)
    headers = headers or {}
    headers["Content-Length"] = tostring(#body)
    headers.Connection = "close"

    local lines = { "HTTP/1.1 " .. status .. " Test" }
    for name, value in pairs(headers) do
        lines[#lines + 1] = name .. ": " .. value
    end
    return table.concat(lines, "\r\n") .. "\r\n\r\n" .. body
end

local function make_fake_transport(response_bytes, options)
    options = options or {}
    local state = {
        now_ms = 0,
        receive_count = 0,
        receive_timeouts = {}
    }
    local function open_channel(host, port, timeout_ms, total_timeout_ms)
        state.host = host
        state.port = port
        state.timeout_ms = timeout_ms
        state.total_timeout_ms = total_timeout_ms
        state.position = 1
        state.closed = false

        return {
            send = function(_, bytes)
                state.request = bytes
            end,
            receive = function(_, capacity, receive_timeout_ms)
                assert(receive_timeout_ms <= timeout_ms)
                state.receive_count = state.receive_count + 1
                state.receive_timeouts[state.receive_count] = receive_timeout_ms
                state.now_ms = state.now_ms + (options.receive_delay_ms or 0)
                if state.position > #response_bytes then
                    return nil
                end

                local chunk_size = math.min(capacity, options.chunk_size or 7)
                local chunk = response_bytes:sub(
                    state.position,
                    state.position + chunk_size - 1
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

local ollama_payload = {
    model = "nomic-embed-text:latest",
    embeddings = { { 0.4, -0.2, 0.8 } }
}
local ollama_wire_response = make_http_response(
    "200",
    JSON.encode(ollama_payload)
)
local ollama_transport, captured_request = make_fake_transport(ollama_wire_response)
local ollama_provider = OllamaEmbeddings.new({
    model = "nomic-embed-text:latest",
    base_url = "http://127.0.0.1:11434/",
    transport = ollama_transport
})
local ollama_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 8,
    embedding_provider = ollama_provider
})
ollama_runtime:start()

local ollama_result = ollama_runtime:embed("Aither provider test")
assert(ollama_result.model == "nomic-embed-text:latest")
assert(ollama_result.dimensions == 3)
assert(captured_request.host == "127.0.0.1")
assert(captured_request.port == 11434)
assert(captured_request.timeout_ms == 8000)
assert(captured_request.closed)
assert(captured_request.total_timeout_ms == 8000)
assert(captured_request.request:find("POST /api/embed HTTP/1.1", 1, true))
assert(captured_request.request:find("Content-Type: application/json", 1, true))
local request_body = captured_request.request:match("\r\n\r\n(.*)$")
local decoded_request = JSON.decode(request_body)
assert(decoded_request.model == "nomic-embed-text:latest")
assert(decoded_request.input == "Aither provider test")

local ollama_batch_payload = {
    model = "nomic-embed-text:latest",
    embeddings = {
        { 0.1, 0.2 },
        { 0.3, 0.4 }
    }
}
local ollama_batch_transport, captured_batch_request = make_fake_transport(
    make_http_response("200", JSON.encode(ollama_batch_payload))
)
local ollama_batch_runtime = Aither.new({
    timeout = 8,
    embedding_provider = OllamaEmbeddings.new({
        model = "nomic-embed-text:latest",
        base_url = "http://127.0.0.1:11434/",
        transport = ollama_batch_transport
    })
})
ollama_batch_runtime:start()
local ollama_batch = ollama_batch_runtime:embed_many({ "first text", "second text" })
assert(#ollama_batch == 2)
assert(ollama_batch[1].model == "nomic-embed-text:latest")
assert(ollama_batch[1].vector[1] == 0.1)
assert(ollama_batch[2].vector[1] == 0.3)
local decoded_batch_request = JSON.decode(
    captured_batch_request.request:match("\r\n\r\n(.*)$")
)
assert(decoded_batch_request.input[1] == "first text")
assert(decoded_batch_request.input[2] == "second text")
ollama_batch_runtime:stop()

local chat_payload = {
    model = "qwen3:latest",
    message = {
        role = "assistant",
        content = "Hello from Aither"
    },
    done_reason = "stop",
    prompt_eval_count = 12,
    eval_count = 4
}
local chat_transport, captured_chat_request = make_fake_transport(make_http_response(
    "200",
    JSON.encode(chat_payload)
))
local chat_provider = OllamaChat.new({
    model = "qwen3:latest",
    transport = chat_transport
})
local chat_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 9,
    chat_provider = chat_provider
})
chat_runtime:start()

---@type AitherChatMessage[]
local history = {
    { role = "system", content = "Be concise." },
    { role = "user", content = "Say hello." }
}
local chat_result = chat_runtime:chat(history, {
    options = { temperature = 0.2 },
    keep_alive = "5m"
})
assert(chat_result.model == "qwen3:latest")
assert(chat_result.message.role == "assistant")
assert(chat_result.message.content == "Hello from Aither")
assert(chat_result.finish_reason == "stop")
assert(chat_result.usage.prompt_tokens == 12)
assert(chat_result.usage.completion_tokens == 4)
assert(chat_result.usage.total_tokens == 16)
assert(captured_chat_request.host == "127.0.0.1")
assert(captured_chat_request.port == 11434)
assert(captured_chat_request.timeout_ms == 9000)
assert(captured_chat_request.closed)
assert(captured_chat_request.request:find("POST /api/chat HTTP/1.1", 1, true))
local decoded_chat_request = JSON.decode(
    captured_chat_request.request:match("\r\n\r\n(.*)$")
)
assert(decoded_chat_request.model == "qwen3:latest")
assert(decoded_chat_request.stream == false)
assert(decoded_chat_request.messages[1].role == "system")
assert(decoded_chat_request.messages[2].content == "Say hello.")
assert(decoded_chat_request.options.temperature == 0.2)
assert(decoded_chat_request.keep_alive == "5m")

local non_streaming_provider = OllamaChat.new({
    model = "qwen3:latest",
    transport = chat_transport
})
assert_error(function()
    non_streaming_provider:chat(history, { stream = true })
end, "use chat_stream")
assert_error(function()
    chat_runtime:chat({})
end, "non-empty array")
---@type any
local invalid_role_message = { role = "developer", content = "not supported" }
assert_error(function()
    chat_runtime:chat({ invalid_role_message })
end, "invalid role")

local agent_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    max_aitheron_history_turns = 2,
    timeout = 9,
    chat_provider = {
        chat = function(_, messages)
            assert(messages[1].role == "system")
            assert(messages[1].content == "Be concise and remember the conversation.")
            local user_turns = 0
            for _, message in ipairs(messages) do
                if message.role == "user" then
                    user_turns = user_turns + 1
                end
            end
            return {
                message = {
                    role = "assistant",
                    content = user_turns .. ":" .. messages[#messages].content
                },
                model = "agent-test-model"
            }
        end
    }
})
local agent_config = {
    name = "assistant",
    instructions = "Be concise and remember the conversation."
}
assert_error(function()
    agent_runtime:create_aitheron(agent_config)
end, "RUNNING")
agent_runtime:start()
assert_error(function()
    agent_runtime:chat_stream({
        { role = "user", content = "stream unsupported" }
    })
end, "does not support streaming")
local agent_id = agent_runtime:create_aitheron(agent_config)
assert_error(function()
    agent_runtime:create_aitheron({ name = "another" })
end, "Maximum number of resident Aitherons")

local first_agent_response = agent_runtime:aitheron_chat(
    agent_id,
    { role = "user", content = "first" }
)
assert(first_agent_response.message.content == "1:first")
local second_agent_response = agent_runtime:aitheron_chat(
    agent_id,
    { role = "user", content = "second" }
)
assert(second_agent_response.message.content == "2:second")
agent_runtime:clear_aitheron_history(agent_id)
local reset_agent_response = agent_runtime:aitheron_chat(
    agent_id,
    { role = "user", content = "after reset" }
)
assert(reset_agent_response.message.content == "1:after reset")
local third_agent_response = agent_runtime:aitheron_chat(
    agent_id,
    { role = "user", content = "third" }
)
assert(third_agent_response.message.content == "2:third")
local fourth_agent_response = agent_runtime:aitheron_chat(
    agent_id,
    { role = "user", content = "fourth" }
)
assert(fourth_agent_response.message.content == "3:fourth")
local retained_history = agent_runtime.aitherons.aitherons[agent_id].history
assert(#retained_history == 4)
assert(retained_history[1].content == "third")
assert(retained_history[3].content == "fourth")

agent_runtime:destroy_aitheron(agent_id)
local replacement_agent_id = agent_runtime:create_aitheron({ name = "replacement" })
assert(replacement_agent_id ~= agent_id)
agent_runtime:destroy_aitheron(replacement_agent_id)
for _, legacy_method in ipairs({
    "create_agent",
    "agent_chat",
    "agent_chat_stream",
    "open_agent_chat_stream",
    "submit_agent_chat_stream",
    "clear_agent_history",
    "destroy_agent"
}) do
    assert(agent_runtime[legacy_method] == nil, legacy_method .. " should not be exposed")
end
agent_runtime:stop()

local extension_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
local extension_manifest_path = "examples/runtime/extensions/echo/manifest.lua"
assert_error(function()
    extension_runtime:load_extension(extension_manifest_path, { prefix = 42 })
end, "prefix must be a string")
local extension_info = extension_runtime:load_extension(
    extension_manifest_path,
    { prefix = "lua:" }
)
assert(extension_info.name == "example.echo")
assert(extension_info.version == "1.0.0")
assert(extension_info.aither_version == "0.7.0")
assert(extension_info.compatibility == 1)
assert(extension_info.deprecated == false)
assert(extension_info.warning == nil)
assert(extension_info.state == "STARTED")
extension_runtime:start()
assert_error(function()
    extension_runtime:load_extension("examples/runtime/extensions/missing/manifest.lua")
end, "Could not load extension manifest")
assert_error(function()
    extension_runtime:load_extension(
        "tests/fixtures/extensions-restricted/manifest.lua"
    )
end, "Error while loading extension manifest")
assert_error(function()
    extension_runtime:load_extension("examples/runtime/extensions/echo")
end, "manifest.lua")
local extension_result = extension_runtime:invoke_extension(
    "example.echo",
    "echo",
    { message = "extension" }
)
assert(extension_result.message == "lua:extension")
assert(extension_result.runtime_state == "RUNNING")
assert_error(function()
    extension_runtime:load_extension(extension_manifest_path)
end, "already loaded")
assert_error(function()
    extension_runtime:invoke_extension("example.echo", "missing", {})
end, "not available")
assert_error(function()
    extension_runtime:invoke_extension("example.echo", "echo", {})
end, "function echo argument message is required")
assert(extension_info.functions.echo.params.message.type == "string")
assert(extension_info.functions.echo.returns.fields.message.type == "string")
local extension_instance = extension_runtime.extensions.extensions["example.echo"].instance
assert(extension_instance.started)
extension_runtime:stop()
assert(extension_instance.closed)
assert(extension_info.state == "STOPPED")
assert_error(function()
    extension_runtime:invoke_extension("example.echo", "echo", { message = "stopped" })
end, "RUNNING")

local discovered_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
discovered_runtime:start()
assert_error(function()
    discovered_runtime:load_extensions("tests/fixtures/extensions")
end, "Extension loading options must be a table")
assert_error(function()
    discovered_runtime:load_extensions()
end, "Extension loading options must be a table")
local discovered_extensions = discovered_runtime:load_extensions({
    sources = {
        { type = "local", path = "tests/fixtures/extensions" }
    }
})
assert(#discovered_extensions == 2)
assert(discovered_extensions[1].name == "example.test-first")
assert(discovered_extensions[2].name == "example.test-second")
local first_extension_result = discovered_runtime:invoke_extension(
    "example.test-first",
    "identify",
    {}
)
assert(first_extension_result.name == "example.test-first")
local second_extension_result = discovered_runtime:invoke_extension(
    "example.test-second",
    "identify",
    {}
)
assert(second_extension_result.name == "example.test-second")
local extension_capabilities = discovered_runtime:extension_capabilities()
assert(
    extension_capabilities.test_capability["example.test-second"].extension
        == "example.test-second"
)
assert(
    extension_capabilities.test_capability["example.test-second"].operations[1]
        == "identify"
)
assert(
    discovered_runtime:invoke_extension_capability(
        "test_capability",
        "example.test-second",
        "identify",
        {}
    ).name == "example.test-second"
)
discovered_runtime:stop()

local options_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
options_runtime:start()
local option_extensions = options_runtime:load_extensions({
    sources = {
        { type = "local", path = "tests/fixtures/extensions" },
        { type = "local", path = "examples/runtime/extensions" }
    },
    enabled = { "example.test-first", "example.echo" },
    config = {
        ["example.echo"] = { prefix = "options:" }
    }
})
assert(#option_extensions == 2)
assert(option_extensions[1].name == "example.test-first")
assert(option_extensions[2].name == "example.echo")
assert(options_runtime:invoke_extension("example.echo", "echo", {
    message = "configured"
}).message == "options:configured")
assert_error(function()
    options_runtime:invoke_extension("example.test-second", "identify", {})
end, "not loaded")
assert_error(function()
    options_runtime:load_extensions({
        sources = {
            { type = "unsupported" }
        }
    })
end, "Unsupported extension source type")
options_runtime:stop()

local luarocks_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
luarocks_runtime:start()
assert_error(function()
    luarocks_runtime:load_extensions({
        sources = {
            {
                type = "luarocks",
                tree = "tests/fixtures/luarocks-tree"
            }
        }
    })
end, "require enabled names or load_all")
local rock_extensions = luarocks_runtime:load_extensions({
    sources = {
        {
            type = "luarocks",
            tree = "tests/fixtures/luarocks-tree"
        }
    },
    enabled = { "example.rock-echo" },
    config = {
        ["example.rock-echo"] = { prefix = "rock:" }
    }
})
assert(#rock_extensions == 1)
assert(rock_extensions[1].name == "example.rock-echo")
assert(luarocks_runtime:invoke_extension("example.rock-echo", "echo", {
    message = "loaded"
}).message == "rock:loaded")
luarocks_runtime:stop()

local local_precedence_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
local_precedence_runtime:start()
local local_precedence_extensions = local_precedence_runtime:load_extensions({
    sources = {
        {
            type = "luarocks",
            tree = "tests/fixtures/luarocks-tree"
        },
        {
            type = "local",
            path = "tests/fixtures/extensions-priority"
        }
    },
    enabled = { "example.rock-echo" }
})
assert(#local_precedence_extensions == 1)
assert(local_precedence_extensions[1].source == "local")
assert(local_precedence_runtime:invoke_extension("example.rock-echo", "echo", {
    message = "loaded"
}).message == "local:loaded")
local_precedence_runtime:stop()

local precedence_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
precedence_runtime:start()
local precedence_extensions = precedence_runtime:load_extensions({
    sources = {
        {
            type = "luarocks",
            tree = "tests/fixtures/luarocks-tree"
        },
        {
            type = "local",
            path = "tests/fixtures/extensions-priority"
        }
    },
    enabled = { "example.rock-echo" },
    source_precedence = { "luarocks", "local" },
    config = {
        ["example.rock-echo"] = { prefix = "rock:" }
    }
})
assert(#precedence_extensions == 1)
assert(precedence_extensions[1].source == "luarocks", tostring(precedence_extensions[1].source))
assert(precedence_runtime:invoke_extension("example.rock-echo", "echo", {
    message = "loaded"
}).message == "rock:loaded")
precedence_runtime:stop()

local dependency_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
dependency_runtime:start()
local dependency_extensions = dependency_runtime:load_extensions({
    sources = {
        { type = "local", path = "tests/fixtures/extensions-dependencies" }
    }
})
assert(#dependency_extensions == 2)
assert(dependency_extensions[1].name == "example.dependency-base")
assert(dependency_extensions[2].name == "example.dependency-dependent")
dependency_runtime:stop()

local isolation_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
isolation_runtime:start()
local isolated_extensions = isolation_runtime:load_extensions({
    sources = {
        { type = "local", path = "tests/fixtures/extensions-isolation" }
    }
})
local isolated_by_name = {}
for _, extension in ipairs(isolated_extensions) do
    isolated_by_name[extension.name] = extension
end
assert(isolated_by_name["example.failure-isolated"].state == "FAILED")
assert(isolated_by_name["example.failure-isolated"].error:find("not enabled or discovered"))
assert(isolated_by_name["example.failure-incompatible"].state == "FAILED")
assert(isolated_by_name["example.failure-incompatible"].error:find("version is incompatible"))
assert(isolated_by_name["example.cycle-a"].state == "FAILED")
assert(isolated_by_name["example.cycle-a"].error:find("cycle"))
assert(isolated_by_name["example.cycle-b"].state == "FAILED")
assert(isolated_by_name["example.cycle-b"].error:find("cycle"))
assert(isolated_by_name["example.isolated-good"].state == "STARTED")
assert(isolation_runtime:invoke_extension("example.isolated-good", "ping", {}).ok)
isolation_runtime:stop()

local compatibility_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
compatibility_runtime:start()
local compatibility_extensions = compatibility_runtime:load_extensions({
    sources = {
        { type = "local", path = "tests/fixtures/extensions-compatibility" }
    }
})
assert(#compatibility_extensions == 3)
local compatibility_by_name = {}
for _, extension in ipairs(compatibility_extensions) do
    compatibility_by_name[extension.name] = extension
end
local current_extension = compatibility_by_name["example.compatibility-current"]
assert(current_extension.state == "STARTED")
assert(current_extension.compatibility == 1)
assert(current_extension.deprecated == false)
assert(current_extension.warning == nil)
-- Deprecated compatibility still loads, warns explicitly, and works.
local deprecated_extension =
    compatibility_by_name["example.compatibility-deprecated"]
assert(deprecated_extension.state == "STARTED")
assert(deprecated_extension.aither_version == "0.6.0")
assert(deprecated_extension.compatibility == 0)
assert(deprecated_extension.deprecated == true)
assert(deprecated_extension.warning:find("deprecated", 1, true))
assert(deprecated_extension.warning:find("still loads", 1, true))
assert(compatibility_runtime:invoke_extension(
    "example.compatibility-deprecated",
    "identify",
    {}
).name == "example.compatibility-deprecated")
local future_extension = compatibility_by_name["example.compatibility-future"]
assert(future_extension.state == "FAILED")
assert(future_extension.error:find("requires Aither compatibility 2", 1, true))
compatibility_runtime:stop()

local deprecated_single_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
local deprecated_single_info = deprecated_single_runtime:load_extension(
    "tests/fixtures/extensions-compatibility/deprecated/manifest.lua"
)
assert(deprecated_single_info.state == "STARTED")
assert(deprecated_single_info.deprecated == true)
assert(deprecated_single_info.warning:find("deprecated", 1, true))
deprecated_single_runtime:start()
assert(deprecated_single_runtime:invoke_extension(
    "example.compatibility-deprecated",
    "identify",
    {}
).name == "example.compatibility-deprecated")
assert_error(function()
    deprecated_single_runtime:load_extension(
        "tests/fixtures/extensions-compatibility/future/manifest.lua"
    )
end, "requires Aither compatibility 2")
deprecated_single_runtime:stop()

-- Declaration reading: the normalized document is available without
-- loading or executing the extension. The fixture entrypoint errors
-- if it is evaluated, so a successful read proves it never ran.
local declaration_runtime = Aither.new({ timeout = 1 })
local declaration_document = declaration_runtime:read_extension_declaration(
    "tests/fixtures/extensions-declaration-read/manifest.lua"
)
assert(declaration_document.name == "example.declaration-read")
assert(declaration_document.version == "2.0.0")
assert(declaration_document.compatibility == 1)
assert(declaration_document.deprecated == false)
assert(declaration_document.functions.ping.params.count.type == "integer")
assert(declaration_document.functions.ping.params.count.min == 0)
assert(declaration_document.functions.ping.returns.fields.pong.type
    == "boolean")
-- Reading registers nothing: loading afterwards still works as the
-- first load, and fails only at the entrypoint the read skipped.
assert_error(function()
    declaration_runtime:load_extension(
        "tests/fixtures/extensions-declaration-read/manifest.lua"
    )
end, "entrypoint must not be evaluated")

-- Typed function declarations: multi-module extension, boundary
-- validation, and an extension using another extension.
local typed_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
typed_runtime:start()
local typed_extensions = typed_runtime:load_extensions({
    sources = {
        { type = "local", path = "tests/fixtures/extensions-typed" }
    }
})
assert(#typed_extensions == 2)
local typed_by_name = {}
for _, extension in ipairs(typed_extensions) do
    typed_by_name[extension.name] = extension
end
local typed_base = typed_by_name["example.typed-base"]
assert(typed_base.state == "STARTED")
assert(typed_base.functions.greet.description:find("internal module", 1, true))
assert(typed_base.functions.greet.params.name.type == "string")
assert(typed_base.functions.greet.params.excited.optional == true)
assert(typed_base.functions.greet.returns.fields.tags.type == "array")
local greet_result = typed_runtime:invoke_extension(
    "example.typed-base",
    "greet",
    { name = "Watashi", excited = true }
)
assert(greet_result.greeting == "Hello, Watashi!")
assert(greet_result.tags[2] == "multi-module")
assert_error(function()
    typed_runtime:invoke_extension(
        "example.typed-base", "greet", { name = 42 })
end, "function greet argument name must be string, got number")
assert_error(function()
    typed_runtime:invoke_extension(
        "example.typed-base", "greet", { name = "x", bogus = true })
end, "function greet argument bogus is not declared")
assert_error(function()
    typed_runtime:invoke_extension("example.typed-base", "greet", {})
end, "function greet argument name is required")
assert_error(function()
    typed_runtime:invoke_extension("example.typed-base", "mismatch", {})
end, "function mismatch return value.count must be integer, got string")
assert(typed_runtime:invoke_extension(
    "example.typed-base", "count", { n = 3 }).n == 3)
assert_error(function()
    typed_runtime:invoke_extension(
        "example.typed-base", "count", { n = 3.5 })
end, "function count argument n must be integer, got fractional number 3.5")
assert_error(function()
    typed_runtime:invoke_extension(
        "example.typed-base", "count", { n = 11 })
end, "function count argument n must be at most 10, got 11")
assert_error(function()
    typed_runtime:invoke_extension(
        "example.typed-base", "count", { n = 1e30 })
end, "function count argument n must be integer within the signed 64-bit range")
-- Declaration bounds outside the signed 64-bit range and an empty
-- fields table are declaration errors, not loadable declarations.
assert_error(function()
    ExtensionFunctions.validate_declaration({
        count = {
            params = {
                n = { type = "integer", min = 0, max = 1e30 }
            }
        }
    }, "example.invalid")
end, "integer bounds must fit the signed 64-bit range")
assert_error(function()
    ExtensionFunctions.validate_declaration({
        render = {
            returns = { type = "table", fields = {} }
        }
    }, "example.invalid")
end, "fields must declare at least one field")
-- Optional on array items or map values has no transport
-- representation (an absent item is a hole, an absent map value is a
-- missing key), so the declaration is rejected naming the function
-- and field, at any nesting depth, instead of silently dropping
-- values.
assert_error(function()
    ExtensionFunctions.validate_declaration({
        collect = {
            params = {
                tags = {
                    type = "array",
                    items = { type = "string", optional = true }
                }
            }
        }
    }, "example.invalid")
end, "collect params.tags[] optional is not supported on array items")
assert_error(function()
    ExtensionFunctions.validate_declaration({
        collect = {
            params = {
                labels = {
                    type = "map",
                    values = { type = "string", optional = true }
                }
            }
        }
    }, "example.invalid")
end, "collect params.labels{} optional is not supported on map values")
assert_error(function()
    ExtensionFunctions.validate_declaration({
        collect = {
            returns = {
                type = "array",
                items = {
                    type = "array",
                    items = { type = "integer", optional = true }
                }
            }
        }
    }, "example.invalid")
end, "collect returns[][] optional is not supported on array items")
assert_error(function()
    ExtensionFunctions.validate_declaration({
        collect = {
            params = {
                groups = {
                    type = "map",
                    values = {
                        type = "array",
                        items = { type = "string", optional = true }
                    }
                }
            }
        }
    }, "example.invalid")
end, "collect params.groups{}[] optional is not supported on array items")
assert_error(function()
    ExtensionFunctions.validate_declaration({
        collect = {
            returns = {
                type = "table",
                fields = {
                    labels = {
                        type = "map",
                        values = { type = "string", optional = true }
                    }
                }
            }
        }
    }, "example.invalid")
end, "collect returns.labels{} optional is not supported on map values")
-- Optional stays supported where absence has a representation: the
-- array or map itself as a parameter, a field of a table inside
-- items or values, and the return value.
local optional_containers = ExtensionFunctions.validate_declaration({
    collect = {
        params = {
            tags = { type = "array", optional = true, items = "string" },
            labels = { type = "map", optional = true, values = "string" },
            rows = {
                type = "array",
                items = {
                    type = "table",
                    fields = {
                        note = { type = "string", optional = true }
                    }
                }
            },
            by_name = {
                type = "map",
                values = {
                    type = "table",
                    fields = {
                        note = { type = "string", optional = true }
                    }
                }
            },
            plain = {
                type = "array",
                items = { type = "string", optional = false }
            }
        },
        returns = { type = "array", optional = true, items = "string" }
    }
}, "example.valid")
assert(optional_containers.collect.params.tags.optional == true)
assert(optional_containers.collect.params.rows.items.fields.note.optional)
assert(optional_containers.collect.returns.optional == true)
local dependent_result = typed_runtime:invoke_extension(
    "example.typed-dependent",
    "greet_via_base",
    { name = "base" }
)
assert(dependent_result.greeting == "Hello, base!")
-- Declared functions only run through the typed dispatch; the
-- undeclared escape hatch rejects them, and declared dispatch
-- rejects operations without a declaration.
assert(typed_runtime:invoke_declared_extension(
    "example.typed-base", "greet", { name = "typed", excited = true }
).greeting == "Hello, typed!")
assert_error(function()
    typed_runtime:invoke_undeclared_extension(
        "example.typed-base", "greet", { name = "generic" })
end, "is declared; call it through the typed extension interface")
assert(typed_runtime:invoke_undeclared_extension(
    "example.typed-base", "ping", {}
).pong == true)
assert_error(function()
    typed_runtime:invoke_declared_extension(
        "example.typed-base", "ping", {})
end, "is not a declared function")
typed_runtime:stop()

-- A dependent extension without its dependency fails explicitly and
-- does not load.
local orphan_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1
})
orphan_runtime:start()
local orphan_extensions = orphan_runtime:load_extensions({
    sources = {
        { type = "local", path = "tests/fixtures/extensions-typed" }
    },
    enabled = { "example.typed-dependent" }
})
assert(#orphan_extensions == 1)
assert(orphan_extensions[1].name == "example.typed-dependent")
assert(orphan_extensions[1].state == "FAILED")
assert(orphan_extensions[1].error:find("example.typed-base", 1, true))
orphan_runtime:stop()

local observed_previous_content
local mutating_agent_runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 1,
    timeout = 9,
    chat_provider = {
        chat = function(_, messages)
            local current_message = messages[#messages]
            if #messages > 2 then
                observed_previous_content = messages[#messages - 2].content[1].text
            end
            if type(current_message.content) == "table" then
                current_message.content[1].text = "provider mutation"
            end
            return {
                message = {
                    role = "assistant",
                    content = "ok"
                },
                model = "mutating-agent-test-model"
            }
        end
    }
})
mutating_agent_runtime:start()
local mutating_agent_id = mutating_agent_runtime:create_aitheron({ name = "mutating" })
local structured_message = {
    role = "user",
    content = {
        { type = "text", text = "original" }
    }
}
mutating_agent_runtime:aitheron_chat(mutating_agent_id, structured_message)
assert(structured_message.content[1].text == "original")
mutating_agent_runtime:aitheron_chat(mutating_agent_id, {
    role = "user",
    content = "next turn"
})
assert(observed_previous_content == "original")
mutating_agent_runtime:stop()

assert_error(function()
    OllamaEmbeddings.new({
        mode = "cloud",
        model = "cloud-embedding-model",
    })
end, "requires an api_key")

assert_error(function()
    OllamaEmbeddings.new({
        mode = "cloud",
        model = "cloud-embedding-model",
        api_key = "test-cloud-key",
        base_url = "http://ollama.example.com"
    })
end, "must use HTTPS")

assert_error(function()
    OllamaEmbeddings.new({
        mode = "local",
        model = "local-embedding-model",
        api_key = "test-local-key",
        base_url = "http://ollama.example.com"
    })
end, "requires HTTPS")

local cloud_transport, cloud_request = make_fake_transport(make_http_response(
    "200",
    JSON.encode({
        model = "cloud-embedding-model",
        embeddings = { { 0.6, 0.7 } }
    })
))
local cloud_provider = OllamaEmbeddings.new({
    mode = "cloud",
    model = "cloud-embedding-model",
    api_key = "test-cloud-key",
    transport = cloud_transport
})
local cloud_result = cloud_provider:embed("Cloud embedding test", { timeout = 12 })
assert(cloud_result.model == "cloud-embedding-model")
assert(cloud_request.host == "ollama.com")
assert(cloud_request.port == 443)
assert(cloud_request.timeout_ms == 12000)
assert(cloud_request.request:find("Authorization: Bearer test-cloud-key", 1, true))

local local_auth_transport, local_auth_request = make_fake_transport(make_http_response(
    "200",
    JSON.encode({
        model = "nomic-embed-text:latest",
        embeddings = { { 0.1 } }
    })
))
local local_auth_provider = OllamaEmbeddings.new({
    mode = "local",
    model = "nomic-embed-text:latest",
    api_key = "test-local-key",
    transport = local_auth_transport
})
local_auth_provider:embed("Local auth test", {})
assert(local_auth_request.request:find("Authorization: Bearer test-local-key", 1, true))

local unavailable_transport = make_fake_transport(make_http_response(
    "404",
    JSON.encode({ error = "model not found" })
))
local unavailable_ollama = OllamaEmbeddings.new({
    model = "missing-model",
    transport = unavailable_transport
})
local unavailable_runtime = Aither.new({
    max_resident_aitherons = 1,
    timeout = 1,
    embedding_provider = unavailable_ollama
})
unavailable_runtime:start()
assert_error(function()
    unavailable_runtime:embed("hello")
end, "model not found")

local chunked_body = JSON.encode({ result = "chunked" })
local split_position = math.floor(#chunked_body / 2)
local chunked_response = "HTTP/1.1 200 OK\r\n"
    .. "Transfer-Encoding: chunked\r\n\r\n"
    .. string.format("%X\r\n", split_position)
    .. chunked_body:sub(1, split_position)
    .. "\r\n"
    .. string.format("%X\r\n", #chunked_body - split_position)
    .. chunked_body:sub(split_position + 1)
    .. "\r\n0\r\n\r\n"
local chunked_transport = make_fake_transport(chunked_response)
local chunked_http_response = HTTP.request(
    chunked_transport,
    "http://localhost:9000/test",
    "GET",
    {},
    "",
    { timeout_ms = 1000 }
)
assert(chunked_http_response.status == 200)
assert(JSON.decode(chunked_http_response.body).result == "chunked")

local total_timeout_transport, total_timeout_state = make_fake_transport(
    make_http_response("200", "{\"result\":\"slow\"}"),
    { receive_delay_ms = 1000 }
)
assert_error(function()
    HTTP.request(
        total_timeout_transport,
        "http://localhost:9000/test",
        "GET",
        {},
        "",
        { timeout_ms = 5000, total_timeout_ms = 2500 }
    )
end, "total_timeout_ms")
assert(total_timeout_state.total_timeout_ms == 2500)
assert(total_timeout_state.receive_count == 3)
assert(total_timeout_state.receive_timeouts[1] == 2500)
assert(total_timeout_state.receive_timeouts[2] == 1500)
assert(total_timeout_state.receive_timeouts[3] == 500)
assert(total_timeout_state.closed)

local large_response_transport = make_fake_transport(
    make_http_response("200", string.rep("x", 1024 * 1024)),
    { chunk_size = 8192 }
)
local original_parse_headers = HTTPResponse.parse_headers
local header_parse_count = 0
HTTPResponse.parse_headers = function(...)
    header_parse_count = header_parse_count + 1
    return original_parse_headers(...)
end
local large_http_response = HTTP.request(
    large_response_transport,
    "http://localhost:9000/test",
    "GET",
    {},
    "",
    { timeout_ms = 5000 }
)
HTTPResponse.parse_headers = original_parse_headers
assert(#large_http_response.body == 1024 * 1024)
assert(header_parse_count == 1)

local truncated_transport, truncated_state = make_fake_transport(
    "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc"
)
assert_error(function()
    HTTP.request(
        truncated_transport,
        "http://localhost:9000/test",
        "GET",
        {},
        "",
        { timeout_ms = 1000 }
    )
end, "ended before Content-Length")
assert(truncated_state.closed)

local no_tls_transport = {
    open_tcp = function()
        error("TCP should not be used for HTTPS")
    end
}
local cloud_without_tls = OllamaEmbeddings.new({
    mode = "cloud",
    model = "cloud-embedding-model",
    api_key = "test-cloud-key",
    transport = no_tls_transport
})
assert_error(function()
    cloud_without_tls:embed("Cloud request")
end, "does not support TLS")

local decoded_unicode = JSON.decode('"\\uD83D\\uDE03"')
assert(decoded_unicode == "\240\159\152\131")
local escaped_value = {
    text = "quote: \" slash: \\ line:\n",
    values = JSON.array({ true, JSON.null, "text" }),
    empty_array = JSON.array()
}
local escaped_round_trip = JSON.decode(JSON.encode(escaped_value))
assert(escaped_round_trip.text == escaped_value.text)
assert(escaped_round_trip.values[1] == true)
assert(escaped_round_trip.values[2] == JSON.null)
assert(escaped_round_trip.values[3] == "text")
assert(#escaped_round_trip.empty_array == 0)
assert_error(function()
    JSON.decode("01")
end, "leading zero")

-- Unknown configuration and option keys fail fast instead of being
-- silently dropped, so a typo cannot discard a declared limit or
-- policy.
assert_error(function()
    Aither.new({ timeout = 1, timout = 9 })
end, "timout is not a supported")
assert_error(function()
    HostBootstrap({ timeout = 1, timout = 9 })
end, "timout is not a supported")
assert_error(function()
    Aither.new({
        timeout = 1,
        concurrency = { max_in_flight = 1, max_queued = 0, worker_cout = 1 }
    })
end, "concurrency contains an unsupported option: worker_cout")
assert_error(function()
    Aither.new({ timeout = 1, tools = { alloww = { "echo" } } })
end, "tools contains an unsupported option: alloww")

-- Batch creation respects resident capacity in both directions: a
-- batch that exactly fits succeeds, failed entries do not consume
-- capacity, and no entry is admitted past the cap.
do
    local provider = {
        supports_tools = true,
        chat = function()
            return {
                model = "fake-model",
                finish_reason = "stop",
                message = { role = "assistant", content = "ok" }
            }
        end
    }
    local batch_runtime = Aither.new({
        timeout = 5,
        chat_provider = provider,
        aitherons_enabled = true,
        max_resident_aitherons = 3
    })
    batch_runtime:start()
    assert_error(function()
        batch_runtime:create_aitheron({ name = "typo", instruction = "be nice" })
    end, "unsupported option: instruction")
    local results = batch_runtime:create_aitherons_batch({
        { name = "" },
        { name = "a" },
        { name = "b", instruction = "be nice" },
        { name = "c" },
        { name = "d" },
        { name = "e" }
    })
    assert(results[1].error ~= nil)
    assert(results[2].id ~= nil, tostring(results[2].error))
    assert(results[3].error:find("unsupported option: instruction", 1, true),
        tostring(results[3].error))
    assert(results[4].id ~= nil, tostring(results[4].error))
    assert(results[5].id ~= nil, tostring(results[5].error))
    assert(results[6].id == nil)
    assert(results[6].error:find("Maximum number of resident", 1, true),
        tostring(results[6].error))
    batch_runtime:stop()

    local full_runtime = Aither.new({
        timeout = 5,
        chat_provider = provider,
        aitherons_enabled = true,
        max_resident_aitherons = 1
    })
    full_runtime:start()
    full_runtime:create_aitheron({ name = "first" })
    local over = full_runtime:create_aitherons_batch({ { name = "second" } })
    assert(over[1].id == nil)
    assert(over[1].error:find("Maximum number of resident", 1, true),
        tostring(over[1].error))
    full_runtime:stop()
end

print("runtime tests passed")

