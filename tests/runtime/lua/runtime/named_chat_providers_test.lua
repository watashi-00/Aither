local Aither = require("aither")
local HostBootstrap = require("aither.host.bootstrap")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error, got none")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local function fake(model, script, extra)
    local config = { provider = "fake", model = model, script = script }
    for key, value in pairs(extra or {}) do
        config[key] = value
    end
    return config
end

------------------------------------------------------------------------
-- Named provider resolution: chat and stream use the declared instance,
-- an Aitheron without a name keeps using the Runtime-level provider.
------------------------------------------------------------------------
do
    local runtime = HostBootstrap({
        aitherons_enabled = true,
        max_resident_aitherons = 4,
        timeout = 5,
        total_timeout = 5,
        chat = fake("default-model", {
            { content = "from default" }
        }),
        chat_providers = {
            fast = fake("fast-model", {
                { content = "from fast" },
                { deltas = { "fa", "st" }, content = "fast stream" }
            }),
            smart = fake("smart-model", {
                { content = "from smart" }
            })
        }
    })
    runtime:start()

    local names = runtime:list_named_chat_providers()
    assert(#names == 2 and names[1] == "fast" and names[2] == "smart")

    local default_id = runtime:create_aitheron({ name = "default" })
    local fast_id = runtime:create_aitheron({ name = "fast", provider = "fast" })
    local smart_id = runtime:create_aitheron({ name = "smart", provider = "smart" })

    local response = runtime:aitheron_chat(
        default_id, { role = "user", content = "hi" })
    assert(response.message.content == "from default")
    assert(response.model == "default-model")

    response = runtime:aitheron_chat(fast_id, { role = "user", content = "hi" })
    assert(response.message.content == "from fast")
    assert(response.model == "fast-model")

    response = runtime:aitheron_chat(smart_id, { role = "user", content = "hi" })
    assert(response.message.content == "from smart")
    assert(response.model == "smart-model")

    -- Streaming also runs on the named instance.
    local stream = runtime:aitheron_chat_stream(
        fast_id, { role = "user", content = "hi" })
    local deltas = {}
    local completed
    while true do
        local event = stream:next()
        if not event then
            break
        end
        if event.type == "delta" then
            deltas[#deltas + 1] = event.content
        elseif event.type == "completed" then
            completed = event.response
        end
    end
    assert(table.concat(deltas) == "fast")
    assert(completed.message.content == "fast stream")
    assert(completed.model == "fast-model")

    -- The Runtime-level chat still uses the default provider. Its script
    -- is exhausted, which proves the named scripts were not consumed by
    -- the default path and vice versa.
    assert_error(function()
        runtime:chat({ { role = "user", content = "hi" } })
    end, "exhausted")

    runtime:stop()
end

------------------------------------------------------------------------
-- Unknown names fail at creation. A bundled provider type name is not a
-- declared instance and does not resolve on its own.
------------------------------------------------------------------------
do
    local runtime = HostBootstrap({
        aitherons_enabled = true,
        max_resident_aitherons = 4,
        timeout = 5,
        total_timeout = 5,
        chat = fake("default-model", { { content = "ok" } }),
        chat_providers = {
            fast = fake("fast-model", { { content = "ok" } })
        }
    })
    runtime:start()

    assert_error(function()
        runtime:create_aitheron({ name = "a", provider = "missing" })
    end, "Unknown provider 'missing' for Aitheron 'a'")
    assert_error(function()
        runtime:create_aitheron({ name = "a", provider = "ollama" })
    end, "Unknown provider 'ollama'")
    assert_error(function()
        runtime:create_aitheron({ name = "a", provider = "" })
    end, "non-empty string")

    local results = runtime:create_aitherons_batch({
        { name = "ok", provider = "fast" },
        { name = "bad", provider = "missing" }
    })
    assert(results[1].id ~= nil and results[1].error == nil)
    assert(results[2].id == nil)
    assert(results[2].error:find("Unknown provider 'missing'", 1, true))

    runtime:stop()
end

------------------------------------------------------------------------
-- Without any declaration, a provider name is unknown; without a name,
-- behavior is exactly as before.
------------------------------------------------------------------------
do
    local runtime = HostBootstrap({
        aitherons_enabled = true,
        max_resident_aitherons = 2,
        timeout = 5,
        total_timeout = 5,
        chat = fake("default-model", { { content = "ok" } })
    })
    runtime:start()
    assert(#runtime:list_named_chat_providers() == 0)
    assert_error(function()
        runtime:create_aitheron({ name = "a", provider = "fake" })
    end, "Unknown provider 'fake'")
    local id = runtime:create_aitheron({ name = "a" })
    local response = runtime:aitheron_chat(id, { role = "user", content = "hi" })
    assert(response.message.content == "ok")
    runtime:stop()
end

------------------------------------------------------------------------
-- A named provider works without a Runtime-level default; an Aitheron
-- without a name still requires the default.
------------------------------------------------------------------------
do
    local runtime = HostBootstrap({
        aitherons_enabled = true,
        max_resident_aitherons = 2,
        timeout = 5,
        total_timeout = 5,
        chat_providers = {
            only = fake("only-model", { { content = "only answer" } })
        }
    })
    runtime:start()
    assert_error(function()
        runtime:create_aitheron({ name = "a" })
    end, "without a chat provider")
    local id = runtime:create_aitheron({ name = "a", provider = "only" })
    local response = runtime:aitheron_chat(id, { role = "user", content = "hi" })
    assert(response.message.content == "only answer")
    assert(response.model == "only-model")
    runtime:stop()
end

------------------------------------------------------------------------
-- Resilience and fallbacks declared on a named provider reuse the same
-- factory wrapping as the default provider: a retryable failure on the
-- named primary falls back to its declared fallback chain.
------------------------------------------------------------------------
do
    local runtime = HostBootstrap({
        aitherons_enabled = true,
        max_resident_aitherons = 2,
        timeout = 5,
        total_timeout = 5,
        chat = fake("default-model", { { content = "default" } }),
        chat_providers = {
            resilient = fake("primary-model", {
                { error = { message = "rate limited", status = 429,
                    retryable = true } }
            }, {
                resilience = { retry = { max_attempts = 1 } },
                fallbacks = {
                    fake("fallback-model", { { content = "from fallback" } })
                }
            })
        }
    })
    runtime:start()
    local id = runtime:create_aitheron({ name = "a", provider = "resilient" })
    local response = runtime:aitheron_chat(id, { role = "user", content = "hi" })
    assert(response.message.content == "from fallback")
    assert(response.model == "fallback-model")
    runtime:stop()
end

------------------------------------------------------------------------
-- Direct Lua embedding may declare an already constructed instance.
-- The tool loop runs against the named instance, not the default.
------------------------------------------------------------------------
do
    local named_calls = 0
    local named = {
        supports_tools = true,
        model = "instance-model",
        chat = function(_, messages)
            named_calls = named_calls + 1
            if named_calls == 1 then
                return {
                    model = "instance-model",
                    finish_reason = "tool_calls",
                    message = {
                        role = "assistant",
                        content = "",
                        tool_calls = {
                            { id = "call-1", name = "get_time", arguments = {} }
                        }
                    }
                }
            end
            assert(messages[#messages].role == "tool")
            assert(messages[#messages].content == "12:00 UTC")
            return {
                model = "instance-model",
                finish_reason = "stop",
                message = { role = "assistant", content = "time ready" }
            }
        end
    }
    local default_calls = 0
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 2,
        debug = false,
        timeout = 5,
        total_timeout = 5,
        chat_provider = {
            supports_tools = true,
            chat = function()
                default_calls = default_calls + 1
                return {
                    model = "default-model",
                    message = { role = "assistant", content = "default" }
                }
            end
        },
        chat_providers = { instance = named },
        tools = { allow = { "get_time" } }
    })
    runtime:register_tool({
        name = "get_time",
        description = "Get a time",
        input_schema = { type = "object", properties = {} },
        handler = function()
            return "12:00 UTC"
        end,
        timeout = 1000
    })
    runtime:start()
    local id = runtime:create_aitheron({
        name = "a",
        provider = "instance",
        tools = { "get_time" }
    })
    local response = runtime:aitheron_chat(id, { role = "user", content = "time?" })
    assert(response.message.content == "time ready")
    assert(named_calls == 2)
    assert(default_calls == 0)
    runtime:stop()
end

------------------------------------------------------------------------
-- A named provider that does not support tools is rejected at creation
-- when the Aitheron would be offered tools, and accepted with an empty
-- tool subset.
------------------------------------------------------------------------
do
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 2,
        debug = false,
        timeout = 5,
        total_timeout = 5,
        chat_provider = {
            supports_tools = true,
            chat = function()
                return {
                    model = "default-model",
                    message = { role = "assistant", content = "default" }
                }
            end
        },
        chat_providers = {
            plain = {
                supports_tools = false,
                chat = function()
                    return {
                        model = "plain-model",
                        message = { role = "assistant", content = "plain" }
                    }
                end
            }
        },
        tools = { allow = { "get_time" } }
    })
    runtime:register_tool({
        name = "get_time",
        description = "Get a time",
        input_schema = { type = "object", properties = {} },
        handler = function()
            return "12:00 UTC"
        end,
        timeout = 1000
    })
    runtime:start()
    assert_error(function()
        runtime:create_aitheron({ name = "a", provider = "plain" })
    end, "does not support tools")
    local id = runtime:create_aitheron({
        name = "a",
        provider = "plain",
        tools = {}
    })
    local response = runtime:aitheron_chat(id, { role = "user", content = "hi" })
    assert(response.message.content == "plain")
    runtime:stop()
end

------------------------------------------------------------------------
-- A custom provider type registered before start resolves as a named
-- provider, mirroring the deferred resolution of the default provider.
------------------------------------------------------------------------
do
    local runtime = HostBootstrap({
        aitherons_enabled = true,
        max_resident_aitherons = 2,
        timeout = 5,
        total_timeout = 5,
        chat = fake("default-model", { { content = "default" } }),
        chat_providers = {
            custom = { provider = "acme.chat", model = "acme-model" }
        }
    })
    runtime:register_provider("acme.chat", {
        new = function(options)
            return {
                model = options.model,
                chat = function()
                    return {
                        model = options.model,
                        message = { role = "assistant", content = "acme" }
                    }
                end
            }
        end
    }, "chat")
    runtime:start()
    local id = runtime:create_aitheron({ name = "a", provider = "custom" })
    local response = runtime:aitheron_chat(id, { role = "user", content = "hi" })
    assert(response.message.content == "acme")
    assert(response.model == "acme-model")
    runtime:stop()
end

------------------------------------------------------------------------
-- An unregistered provider type in a named declaration fails at start
-- with the declared name in the error, and invalid declarations fail
-- at construction.
------------------------------------------------------------------------
do
    local runtime = HostBootstrap({
        aitherons_enabled = true,
        timeout = 5,
        total_timeout = 5,
        chat = fake("default-model", { { content = "default" } }),
        chat_providers = {
            broken = { provider = "no.such.provider", model = "m" }
        }
    })
    assert_error(function()
        runtime:start()
    end, "Unsupported chat provider: no.such.provider (named provider 'broken')")

    assert_error(function()
        HostBootstrap({
            timeout = 5,
            chat_providers = { bad = { model = "m" } }
        })
    end, "chat_providers.bad must declare a provider name")

    assert_error(function()
        HostBootstrap({
            timeout = 5,
            chat_providers = "fast"
        })
    end, "chat_providers must be a table")
end

print("named_chat_providers_test ok")
