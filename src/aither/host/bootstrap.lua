local Aither = require("aither")
local create_provider = require("aither.providers.registry")

return function(config)
    if type(config) ~= "table" then
        error("Host configuration must be a table", 2)
    end
    for _, key in ipairs({ "agentic", "max_resident_agents", "max_agents" }) do
        if config[key] ~= nil then
            error(key .. " is not a supported host configuration option", 2)
        end
    end

    local chat_provider
    local chat_options
    if type(config.chat) == "table"
        and type(config.chat.provider) == "string"
        and (config.chat.provider == "ollama" or config.chat.provider == "openai")
        and config.chat.module_path == nil then
        chat_options = {}
        for key, value in pairs(config.chat) do
            if key ~= "provider" and key ~= "module_path" then
                chat_options[key] = value
            end
        end
        chat_provider = config.chat.provider
    else
        chat_provider = create_provider(config.chat, "chat")
    end

    return Aither.new({
        aitherons_enabled = config.aitherons_enabled,
        max_resident_aitherons = config.max_resident_aitherons,
        max_aitheron_history_turns = config.max_aitheron_history_turns,
        debug = config.debug == true,
        timeout = config.timeout or 90,
        total_timeout = config.total_timeout or config.timeout or 90,
        concurrency = config.concurrency,
        limits = config.limits,
        chat_provider = chat_provider,
        chat = chat_options,
        embedding_provider = create_provider(config.embedding, "embedding"),
        vector_store = create_provider(config.vector_store, "vector_store"),
        session_store = create_provider(config.session_store, "session_store")
    })
end
