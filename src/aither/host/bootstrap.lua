local Aither = require("aither")

return function(config)
    if type(config) ~= "table" then
        error("Host configuration must be a table", 2)
    end
    for _, key in ipairs({ "agentic", "max_resident_agents", "max_agents" }) do
        if config[key] ~= nil then
            error(key .. " is not a supported host configuration option", 2)
        end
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
        max_tool_steps = config.max_tool_steps,
        max_tool_result_bytes = config.max_tool_result_bytes,
        token_counter = config.token_counter,
        events = config.events,
        observability = config.observability,
        tools = config.tools,
        chat_providers = config.chat_providers,
        provider_configs = {
            chat = config.chat,
            embedding = config.embedding,
            vector_store = config.vector_store,
            session_store = config.session_store
        }
    })
end
