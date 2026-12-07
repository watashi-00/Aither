local PROVIDERS = {
    chat = {
        ollama = function()
            return require("aither.providers.ollama_chat")
        end,
        openai = function()
            return require("aither.providers.openai_chat")
        end,
        anthropic = function()
            return require("aither.providers.anthropic_chat")
        end
    },
    embedding = {
        ollama = function()
            return require("aither.providers.ollama_embeddings")
        end,
        openai = function()
            return require("aither.providers.openai_embeddings")
        end
    },
    vector_store = {
        memory = function()
            return require("aither.providers.memory_vector_store")
        end,
        postgres = function()
            return require("aither.providers.postgres.vector_store")
        end,
        qdrant = function()
            return require("aither.providers.qdrant_vector_store")
        end
    },
    session_store = {
        memory = function()
            return require("aither.providers.memory_session_store")
        end,
        postgres = function()
            return require("aither.providers.postgres.session_store")
        end
    }
}

return function(config, capability)
    if config == nil then
        return nil
    end
    if type(config) ~= "table" or type(config.provider) ~= "string" then
        error(capability .. " provider configuration requires a provider name", 2)
    end

    local write_policy = config.write_policy
    if write_policy == nil then
        write_policy = "fail_fast"
    end
    if capability ~= "session_store" and capability ~= "vector_store" then
        if config.write_policy ~= nil or config.outbox ~= nil then
            error("write_policy and outbox are only supported by persistence providers", 2)
        end
    elseif write_policy ~= "fail_fast" and write_policy ~= "outbox" then
        error(capability .. " write_policy must be 'fail_fast' or 'outbox'", 2)
    elseif write_policy == "outbox" and type(config.outbox) ~= "table" then
        error(capability .. " outbox configuration must be a table when write_policy is 'outbox'", 2)
    elseif write_policy == "fail_fast" and config.outbox ~= nil then
        error(capability .. " outbox configuration requires write_policy = 'outbox'", 2)
    end

    local providers = PROVIDERS[capability]
    local provider_loader = providers and providers[config.provider]
    local provider_module
    if provider_loader then
        if config.module_path ~= nil then
            error("module_path cannot be used with a built-in provider", 2)
        end
        provider_module = provider_loader()
    else
        local module_path = config.module_path
        if module_path == nil then
            error("Unsupported " .. capability .. " provider: " .. config.provider, 2)
        end
        if type(module_path) ~= "string" or module_path:match("^%s*$") then
            error(capability .. " provider module_path must be a non-empty string", 2)
        end

        local module_chunk, load_error = loadfile(module_path)
        if not module_chunk then
            error(
                "Unable to load custom " .. capability .. " provider module '"
                    .. module_path .. "': " .. load_error,
                2
            )
        end

        provider_module = module_chunk()
        if type(provider_module) ~= "table"
            or type(provider_module.new) ~= "function" then
            error(
                "Custom " .. capability .. " provider module must return a table with a new function",
                2
            )
        end
    end

    local provider_options = {}
    for key, value in pairs(config) do
        if key ~= "provider"
            and key ~= "module_path"
            and key ~= "write_policy"
            and key ~= "outbox" then
            provider_options[key] = value
        end
    end
    local store = provider_module.new(provider_options)
    if write_policy ~= "outbox" then
        return store
    end

    local kind = capability == "session_store" and "session" or "vector"
    local ok, wrapped = pcall(function()
        return require("aither.providers.outbox_store").new(
            kind,
            store,
            config.outbox
        )
    end)
    if not ok then
        if type(store) == "table" and type(store.close) == "function" then
            pcall(store.close, store)
        end
        error(tostring(wrapped), 2)
    end
    return wrapped
end
