local Aither = require("aither")
local Registry = require("aither.registry")
local HostBootstrap = require("aither.host.bootstrap")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local function assert_factory_rejects(capability, instance, expected)
    local config = {
        timeout = 3
    }
    if capability == "chat" then
        config.chat = { provider = "test.invalid-factory" }
    else
        config[capability] = { provider = "test.invalid-factory" }
    end

    local runtime = HostBootstrap(config)
    runtime:register_provider("test.invalid-factory", {
        new = function()
            return instance
        end
    }, capability)
    assert_error(function()
        runtime:start()
    end, expected)
    assert(runtime:status() == "CREATED")
end

local provider_registry = Registry.new("provider")
provider_registry:register("zeta", { new = function() end })
provider_registry:register("alpha", { new = function() end })
assert(provider_registry:list()[1] == "alpha")
assert(provider_registry:list()[2] == "zeta")
assert_error(function()
    provider_registry:register("alpha", {})
end, "registry_duplicate")
assert_error(function()
    provider_registry:register("Bad Name", {})
end, "registry_invalid_name")
assert_error(function()
    provider_registry:get("missing")
end, "registered: alpha, zeta")

local runtime = Aither.new({
    timeout = 3,
    chat_provider = "ollama",
    chat = {
        model = "registry-test-model",
        base_url = "http://127.0.0.1:1"
    }
})
assert(runtime.config.chat_provider.model == "registry-test-model")
assert_error(function()
    runtime:register_tool({
        name = "bad",
        handler = function() end,
        input_schema = { type = "array" }
    })
end, "input_schema")
assert_error(function()
    runtime:register_tool({
        name = "no-handler",
        input_schema = { type = "object" }
    })
end, "requires a handler function")
runtime:start()
assert_error(function()
    runtime:register_provider("late", {})
end, "registry_frozen")

runtime:stop()

assert_factory_rejects("chat", nil, "chat_provider must be a table")
assert_factory_rejects(
    "chat",
    {},
    "chat_provider must expose a chat function"
)
assert_factory_rejects(
    "embedding",
    {},
    "embedding_provider must expose embed or embed_async"
)
local invalid_vector_store_closed = false
assert_factory_rejects(
    "vector_store",
    {
        upsert = function() end,
        close = function()
            invalid_vector_store_closed = true
        end
    },
    "vector_store must expose upsert and search functions"
)
assert(invalid_vector_store_closed)
assert_factory_rejects(
    "session_store",
    { load = function() end },
    "session_store must expose load, append_turn, clear, and delete functions"
)
assert_factory_rejects(
    "chat",
    {
        chat = function() end,
        supports_tools = "true"
    },
    "chat_provider.supports_tools must be a boolean when provided"
)
assert_factory_rejects(
    "chat",
    {
        chat = function() end,
        supports_structured_output = 1
    },
    "chat_provider.supports_structured_output must be a boolean when provided"
)

local extension_provider_runtime = HostBootstrap({
    timeout = 3,
    chat = {
        provider = "example.extension-chat",
        model = "extension-chat-model"
    }
})
assert(extension_provider_runtime.config.chat_provider == "example.extension-chat")
extension_provider_runtime:load_extension(
    "tests/fixtures/provider-extensions/example-provider/manifest.lua"
)
extension_provider_runtime:start()
assert(extension_provider_runtime.config.chat_provider.model == "extension-chat-model")
local extension_provider_response = extension_provider_runtime:chat({
    { role = "user", content = "hello" }
})
assert(extension_provider_response.message.content == "extension provider works")
extension_provider_runtime:stop()

local extension_capability_runtime = HostBootstrap({
    timeout = 3,
    embedding = {
        provider = "example.extension-embedding",
        model = "extension-embedding-model"
    },
    vector_store = {
        provider = "example.extension-vector-store"
    },
    session_store = {
        provider = "example.extension-session-store"
    }
})
extension_capability_runtime:load_extension(
    "tests/fixtures/provider-extensions/example-provider/manifest.lua"
)
extension_capability_runtime:start()
assert(extension_capability_runtime.config.embedding_provider:embed("custom").model
    == "extension-embedding-model")
assert(type(extension_capability_runtime.config.vector_store.search) == "function")
assert(type(extension_capability_runtime.config.session_store.append_turn) == "function")
extension_capability_runtime:stop()

