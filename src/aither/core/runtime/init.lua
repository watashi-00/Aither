local Config = require("aither.core.config")
local Embeddings = require("aither.core.embeddings")
local Chat = require("aither.core.chat")
local Agents = require("aither.core.agents")

---@class AitherRuntime
---@field config AitherConfig
---@field state AitherRuntimeState
---@field agents AitherAgentManager
---@field status fun(self: AitherRuntime): AitherRuntimeState
---@field start fun(self: AitherRuntime): AitherRuntime
---@field stop fun(self: AitherRuntime)
---@field embed fun(self: AitherRuntime, input: string): AitherEmbeddingResponse
---@field chat fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherChatResponse
---@field create_agent fun(self: AitherRuntime, config: AitherAgentConfig): integer
---@field agent_chat fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse
---@field clear_agent_history fun(self: AitherRuntime, id: integer)
---@field destroy_agent fun(self: AitherRuntime, id: integer)

---@class Runtime : AitherRuntime
local Runtime = {}
Runtime.__index = Runtime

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
    ---@type AitherRuntime
    local self = {
        config = Config.new(config),
        state  = RuntimeState.CREATED
    }
    self.agents = Agents.new(
        self.config.max_agents,
        self.config.chat_provider,
        self.config.timeout
    )
    return setmetatable(self, Runtime)
end

---@return AitherRuntimeState state Current runtime state.
function Runtime:status()
    return self.state
end

---@return AitherRuntime
function Runtime:start()
    if self.state ~= RuntimeState.CREATED then
        error("Runtime can only be started from CREATED state", 2)
    end

    self.state = RuntimeState.RUNNING
    return self
end

---@return nil
function Runtime:stop()
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime can only be stopped from RUNNING state", 2)
    end

    self.agents:destroy_all()
    self.state = RuntimeState.STOPPED
end

---@param input string
---@return AitherEmbeddingResponse
function Runtime:embed(input)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    return Embeddings.generate(self.config, input)
end

---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatResponse
function Runtime:chat(messages, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to send chat messages", 2)
    end

    return Chat.complete(self.config, messages, options)
end

---@param config AitherAgentConfig
---@return integer agent_id
function Runtime:create_agent(config)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create an agent", 2)
    end
    return self.agents:create(config)
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatResponse
function Runtime:agent_chat(id, message, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to chat with an agent", 2)
    end
    return self.agents:chat(id, message, options)
end

---@param id integer
function Runtime:clear_agent_history(id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to clear agent history", 2)
    end
    self.agents:clear_history(id)
end

---@param id integer
function Runtime:destroy_agent(id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to destroy an agent", 2)
    end
    self.agents:destroy(id)
end

return Runtime