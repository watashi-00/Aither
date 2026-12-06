local Aither = require("aither")
local create_provider = require("aither.providers.registry")

return function(config)
    if type(config) ~= "table" then
        error("Host configuration must be a table", 2)
    end

    return Aither.new({
        aitherons_enabled = config.aitherons_enabled,
        agentic = config.agentic,
        max_resident_aitherons = config.max_resident_aitherons,
        max_aitheron_history_turns = config.max_aitheron_history_turns,
        max_resident_agents = config.max_resident_agents,
        max_agents = config.max_agents,
        debug = config.debug == true,
        timeout = config.timeout or 90,
        total_timeout = config.total_timeout or config.timeout or 90,
        concurrency = config.concurrency,
        chat_provider = create_provider(config.chat, "chat"),
        embedding_provider = create_provider(config.embedding, "embedding"),
        vector_store = create_provider(config.vector_store, "vector_store"),
        session_store = create_provider(config.session_store, "session_store")
    })
end
