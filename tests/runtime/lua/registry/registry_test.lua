local Aither = require("aither")
local Registry = require("aither.registry")
local HostBootstrap = require("aither.host.bootstrap")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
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
    debug = false,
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
local tool_runtime = Aither.new({
    debug = false,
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
    debug = false,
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
    debug = false,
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

local anthropic_host_runtime = HostBootstrap({
    debug = false,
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

local named_anthropic_runtime = Aither.new({
    debug = false,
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
