local Config = require("aither.core.config")
local Embeddings = require("aither.core.embeddings")
local Chat = require("aither.core.chat")
local ChatStreams = require("aither.core.chat.streams")
local Agents = require("aither.core.agents")
local Extensions = require("aither.core.extensions")
local Scheduler = require("aither.core.scheduler")
local Executions = require("aither.core.runtime.executions")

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
---@field chat_stream fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherChatStream
---@field load_extension fun(self: AitherRuntime, manifest_path: string, config: table?): table
---@field load_extensions fun(self: AitherRuntime, root_path: string?): table[]
---@field invoke_extension fun(self: AitherRuntime, name: string, method: string, arguments: table?): any
---@field create_agent fun(self: AitherRuntime, config: AitherAgentConfig): integer
---@field agent_chat fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse
---@field agent_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field clear_agent_history fun(self: AitherRuntime, id: integer)
---@field destroy_agent fun(self: AitherRuntime, id: integer)
---@field chat_streams AitherChatStreams
---@field scheduler AitherScheduler?
---@field worker_pool AitherNativeWorkerPool?
---@field async_tasks table<integer, table>
---@field async_agent_tasks table<integer, integer>
---@field native_tasks table<integer, table>
---@field submit_agent_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): integer?, string?
---@field submit_execution fun(self: AitherRuntime, request: table, provider: string, deadline_ms: integer, agent_id: integer?): integer?, string?
---@field poll_executions fun(self: AitherRuntime): AitherExecutionEvents
---@field complete_execution fun(self: AitherRuntime, id: integer, result: any, failure: any?)
---@field cancel_execution fun(self: AitherRuntime, id: integer): boolean, string?
---@field acknowledge_execution_cancel fun(self: AitherRuntime, id: integer)

---@class Runtime : AitherRuntime
---@field chat_streams AitherChatStreams
---@field scheduler AitherScheduler?
---@field worker_pool AitherNativeWorkerPool?
local Runtime = {}
Runtime.__index = Runtime

---@enum AitherRuntimeState
local RuntimeState = {
    CREATED = "CREATED",
    RUNNING = "RUNNING",
    STOPPED = "STOPPED",
    FAILED = "FAILED"
}

local function ensure_agent_has_no_execution(self, id, level)
    if (self.scheduler and self.scheduler:has_agent_task(id))
        or (self.async_agent_tasks and self.async_agent_tasks[id] ~= nil) then
        error("Agent has an active scheduled execution", level or 3)
    end
end

---@class AitherExecutionEvents
---@field requests table[]
---@field cancellations table[]
---@field completions table[]
---@field stream_events AitherRuntimeStreamEvent[]

---@class AitherRuntimeStreamEvent
---@field id integer
---@field agent_id integer
---@field event AitherChatStreamEvent?
---@field type "failed"|"cancelled"|"timed_out"?
---@field error string?

---@param config AitherConfig
---@return AitherRuntime
function Runtime.new(config)
    local self = setmetatable({}, Runtime)
    self.config = Config.new(config)
    self.state = RuntimeState.CREATED
    self.agents = Agents.new(
        self.config.max_agents,
        self.config.chat_provider,
        self.config.timeout,
        self.config.total_timeout
    )
    self.chat_streams = ChatStreams.new()
    self.scheduler = nil
    self.worker_pool = nil
    self.async_tasks = {}
    self.async_agent_tasks = {}
    self.native_tasks = {}
    self.extensions = Extensions.new(self)
    if self.config.concurrency then
        local transport = require("aither.transport.native")
        self.scheduler = Scheduler.new({
            max_in_flight = self.config.concurrency.max_in_flight,
            max_queued = self.config.concurrency.max_queued,
            max_pending_events = self.config.concurrency.max_pending_events,
            provider_limits = self.config.concurrency.provider_limits,
            clock = transport.monotonic_ms
        })
    end
    return self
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

---@param request table
---@param provider string
---@param deadline_ms integer Absolute monotonic deadline in milliseconds.
---@param agent_id integer?
---@return integer? execution_id
---@return string? error_code
function Runtime:submit_execution(request, provider, deadline_ms, agent_id)
    return Executions.submit(self, request, provider, deadline_ms, agent_id)
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return integer? execution_id
---@return string? error_code
function Runtime:submit_agent_chat_stream(id, message, options)
    return Executions.submit_agent_chat_stream(self, id, message, options)
end

---@return table events
function Runtime:poll_executions()
    return Executions.poll(self)
end

---@param id integer
---@param result any
---@param failure any?
function Runtime:complete_execution(id, result, failure)
    return Executions.complete(self, id, result, failure)
end

---@param id integer
---@return boolean cancelled
---@return string? error_code
function Runtime:cancel_execution(id)
    return Executions.cancel(self, id)
end

---@param id integer
function Runtime:acknowledge_execution_cancel(id)
    return Executions.acknowledge_cancel(self, id)
end

---@return nil
function Runtime:stop()
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime can only be stopped from RUNNING state", 2)
    end
    if self.scheduler and not self.scheduler:is_idle() then
        error("Cannot stop Runtime while scheduled executions or events remain", 2)
    end
    if next(self.async_tasks) ~= nil then
        error("Cannot stop Runtime while asynchronous Agent streams remain", 2)
    end

    local stream_error = self.chat_streams:close_all()
    local extension_error = self.extensions:shutdown_all()
    self.agents:destroy_all()
    Executions.close_worker_pool(self)
    self.state = RuntimeState.STOPPED
    local errors = {}
    if stream_error then
        errors[#errors + 1] = stream_error
    end
    if extension_error then
        errors[#errors + 1] = extension_error
    end
    if #errors > 0 then
        error(table.concat(errors, "; "), 2)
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

---@param messages AitherChatMessage[]
---@param options table?
---@return integer stream_id
function Runtime:open_chat_stream(messages, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to open a chat stream", 2)
    end
    return self.chat_streams:add(
        Chat.open_stream(self.config, messages, options)
    )
end

---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatStream
function Runtime:chat_stream(messages, options)
    return self.chat_streams:reader(self:open_chat_stream(messages, options))
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return integer stream_id
function Runtime:open_agent_chat_stream(id, message, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to open an Agent chat stream", 2)
    end
    ensure_agent_has_no_execution(self, id)
    return self.chat_streams:add(
        self.agents:chat_stream(id, message, options),
        id
    )
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatStream
function Runtime:agent_chat_stream(id, message, options)
    return self.chat_streams:reader(
        self:open_agent_chat_stream(id, message, options)
    )
end

---@param id integer
---@return table?
function Runtime:next_chat_stream(id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to read a chat stream", 2)
    end
    return self.chat_streams:next(id)
end

---@param id integer
function Runtime:close_chat_stream(id)
    if self.state == RuntimeState.STOPPED then
        return
    end
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to close a chat stream", 2)
    end
    self.chat_streams:close(id)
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
    ensure_agent_has_no_execution(self, id)
    return self.agents:chat(id, message, options)
end

---@param id integer
function Runtime:clear_agent_history(id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to clear agent history", 2)
    end
    ensure_agent_has_no_execution(self, id)
    self.agents:clear_history(id)
end

---@param id integer
function Runtime:destroy_agent(id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to destroy an agent", 2)
    end
    ensure_agent_has_no_execution(self, id)
    local stream_error = self.chat_streams:close_owner(id)
    local destroy_ok, destroy_error = pcall(function()
        self.agents:destroy(id)
    end)
    if not destroy_ok then
        error(destroy_error, 2)
    end
    if stream_error then
        error(stream_error, 2)
    end
end

return Runtime