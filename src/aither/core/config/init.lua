---@class Config: AitherConfig
local Config = {}
Config.__index = Config

local function is_positive_integer(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
        and value % 1 == 0
        and value > 0
end

local function validate_concurrency(config)
    if config == nil then
        return true
    end
    if type(config) ~= "table" then
        return false, "concurrency must be a table"
    end
    if not is_positive_integer(config.max_in_flight) then
        return false, "concurrency.max_in_flight must be a positive integer"
    end
    if config.max_in_flight > 65536 then
        return false, "concurrency.max_in_flight must not exceed 65536"
    end
    if type(config.max_queued) ~= "number"
        or config.max_queued ~= config.max_queued
        or config.max_queued == math.huge
        or config.max_queued == -math.huge
        or config.max_queued % 1 ~= 0
        or config.max_queued < 0 then
        return false, "concurrency.max_queued must be a non-negative integer"
    end
    if config.max_queued > 65536 - config.max_in_flight then
        return false, "concurrency.max_in_flight + max_queued must not exceed 65536"
    end
    if config.worker_count ~= nil
        and (not is_positive_integer(config.worker_count)
            or config.worker_count > 64
            or config.worker_count > config.max_in_flight) then
        return false, "concurrency.worker_count must be a positive integer no greater than 64 and max_in_flight"
    end
    if config.max_pending_events ~= nil
        and not is_positive_integer(config.max_pending_events) then
        return false, "concurrency.max_pending_events must be a positive integer"
    end
    if config.max_pending_events ~= nil and config.max_pending_events > 65536 then
        return false, "concurrency.max_pending_events must not exceed 65536"
    end
    if config.provider_limits ~= nil then
        if type(config.provider_limits) ~= "table" then
            return false, "concurrency.provider_limits must be a table"
        end
        for provider, limit in pairs(config.provider_limits) do
            if type(provider) ~= "string" or provider == "" then
                return false, "concurrency.provider_limits keys must be non-empty strings"
            end
            if not is_positive_integer(limit) then
                return false, "concurrency provider limits must be positive integers"
            end
        end
    end
    return true
end

---@param config AitherConfig
---@return Config
function Config.new(config)
    local valid, err = Config.validate(config)

    if not valid then
        error("Invalid Aither Configuration: " ..err, 2)
    end

    ---@type Config
    local self = setmetatable({}, Config)

    self.max_agents = config.max_agents
    self.debug      = config.debug
    self.timeout    = config.timeout
    self.total_timeout = config.total_timeout or config.timeout
    self.embedding_provider = config.embedding_provider
    self.chat_provider = config.chat_provider
    self.concurrency = config.concurrency

    return self
end

---@param config AitherConfig
---@return boolean, string?
function Config.validate(config)
    if type(config) ~= "table" then
        return false, "config must be a table"
    end

    if type(config.max_agents) ~= "number"
        or config.max_agents % 1 ~= 0
        or config.max_agents <= 0 then
        return false, "max_agents must be a positive integer"
    end

    if type(config.debug) ~= "boolean" then
        return false, "debug must be a boolean"
    end

    if type(config.timeout) ~= "number"
        or config.timeout ~= config.timeout
        or config.timeout == math.huge
        or config.timeout == -math.huge
        or config.timeout <= 0 then
        return false, "timeout must be a finite positive number"
    end

    if config.total_timeout ~= nil
        and (type(config.total_timeout) ~= "number"
            or config.total_timeout ~= config.total_timeout
            or config.total_timeout == math.huge
            or config.total_timeout == -math.huge
            or config.total_timeout <= 0) then
        return false, "total_timeout must be a finite positive number"
    end

    local concurrency_valid, concurrency_error = validate_concurrency(config.concurrency)
    if not concurrency_valid then
        return false, concurrency_error
    end

    if config.embedding_provider ~= nil
        and (type(config.embedding_provider) ~= "table"
            or type(config.embedding_provider.embed) ~= "function") then
        return false, "embedding_provider must expose an embed function"
    end

    if config.chat_provider ~= nil
        and (type(config.chat_provider) ~= "table"
            or type(config.chat_provider.chat) ~= "function") then
        return false, "chat_provider must expose a chat function"
    end

    return true
end

---@class AitherChatConfig
---@field chat_provider AitherChatProvider?
---@field timeout number
---@field total_timeout number?

---@class AitherConfig : AitherChatConfig
---@field max_agents integer
---@field debug boolean
---@field concurrency AitherConcurrencyOptions?
---@field embedding_provider AitherEmbeddingProvider?

---@class AitherConcurrencyOptions
---@field max_in_flight integer
---@field max_queued integer
---@field max_pending_events integer?
---@field worker_count integer? Defaults to min(4, max_in_flight).
---@field provider_limits table<string, integer>?

---@alias AitherChatMessageRole "system"|"user"|"assistant"|"tool"

---@class AitherEmbeddingProvider
---@field embed fun(self: AitherEmbeddingProvider, input: string, options?: table): AitherEmbeddingProviderResponse

---@class AitherEmbeddingProviderResponse
---@field vector number[]
---@field model string

---@class AitherChatProvider
---@field supports_worker_transport? boolean
---@field chat fun(self: AitherChatProvider, messages: AitherChatMessage[], options: table): AitherChatProviderResponse
---@field chat_stream? fun(self: AitherChatProvider, messages: AitherChatMessage[], options: table): AitherChatProviderStream

---@class AitherChatMessage
---@field role AitherChatMessageRole
---@field content string|table

---@class AitherChatProviderResponse
---@field message AitherChatMessage
---@field model string
---@field finish_reason string?
---@field usage AitherChatUsage?

---@class AitherChatUsage
---@field prompt_tokens number?
---@field completion_tokens number?
---@field total_tokens number?

---@class AitherChatResponse : AitherChatProviderResponse

---@class AitherChatStreamEvent
---@field type "delta"|"completed"
---@field content string?
---@field response AitherChatResponse?

---@class AitherChatProviderStream
---@field next fun(self: AitherChatProviderStream): AitherChatStreamEvent?
---@field close fun(self: AitherChatProviderStream)

---@class AitherChatStream : AitherChatProviderStream

---@class AitherEmbeddingResponse
---@field vector number[]
---@field model string
---@field dimensions number

return Config