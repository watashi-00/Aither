local Aither = require("aither")
local create_provider = require("aither.providers.registry")

return function(config)
    if type(config) ~= "table" then
        error("Host configuration must be a table", 2)
    end

    return Aither.new({
        max_agents = config.max_agents or 1,
        debug = config.debug == true,
        timeout = config.timeout or 90,
        total_timeout = config.total_timeout or config.timeout or 90,
        concurrency = config.concurrency,
        chat_provider = create_provider(config.chat, "chat"),
        embedding_provider = create_provider(config.embedding, "embedding")
    })
end
