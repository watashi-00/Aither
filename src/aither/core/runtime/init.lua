local Config = require("aither.core.config")
local Embeddings = require("aither.core.embeddings")
local Chat = require("aither.core.chat")
local Agents = require("aither.core.agents")
local Extensions = require("aither.core.extensions")

---@class AitherRuntime
---@field config AitherConfig
---@field state AitherRuntimeState
---@field agents AitherAgentManager
---@field extensions AitherExtensionManager
---@field status fun(self: AitherRuntime): AitherRuntimeState
---@field start fun(self: AitherRuntime): AitherRuntime
---@field stop fun(self: AitherRuntime)
---@field embed fun(self: AitherRuntime, input: string): AitherEmbeddingResponse
---@field chat fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherChatResponse
---@field load_extension fun(self: AitherRuntime, manifest_path: string, config: table?): table
---@field load_extensions fun(self: AitherRuntime, root_path: string?): table[]
---@field invoke_extension fun(self: AitherRuntime, name: string, method: string, arguments: table?): any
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
    self.extensions = Extensions.new(self)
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

    local extension_error = self.extensions:shutdown_all()
    self.agents:destroy_all()
    self.state = RuntimeState.STOPPED
    if extension_error then
        error(extension_error, 2)
    end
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

---@param manifest_path string
---@param config table?
---@return table
function Runtime:load_extension(manifest_path, config)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to load an extension", 2)
    end
    return self.extensions:load(manifest_path, config)
end

---@param root_path string?
---@return table[]
function Runtime:load_extensions(root_path)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to load extensions", 2)
    end
    return self.extensions:load_all(root_path)
end

---@param name string
---@param method string
---@param arguments table?
---@return any
function Runtime:invoke_extension(name, method, arguments)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to invoke an extension", 2)
    end
    return self.extensions:invoke(name, method, arguments)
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