local Config = require("aither.core.config")
local Embeddings = require("aither.core.embeddings")
local Chat = require("aither.core.chat")
local ChatStreams = require("aither.core.chat.streams")
local Agents = require("aither.core.agents")
local Extensions = require("aither.core.extensions")
local Scheduler = require("aither.core.scheduler")
local WorkerTransport = require("aither.transport.worker_pool")
local JSON = require("aither.codecs.json")

local ASYNC_AGENT_STREAM = {}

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

local function ensure_scheduler(self, level)
    if not self.scheduler then
        error("Runtime concurrency is not configured", level or 3)
    end
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to manage executions", level or 3)
    end
end

local function ensure_agent_has_no_execution(self, id, level)
    if (self.scheduler and self.scheduler:has_agent_task(id))
        or (self.async_agent_tasks and self.async_agent_tasks[id] ~= nil) then
        error("Agent has an active scheduled execution", level or 3)
    end
end

local function is_positive_integer(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
        and value % 1 == 0
        and value > 0
end

local function copy_value(value, copies)
    if type(value) ~= "table" or value == JSON.null then
        return value
    end
    copies = copies or {}
    if copies[value] then
        return copies[value]
    end
    local copy = {}
    copies[value] = copy
    for key, item in pairs(value) do
        copy[copy_value(key, copies)] = copy_value(item, copies)
    end
    local metatable = getmetatable(value)
    if type(metatable) == "table" then
        setmetatable(copy, metatable)
    end
    return copy
end

local function timeout_to_milliseconds(timeout, name)
    if type(timeout) ~= "number"
        or timeout ~= timeout
        or timeout == math.huge
        or timeout == -math.huge
        or timeout <= 0 then
        error(name .. " must be a finite positive number", 3)
    end
    local timeout_ms = math.ceil(timeout * 1000)
    if timeout_ms > 4294967295 then
        error(name .. " exceeds the transport limit", 3)
    end
    return timeout_ms
end

local function ensure_worker_pool(self)
    if self.worker_pool then
        return
    end
    local concurrency = self.config.concurrency
    if not concurrency then
        error("Runtime concurrency is not configured", 3)
    end
    local transport = require("aither.transport.native")
    local worker_count = concurrency.worker_count
        or math.min(4, concurrency.max_in_flight)
    local max_pending_events = concurrency.max_pending_events
        or concurrency.max_in_flight + concurrency.max_queued
    self.worker_pool = transport.new_worker_pool(
        worker_count,
        concurrency.max_in_flight,
        max_pending_events
    )
end

local function cancel_async_task(self, task)
    task.cancel_requested = true
    if task.native_id and self.worker_pool then
        self.worker_pool:cancel(task.native_id)
    end
    if task.stream then
        task.stream:close()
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
    ensure_scheduler(self)
    if agent_id ~= nil then
        if not is_positive_integer(agent_id) then
            return self.scheduler:submit(request, provider, deadline_ms, agent_id)
        end
        if not self.agents.agents[agent_id] then
            error("Agent is not active", 2)
        end
    end
    return self.scheduler:submit(request, provider, deadline_ms, agent_id)
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return integer? execution_id
---@return string? error_code
function Runtime:submit_agent_chat_stream(id, message, options)
    ensure_scheduler(self)
    if type(id) ~= "number" or id % 1 ~= 0 or id < 1 then
        error("Agent identifier must be a positive integer", 2)
    end
    if not self.agents.agents[id] then
        error("Agent is not active", 2)
    end
    local provider = self.config.chat_provider
    if not provider
        or type(provider.chat_stream) ~= "function"
        or provider.supports_worker_transport ~= true then
        error("Configured chat provider does not support native worker-pool streaming", 2)
    end
    if options ~= nil and type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    if options and options.timeout ~= nil then
        timeout_to_milliseconds(options.timeout, "timeout")
    end
    if type(message) ~= "table"
        or message.role ~= "user"
        or (type(message.content) ~= "string" and type(message.content) ~= "table") then
        error("Agent chat requires a user message with string or structured content", 2)
    end
    options = copy_value(options or {})
    local total_timeout_ms = timeout_to_milliseconds(
        options.total_timeout or options.timeout or self.config.total_timeout,
        "total_timeout"
    )
    local deadline_ms = self.scheduler.clock() + total_timeout_ms
    local request = {
        runtime_kind = ASYNC_AGENT_STREAM,
        message = copy_value(message),
        options = options
    }
    ensure_worker_pool(self)
    return self.scheduler:submit(request, "chat", deadline_ms, id)
end

---@return table events
function Runtime:poll_executions()
    ensure_scheduler(self)
    local output = {
        requests = {},
        cancellations = {},
        completions = {},
        stream_events = {}
    }

    local function resume_task(task)
        local ok, yielded, value = coroutine.resume(task.coroutine)
        if task.native_id and task.channel and not task.channel.terminal then
            self.native_tasks[task.native_id] = task
        end
        if not ok then
            task.failure = tostring(yielded)
            task.state = "finished"
            if task.stream then
                local close_ok, close_error = pcall(function()
                    task.stream:close()
                end)
                if not close_ok then
                    task.failure = task.failure
                        .. "; failed to close Agent chat stream: "
                        .. tostring(close_error)
                end
            end
            self.async_tasks[task.id] = nil
            self.async_agent_tasks[task.agent_id] = nil
            self.scheduler:complete(task.id, nil, task.failure)
            local stream_event = {
                id = task.id,
                agent_id = task.agent_id,
                type = task.cancel_requested
                    and (task.cancel_reason == "TIMED_OUT" and "timed_out" or "cancelled")
                    or "failed"
            }
            if not task.cancel_requested then
                stream_event.error = task.failure
            end
            output.stream_events[#output.stream_events + 1] = stream_event
            return
        end

        if coroutine.status(task.coroutine) == "dead" then
            task.state = "finished"
            self.async_tasks[task.id] = nil
            self.async_agent_tasks[task.agent_id] = nil
            self.scheduler:complete(task.id, task.result)
            if task.pending_event then
                output.stream_events[#output.stream_events + 1] = {
                    id = task.id,
                    agent_id = task.agent_id,
                    event = task.pending_event
                }
                task.pending_event = nil
            elseif task.cancel_requested then
                output.stream_events[#output.stream_events + 1] = {
                    id = task.id,
                    agent_id = task.agent_id,
                    type = task.cancel_reason == "TIMED_OUT" and "timed_out" or "cancelled"
                }
            end
        elseif yielded == "io" then
            task.state = "waiting_io"
        elseif yielded == "event" then
            task.state = "ready"
            output.stream_events[#output.stream_events + 1] = {
                id = task.id,
                agent_id = task.agent_id,
                event = value
            }
        else
            task.failure = "Agent chat coroutine yielded an unsupported value"
            task.state = "finished"
            if task.stream then
                local close_ok, close_error = pcall(function()
                    task.stream:close()
                end)
                if not close_ok then
                    task.failure = task.failure
                        .. "; failed to close Agent chat stream: "
                        .. tostring(close_error)
                end
            end
            self.async_tasks[task.id] = nil
            self.async_agent_tasks[task.agent_id] = nil
            self.scheduler:complete(task.id, nil, task.failure)
            output.stream_events[#output.stream_events + 1] = {
                id = task.id,
                agent_id = task.agent_id,
                type = "failed",
                error = task.failure
            }
        end
    end

    local function start_task(execution)
        local request = execution.request
        if type(request) ~= "table" or request.runtime_kind ~= ASYNC_AGENT_STREAM then
            output.requests[#output.requests + 1] = execution
            return
        end

        local task = {
            id = execution.id,
            agent_id = execution.agent_id,
            state = "ready",
            native_id = nil,
            cancel_requested = false
        }
        local remaining_ms = execution.deadline_ms - self.scheduler.clock()
        if remaining_ms <= 0 then
            self.scheduler:complete(task.id, nil, "TIMED_OUT")
            return
        end
        self.async_tasks[task.id] = task
        self.async_agent_tasks[task.agent_id] = task.id
        local async_transport = WorkerTransport.new(self.worker_pool, task)
        local options = copy_value(request.options)
        local requested_total_timeout_ms = timeout_to_milliseconds(
            options.total_timeout or options.timeout or self.config.total_timeout,
            "total_timeout"
        )
        options.total_timeout = math.min(requested_total_timeout_ms, remaining_ms) / 1000
        options._aither_transport = async_transport
        task.coroutine = coroutine.create(function()
            task.stream = self.agents:chat_stream(
                task.agent_id,
                request.message,
                options
            )
            while true do
                local event = task.stream:next()
                if event == nil then
                    return
                end
                if event.type == "completed" then
                    task.result = event.response
                    task.pending_event = event
                    return
                end
                coroutine.yield("event", event)
            end
        end)
        resume_task(task)
    end

    local function process_batch(batch)
        for _, cancellation in ipairs(batch.cancellations) do
            output.cancellations[#output.cancellations + 1] = cancellation
            local task = self.async_tasks[cancellation.id]
            if task then
                task.cancel_reason = cancellation.reason
                cancel_async_task(self, task)
            end
        end
        for _, completion in ipairs(batch.completions) do
            output.completions[#output.completions + 1] = completion
        end
        for _, execution in ipairs(batch.requests) do
            start_task(execution)
        end
    end

    local batch = self.scheduler:poll()
    process_batch(batch)

    local ready_ids = {}
    for id, task in pairs(self.async_tasks) do
        if task.state == "ready" then
            ready_ids[#ready_ids + 1] = id
        end
    end
    table.sort(ready_ids)
    for _, id in ipairs(ready_ids) do
        local task = self.async_tasks[id]
        if task then
            resume_task(task)
        end
    end

    if self.worker_pool then
        for _, event in ipairs(self.worker_pool:poll()) do
            local task = self.native_tasks[event.id]
            if task and task.channel then
                if event.type == "data" then
                    task.channel:push(event.data)
                else
                    self.native_tasks[event.id] = nil
                    task.channel:finish(event.type, event.error)
                end
                if task.state == "waiting_io" then
                    resume_task(task)
                end
            end
        end
    end

    batch = self.scheduler:poll()
    process_batch(batch)
    return output
end

---@param id integer
---@param result any
---@param failure any?
function Runtime:complete_execution(id, result, failure)
    ensure_scheduler(self)
    if self.async_tasks[id] then
        error("Runtime-managed Agent streams complete through poll_executions", 2)
    end
    self.scheduler:complete(id, result, failure)
end

---@param id integer
---@return boolean cancelled
---@return string? error_code
function Runtime:cancel_execution(id)
    ensure_scheduler(self)
    local cancelled, error_code = self.scheduler:cancel(id)
    if cancelled then
        local task = self.async_tasks[id]
        if task then
            task.cancel_reason = "CANCELLED"
            cancel_async_task(self, task)
        end
    end
    return cancelled, error_code
end

---@param id integer
function Runtime:acknowledge_execution_cancel(id)
    ensure_scheduler(self)
    if self.async_tasks[id] then
        error("Runtime-managed Agent stream cancellation is acknowledged by its transport", 2)
    end
    self.scheduler:acknowledge_cancel(id)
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
    if self.worker_pool then
        self.worker_pool:close()
        self.worker_pool = nil
        self.native_tasks = {}
    end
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