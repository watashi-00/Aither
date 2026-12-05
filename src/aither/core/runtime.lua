---@class Runtime : AitherRuntime
local Runtime = {}
Runtime.__index = Runtime

local Config = require("aither.core.config")

---@class AitherRuntime
---@field config AitherConfig
---@field state  AitherRuntimeState

---@enum AitherRuntimeState
local RuntimeState = {
    CREATED = "CREATED",
    RUNNING = "RUNNING",
    STOPPED = "STOPPED",
    FAILED = "FAILED"
}

---@param config AitherConfig
---@return AitherRuntime
function Runtime.new(config)
    local self = {
        config = Config.new(config),
        state  = RuntimeState.CREATED
    }
    return setmetatable(self, Runtime)
end

---@return AitherRuntimeState state Current runtime state.
function Runtime:status()
    return self.state
end

function Runtime:start()
    if self.state ~= RuntimeState.CREATED then
        error("Runtime can only be started from CREATED state", 2)
    end

    self.state = RuntimeState.RUNNING
    return self
end

function Runtime:stop()
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime can only be stopped from RUNNING state", 2)
    end

    self.state = RuntimeState.STOPPED
end

---@param input string
---@return AitherEmbeddingResponse
function Runtime:embed(input)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    if type(input) ~= "string" or input:match("^%s*$") then
        error("Embedding input must be a non-empty string", 2)
    end

    local provider = self.config.embedding_provider
    if not provider then
        error("No embedding provider is configured", 2)
    end

    local response = provider:embed(input, {
        timeout = self.config.timeout
    })

    if type(response) ~= "table" or type(response.vector) ~= "table" then
        error("Embedding provider must return a response with a vector", 2)
    end

    local dimensions = #response.vector
    if dimensions == 0 then
        error("Embedding provider returned an empty vector", 2)
    end

    local entries = 0
    for index in pairs(response.vector) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1
            or index > dimensions then
            error("Embedding provider returned an invalid vector shape", 2)
        end
        entries = entries + 1
    end

    if entries ~= dimensions then
        error("Embedding provider returned an invalid vector shape", 2)
    end

    for index = 1, dimensions do
        local value = response.vector[index]
        if type(value) ~= "number"
            or value ~= value
            or value == math.huge
            or value == -math.huge then
            error("Embedding provider returned an invalid vector value at index " .. index, 2)
        end
    end

    if type(response.model) ~= "string" or response.model:match("^%s*$") then
        error("Embedding provider must return a non-empty model name", 2)
    end

    return {
        vector = response.vector,
        model = response.model,
        dimensions = dimensions
    }
end

return Runtime