local tool_runtime = Aither.new({
    timeout = 3,
    tools = { allow = { "time" } }
})

tool_runtime:register_tool({
    name = "time",
    description = "Return the current time",
    input_schema = { type = "object" },
    handler = function() return "ok" end,
    timeout = 1
})
tool_runtime:register_tool({
    name = "denied",
    description = "Denied tool",
    input_schema = { type = "object" },
    handler = function() return "no" end
})
assert(tool_runtime:list_tools()[1] == "time")
assert_error(function()
    tool_runtime:register_tool({
        name = "invalid",
        input_schema = { type = "object" },
        timeout = -1,
        handler = function() end
    })
end, "timeout must be positive")
tool_runtime:start()
assert_error(function()
    tool_runtime:register_tool({
        name = "late",
        input_schema = { type = "object" },
        handler = function() end
    })
end, "registry_frozen")

local host_runtime = HostBootstrap({
    timeout = 3,
    chat = {
        provider = "ollama",
        model = "host-registry-model",
        base_url = "http://127.0.0.1:1"
    }
})
host_runtime:start()
assert(host_runtime.config.chat_provider.model == "host-registry-model")
host_runtime:stop()

local openai_runtime = HostBootstrap({
    timeout = 3,
    chat = {
        provider = "openai",
        model = "host-openai-chat-model"
    },
    embedding = {
        provider = "openai",
        model = "host-openai-embedding-model"
    }
})
assert(openai_runtime.config.chat_provider.model == "host-openai-chat-model")
assert(openai_runtime.config.embedding_provider.model == "host-openai-embedding-model")
assert(openai_runtime.config.chat_provider.base_url == "https://api.openai.com/v1")
assert(openai_runtime.config.embedding_provider.base_url == "https://api.openai.com/v1")
openai_runtime:start()
openai_runtime:stop()

local compatible_runtime = HostBootstrap({
    timeout = 3,
    embedding = {
        provider = "openai_compatible",
        model = "host-compatible-embedding-model",
        base_url = "http://127.0.0.1:8080/v1"
    }
})
assert(compatible_runtime.config.embedding_provider.model
    == "host-compatible-embedding-model")
assert(compatible_runtime.config.embedding_provider.base_url
    == "http://127.0.0.1:8080/v1")
compatible_runtime:start()
compatible_runtime:stop()

local anthropic_host_runtime = HostBootstrap({
    timeout = 3,
    chat = {
        provider = "anthropic",
        model = "host-anthropic-model"
    }
})
assert(anthropic_host_runtime.config.chat_provider.model == "host-anthropic-model")
assert(anthropic_host_runtime.config.chat_provider.base_url == "https://api.anthropic.com")
assert(anthropic_host_runtime.config.chat_provider.max_tokens == 1024)
anthropic_host_runtime:start()
anthropic_host_runtime:stop()

local cloud_ollama_options = {
    model = "cloud-ollama-model",
    base_url = "https://ollama.com",
    api_key = "test-api-key"
}
local host_cloud_ollama = HostBootstrap({
    timeout = 3,
    chat = {
        provider = "ollama",
        model = cloud_ollama_options.model,
        base_url = cloud_ollama_options.base_url,
        api_key = cloud_ollama_options.api_key
    }
})
local direct_cloud_ollama = Aither.new({
    timeout = 3,
    chat_provider = "ollama",
    chat = cloud_ollama_options
})
assert(host_cloud_ollama.config.chat_provider.mode == "cloud")
assert(direct_cloud_ollama.config.chat_provider.mode == "cloud")
host_cloud_ollama:start()
host_cloud_ollama:stop()
direct_cloud_ollama:start()
direct_cloud_ollama:stop()

assert_error(function()
    local unsupported_embedding_runtime = HostBootstrap({
        timeout = 3,
        embedding = {
            provider = "anthropic",
            model = "unsupported-embedding-model"
        }
    })
    unsupported_embedding_runtime:start()
end, "Unsupported embedding provider: anthropic")

local named_anthropic_runtime = Aither.new({
    timeout = 3,
    chat_provider = "anthropic",
    chat = {
        model = "named-anthropic-model",
        transport = {}
    }
})
assert(named_anthropic_runtime.config.chat_provider.model == "named-anthropic-model")
named_anthropic_runtime:start()
named_anthropic_runtime:stop()

print("Registry tests passed")
