local PROVIDERS = {
    chat = {
        ollama = function()
            return require("aither.providers.ollama_chat")
        end
    },
    embedding = {
        ollama = function()
            return require("aither.providers.ollama_embeddings")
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
        if key ~= "provider" and key ~= "module_path" then
            provider_options[key] = value
        end
    end
    return provider_module.new(provider_options)
end
