local Aither = require("aither")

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

local function create_provider(config, capability)
    if config == nil then
        return nil
    end
    if type(config) ~= "table" or type(config.provider) ~= "string" then
        error(capability .. " provider configuration requires a provider name", 2)
    end

    local provider_loader = PROVIDERS[capability][config.provider]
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

return function(config)
    if type(config) ~= "table" then
        error("Host configuration must be a table", 2)
    end

    return Aither.new({
        max_agents = config.max_agents or 1,
        debug = config.debug == true,
        timeout = config.timeout or 90,
        chat_provider = create_provider(config.chat, "chat"),
        embedding_provider = create_provider(config.embedding, "embedding")
    })
end
