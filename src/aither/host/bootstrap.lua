local Aither = require("aither")

-- Every host configuration key the SDKs may send. Unknown keys fail
-- here instead of being silently dropped, so a typo cannot quietly
-- discard the declared limit, provider, or policy.
local HOST_CONFIG_KEYS = {
    aitherons_enabled = true,
    max_resident_aitherons = true,
    max_aitheron_history_turns = true,
    timeout = true,
    total_timeout = true,
    concurrency = true,
    limits = true,
    max_tool_steps = true,
    max_tool_result_bytes = true,
    token_counter = true,
    observability = true,
    tools = true,
    chat_providers = true,
    chat = true,
    embedding = true,
    vector_store = true,
    session_store = true
}

return function(config)
    if type(config) ~= "table" then
        error("Host configuration must be a table", 2)
    end
    for key in pairs(config) do
        if not HOST_CONFIG_KEYS[key] then
            error(tostring(key)
                .. " is not a supported host configuration option", 2)
        end
    end

    return Aither.new({
        aitherons_enabled = config.aitherons_enabled,
        max_resident_aitherons = config.max_resident_aitherons,
        max_aitheron_history_turns = config.max_aitheron_history_turns,
        timeout = config.timeout or 90,
        total_timeout = config.total_timeout or config.timeout or 90,
        concurrency = config.concurrency,
        limits = config.limits,
        max_tool_steps = config.max_tool_steps,
        max_tool_result_bytes = config.max_tool_result_bytes,
        token_counter = config.token_counter,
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
