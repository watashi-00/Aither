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
    if not provider_loader then
        error("Unsupported " .. capability .. " provider: " .. config.provider, 2)
    end

    local provider_options = {}
    for key, value in pairs(config) do
        if key ~= "provider" then
            provider_options[key] = value
        end
    end
    return provider_loader().new(provider_options)
end
