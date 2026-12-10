local Config = require("aither.core.config")
local Embeddings = require("aither.core.embeddings")
local Retrieval = require("aither.core.retrieval")
local Chat = require("aither.core.chat")
local ChatStreams = require("aither.core.chat.streams")
local Agents = require("aither.core.agents")
local Extensions = require("aither.core.extensions")
local Scheduler = require("aither.core.scheduler")
local Executions = require("aither.core.runtime.executions")
local Registry = require("aither.registry")
local ProviderCatalog = require("aither.providers.catalog")
local ProviderFactory = require("aither.providers.factory")
local ToolLoop = require("aither.core.chat.tool_loop")
local Hooks = require("aither.core.chat.hooks")
local Schema = require("aither.schema")
local Validation = require("aither.utils.validation")
local AsyncTools = require("aither.core.runtime.async_tools")
local Events = require("aither.core.events")

---@class AitherRuntime
---@field config AitherConfig
---@field state AitherRuntimeState
---@field aitherons AitheronManager?
---@field extensions AitherExtensionManager
---@field tool_call_events table[]? Tool events of the most recent tool-loop turn.
---@field transport_monotonic_ms (fun(): integer)? Clock override for deterministic tests.
---@field status fun(self: AitherRuntime): AitherRuntimeState
---@field retry_persistence fun(self: AitherRuntime, options?: table): table
---@field persistence_status fun(self: AitherRuntime): table
---@field start fun(self: AitherRuntime): AitherRuntime
---@field stop fun(self: AitherRuntime)
---@field embed fun(self: AitherRuntime, input: string): AitherEmbeddingResponse
---@field embed_many fun(self: AitherRuntime, inputs: string[]): AitherEmbeddingResponse[]
---@field embed_async fun(self: AitherRuntime, input: string, transport: AitherTransport): AitherEmbeddingResponse
---@field embed_many_async fun(self: AitherRuntime, inputs: string[], transport: AitherTransport): AitherEmbeddingResponse[]
---@field index_documents fun(self: AitherRuntime, documents: AitherDocument[]): integer
---@field index_documents_async fun(self: AitherRuntime, documents: AitherDocument[], transport: AitherTransport): integer
---@field delete_documents fun(self: AitherRuntime, document_ids: string[]): integer
---@field retrieve fun(self: AitherRuntime, query: string, options: AitherVectorStoreSearchOptions): AitherVectorSearchResult[]
---@field retrieve_async fun(self: AitherRuntime, query: string, options: AitherVectorStoreSearchOptions, transport: AitherTransport): AitherVectorSearchResult[]
---@field chat fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherChatResponse
---@field chat_stream fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherChatStream
---@field use_hook fun(self: AitherRuntime, point: string, callback: function): AitherRuntime
---@field hook_errors fun(self: AitherRuntime): table[]
---@field use_event fun(self: AitherRuntime, callback: function): AitherRuntime
---@field poll_events fun(self: AitherRuntime): table, integer
---@field event_count fun(self: AitherRuntime): integer
---@field register_stream_cancel_token fun(self: AitherRuntime, token_id: integer, token: userdata)
---@field unregister_stream_cancel_token fun(self: AitherRuntime, token_id: integer)
---@field load_extension fun(self: AitherRuntime, manifest_path: string, config: table?): table
---@field load_extensions fun(self: AitherRuntime, options: table): table[]
---@field invoke_extension fun(self: AitherRuntime, name: string, method: string, arguments: table?): any
---@field extension_capabilities fun(self: AitherRuntime): table
---@field invoke_extension_capability fun(self: AitherRuntime, capability: string, name: string, operation: string, arguments: table?): any
---@field create_aitheron fun(self: AitherRuntime, config: AitheronConfig): integer
---@field create_aitherons_batch fun(self: AitherRuntime, configs: AitheronConfig[]): AitheronBatchResult[]
---@field aitheron_chat fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse
---@field aitheron_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field clear_aitheron_history fun(self: AitherRuntime, id: integer)
---@field delete_aitheron_session fun(self: AitherRuntime, session_id: string)
---@field destroy_aitheron fun(self: AitherRuntime, id: integer)
---@field aitheron_context_usage fun(self: AitherRuntime, id: integer): table
---@field chat_streams AitherChatStreams
---@field scheduler AitherScheduler?
---@field worker_pool AitherNativeWorkerPool?
---@field async_tasks table<integer, table>
---@field async_agent_tasks table<integer, integer>
---@field native_tasks table<integer, table>
---@field submit_aitheron_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): integer?, string?
---@field submit_execution fun(self: AitherRuntime, request: table, provider: string, deadline_ms: integer, aitheron_id: integer?): integer?, string?
---@field poll_executions fun(self: AitherRuntime): AitherExecutionEvents
---@field concurrency_diagnostics fun(self: AitherRuntime): AitherWorkerPoolStats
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
    STOPPED = "STOPPED"
}

local PROVIDER_CAPABILITIES = {
    chat = "chat_provider",
    embedding = "embedding_provider",
    vector_store = "vector_store",
    session_store = "session_store"
}
local PROVIDER_CAPABILITY_ORDER = {
    "chat",
    "embedding",
    "vector_store",
    "session_store"
}

local function close_storage_provider(provider, closed_providers)
    if type(provider) ~= "table"
        or type(provider.close) ~= "function"
        or closed_providers[provider] then
        return nil
    end
    closed_providers[provider] = true
    local ok, result, close_error = pcall(provider.close, provider)
    if not ok then
        return tostring(result)
    end
    if result == false then
        return tostring(close_error or "provider close returned false")
    end
    return nil
end

local function ensure_aitheron_has_no_execution(self, id, level)
    if (self.scheduler and self.scheduler:has_aitheron_task(id))
        or (self.async_agent_tasks and self.async_agent_tasks[id] ~= nil) then
        error("Aitheron has an active scheduled execution", level or 3)
    end
end

local function require_aitherons(self, level)
    if not self.aitherons then
        error("Aitheron management is not enabled; configure aitherons_enabled = true", level or 3)
    end
    return self.aitherons
end

local function register_builtin_providers(registries)
    for name, capabilities in pairs(ProviderCatalog) do
        for capability, module_path in pairs(capabilities) do
            local registered_module = module_path
            registries[capability]:register(name, {
                new = function(options)
                    return require(registered_module).new(options)
                end
            })
        end
    end
end

local function provider_configuration(self, capability)
    local configured = self.config.provider_configs[capability]
    if configured ~= nil then
        return configured
    end
    if capability ~= "chat" or type(self.config.chat_provider) ~= "string" then
        return nil
    end

    local config = {}
    for key, value in pairs(self.config.chat or {}) do
        config[key] = value
    end
    config.provider = self.config.chat_provider
    return config
end

local function resolve_provider(self, capability, defer_unknown)
    local spec = self.provider_specs[capability]
    if not spec then
        return true
    end

    local registry = self.provider_registries[capability]
    if not spec.module and not registry:has(spec.name) then
        if defer_unknown then
            if capability == "chat" then
                self.config.chat_provider = spec.name
            end
            return false
        end
        error("Unsupported " .. capability .. " provider: " .. spec.name, 2)
    end

    local entry = spec.module or registry:get(spec.name)
    local field = PROVIDER_CAPABILITIES[capability]
    local provider = ProviderFactory.instantiate(spec, entry, capability)
    self.config[field] = provider
    local config_valid, config_error = Config.validate(self.config)
    if not config_valid then
        self.config[field] = nil
        close_storage_provider(provider, {})
        error("Invalid Aither Configuration: " .. config_error, 2)
    end
    self.provider_specs[capability] = nil
    return true
end

local function validate_chat_provider(self)
    if type(self.config.chat_provider) == "table"
        and self.config.chat_provider.supports_tools == false
        and self.config.tools
        and self.config.tools.allow
        and #self.config.tools.allow > 0 then
        error(
            "Invalid Aither Configuration: chat_provider does not support enabled tools",
            2
        )
    end
end

local function initialize_aitherons(self)
    if self.config.aitherons_enabled and self.aitherons == nil then
        self.aitherons = Agents.new(
            self.config.max_resident_aitherons or 1,
            self.config.chat_provider,
            self.config.timeout,
            self.config.total_timeout,
            self.config.max_aitheron_history_turns,
            self.config.session_store,
            self,
            self.tool_registry,
            function(name)
                return self.provider_registries.chat:has(name)
            end
        )
    end
end

local function register_host_tools(self)
    local configured = self.config.tools and self.config.tools.host or {}
    local allowed_names = self.config.tools and self.config.tools.allow or {}
    local allowed_by_name = {}
    for _, name in ipairs(allowed_names) do
        allowed_by_name[name] = true
    end

    for _, descriptor in ipairs(configured) do
        self.tool_registry:register(descriptor.name, {
            name = descriptor.name,
            description = descriptor.description,
            input_schema = descriptor.input_schema,
            timeout = descriptor.timeout_ms or 30000,
            permissions = {},
            allowed = allowed_by_name[descriptor.name] == true,
            host = true
        })
    end
end

---@param token_id integer
---@param token userdata
function Runtime:register_stream_cancel_token(token_id, token)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to register a stream cancellation token", 2)
    end
    require("aither.transport.native").register_cancel_token(token_id, token)
end

---@param token_id integer
function Runtime:unregister_stream_cancel_token(token_id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to unregister a stream cancellation token", 2)
    end
    require("aither.transport.native").unregister_cancel_token(token_id)
end

---@class AitherExecutionEvents
---@field requests table[]
---@field cancellations table[]
---@field completions table[]
---@field stream_events AitherRuntimeStreamEvent[]

---@class AitherRuntimeStreamEvent
---@field id integer
---@field aitheron_id integer
---@field event AitherChatStreamEvent?
---@field type "failed"|"cancelled"|"timed_out"?
---@field error string?

---@param config AitherConfig
---@return AitherRuntime
function Runtime.new(config)
    local self = setmetatable({}, Runtime)
    self.config = Config.new(config)
    self.state = RuntimeState.CREATED
    self.provider_registries = {}
    for _, capability in ipairs(PROVIDER_CAPABILITY_ORDER) do
        self.provider_registries[capability] = Registry.new(capability .. " provider")
    end
    self.tool_registry = Registry.new("tool")
    register_host_tools(self)
    self.hooks = {
        before_provider = {},
        after_provider = {},
        before_tool = {},
        after_tool = {}
    }
    self.hook_error_records = {}
    self.events = Events.EventDrain.new(self.config.events)
    self.aitherons = nil
    register_builtin_providers(self.provider_registries)
    self.provider_specs = {}
    for _, capability in ipairs(PROVIDER_CAPABILITY_ORDER) do
        local provider_config = provider_configuration(self, capability)
        if provider_config then
            self.provider_specs[capability] =
                ProviderFactory.prepare(provider_config, capability)
        end
    end
    self.config.provider_configs = {}
    local chat_provider_resolved = true
    for _, capability in ipairs(PROVIDER_CAPABILITY_ORDER) do
        local resolved = resolve_provider(self, capability, true)
        if capability == "chat" then
            chat_provider_resolved = resolved
        end
    end
    if chat_provider_resolved then
        validate_chat_provider(self)
        initialize_aitherons(self)
    end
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
        self.async_tools = AsyncTools.new(self)
    end
    return self
end

---@return AitherRuntimeState state Current runtime state.
function Runtime:status()
    return self.state
end

---@return AitherRuntime
function Runtime:prepare()
    if self.state ~= RuntimeState.CREATED then
        error("Runtime can only be prepared from CREATED state", 2)
    end
    for _, capability in ipairs(PROVIDER_CAPABILITY_ORDER) do
        resolve_provider(self, capability, false)
    end
    validate_chat_provider(self)
    initialize_aitherons(self)
    return self
end

function Runtime:retry_persistence(options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to retry persistence", 2)
    end
    if options ~= nil and type(options) ~= "table" then
        error("Persistence retry options must be a table", 2)
    end
    if options and options.force ~= nil and type(options.force) ~= "boolean" then
        error("Persistence retry force must be a boolean", 2)
    end

    local result = {}
    for _, capability in ipairs({ "vector_store", "session_store" }) do
        local store = self.config[capability]
        if store and type(store.retry_pending) == "function" then
            result[capability] = store:retry_pending(options)
        end
    end
    return result
end

function Runtime:persistence_status()
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to inspect persistence status", 2)
    end

    local result = {}
    for _, capability in ipairs({ "vector_store", "session_store" }) do
        local store = self.config[capability]
        if store and type(store.status) == "function" then
            result[capability] = store:status()
        end
    end
    return result
end

---@return AitherRuntime
function Runtime:start()
    if self.state ~= RuntimeState.CREATED then
        error("Runtime can only be started from CREATED state", 2)
    end

    self:prepare()
    for _, registry in pairs(self.provider_registries) do
        registry:freeze()
    end
    self.tool_registry:freeze()
    self.state = RuntimeState.RUNNING
    self:retry_persistence()
    return self
end

---@param request table
---@param provider string
---@param deadline_ms integer Absolute monotonic deadline in milliseconds.
---@param aitheron_id integer?
---@return integer? execution_id
---@return string? error_code
function Runtime:submit_execution(request, provider, deadline_ms, aitheron_id)
    return Executions.submit(self, request, provider, deadline_ms, aitheron_id)
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return integer? execution_id
---@return string? error_code
function Runtime:submit_aitheron_chat_stream(id, message, options)
    return Executions.submit_aitheron_chat_stream(self, id, message, options)
end

---@return table events
function Runtime:poll_executions()
    return Executions.poll(self)
end

---@return AitherWorkerPoolStats
function Runtime:concurrency_diagnostics()
    return Executions.concurrency_diagnostics(self)
end

function Runtime:register_provider(name, entry, capability)
    if self.state ~= RuntimeState.CREATED then
        error("registry_frozen: provider registry is frozen", 2)
    end
    capability = capability or "chat"
    local registry = self.provider_registries[capability]
    if not registry then
        error("Unsupported provider capability: " .. tostring(capability), 2)
    end
    return registry:register(name, entry)
end

function Runtime:list_providers(capability)
    capability = capability or "chat"
    local registry = self.provider_registries[capability]
    if not registry then
        error("Unsupported provider capability: " .. tostring(capability), 2)
    end
    return registry:list()
end

function Runtime:use_hook(point, callback)
    if self.state ~= RuntimeState.CREATED then
        error("registry_frozen: hooks are frozen", 2)
    end
    if type(point) ~= "string" or self.hooks[point] == nil then
        error("Invalid hook point: " .. tostring(point), 2)
    end
    if type(callback) ~= "function" then
        error("Hook callback must be a function", 2)
    end
    self.hooks[point][#self.hooks[point] + 1] = callback
    return self
end

function Runtime:hook_errors()
    return Hooks.errors(self)
end

--- Register a callback for lifecycle and operation events.
-- Callbacks are frozen after start (like hooks).
---@param callback function
---@return AitherRuntime
function Runtime:use_event(callback)
    if self.state ~= RuntimeState.CREATED then
        error("registry_frozen: event callbacks are frozen", 2)
    end
    if type(callback) ~= "function" then
        error("Event callback must be a function", 2)
    end
    self.events:use_event(callback)
    return self
end

--- Drain pending lifecycle and operation events since the last call.
---@return table events, integer dropped number of events dropped due to buffer overflow
function Runtime:poll_events()
    return self.events:poll()
end

--- Return the number of buffered events.
---@return integer
function Runtime:event_count()
    return self.events:size()
end

function Runtime:register_tool(tool)
    if self.state ~= RuntimeState.CREATED then
        error("registry_frozen: tool registry is frozen", 2)
    end
    if type(tool) ~= "table" then
        error("registry_invalid_entry: tool must be a table", 2)
    end
    if type(tool.name) ~= "string" then
        error("registry_invalid_entry: tool name must be a string", 2)
    end
    if type(tool.handler) ~= "function" then
        error("registry_invalid_entry: tool '" .. tool.name .. "' requires a handler function", 2)
    end
    if type(tool.input_schema) ~= "table"
        or tool.input_schema.type ~= "object" then
        error("registry_invalid_entry: tool '" .. tool.name .. "' input_schema must have type = 'object'", 2)
    end
    local schema_valid, schema_error = Schema.validate(tool.input_schema)
    if not schema_valid then
        error(
            "registry_invalid_entry: tool '" .. tool.name .. "' input_schema: "
                .. schema_error,
            2
        )
    end
    if tool.timeout ~= nil
        and not Validation.is_finite_positive_number(tool.timeout) then
        error("registry_invalid_entry: tool '" .. tool.name .. "' timeout must be positive", 2)
    end
    if tool.timeout == nil then
        tool.timeout = 30000
    end
    if tool.permissions ~= nil then
        if type(tool.permissions) ~= "table" then
            error("registry_invalid_entry: tool '" .. tool.name .. "' permissions must be a list", 2)
        end
        for index, permission in ipairs(tool.permissions) do
            if not Validation.is_non_empty_string(permission) then
                error("registry_invalid_entry: tool '" .. tool.name .. "' permissions[" .. tostring(index) .. "] must be a non-empty string", 2)
            end
        end
        if rawlen(tool.permissions) ~= #tool.permissions then
            error("registry_invalid_entry: tool '" .. tool.name .. "' permissions must be a dense array", 2)
        end
    else
        tool.permissions = {}
    end
    local allowed = self.config.tools and self.config.tools.allow
    if type(allowed) == "table" then
        tool.allowed = false
        for _, name in ipairs(allowed) do
            if name == tool.name then
                tool.allowed = true
                break
            end
        end
    else
        tool.allowed = false
    end
    return self.tool_registry:register(tool.name, tool)
end

function Runtime:list_tools()
    local names = self.tool_registry:list()
    local allowed = {}
    for _, name in ipairs(names) do
        local tool = self.tool_registry:get(name)
        if tool.allowed then
            allowed[#allowed + 1] = name
        end
    end
    return allowed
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

---@param request table { name, arguments?, timeout_ms? }
---@return integer execution_id
---@return string? error_code
function Runtime:submit_async_tool(request)
    if not self.async_tools then
        error("Async tools are not available; configure concurrency", 2)
    end
    return self.async_tools:submit_tool(request)
end

---@param request table { capability, operation, arguments?, timeout_ms? }
---@return integer execution_id
---@return string? error_code
function Runtime:submit_async_storage(request)
    if not self.async_tools then
        error("Async storage is not available; configure concurrency", 2)
    end
    return self.async_tools:submit_storage(request)
end

---@param id integer
---@return boolean cancelled
---@return string? error_code
function Runtime:cancel_async_tool(id)
    if not self.async_tools then
        error("Async tools are not available; configure concurrency", 2)
    end
    return self.async_tools:cancel(id)
end

---@param id integer
---@param result any?
---@param failure any?
---@return boolean ok
---@return string? error_code
function Runtime:complete_async_tool(id, result, failure)
    if not self.async_tools then
        error("Async tools are not available; configure concurrency", 2)
    end
    return self.async_tools:complete(id, result, failure)
end

---@return table events
function Runtime:poll_async_tools()
    if not self.async_tools then
        return { completions = {}, cancellations = {} }
    end
    return self.async_tools:poll()
end

--- Drain scheduler events so the Runtime can be stopped cleanly.
---@return nil
function Runtime:drain_async_events()
    if self.scheduler then
        self.scheduler:poll()
        self.scheduler:poll()
    end
    if self.async_tools then
        self.async_tools:poll()
    end
end

--- Cancel every queued and in-flight execution tracked by the scheduler and
--- async tools, then drain terminal events. Used by stop() in cancel mode and
--- as a fallback when the drain deadline expires.
---@return nil
function Runtime:cancel_all_executions()
    if not self.scheduler then
        return
    end
    -- Cancel every scheduler task. Agent-stream tasks (aitheron_id ~= nil)
    -- are completed directly by cancel_task; direct executions (no aitheron_id)
    -- move to CANCELLING and are completed by the next poll_executions via
    -- acknowledge_cancel. Executions.cancel also closes the async tool stream
    -- and cancels the worker transport for async agent streams.
    for _, id in ipairs(self.scheduler:task_ids()) do
        Executions.cancel(self, id)
    end
    self:poll_executions()
    -- Acknowledge any remaining CANCELLING direct executions so they reach a
    -- terminal state.
    -- acknowledge_cancel ignores executions that are not CANCELLING.
    for _, id in ipairs(self.scheduler:task_ids()) do
        self.scheduler:acknowledge_cancel(id)
    end
end

--- Stop the Runtime with a bounded drain/cancel contract.
---
--- Modes:
---   * "drain" (default): let in-flight executions run to completion, reject
---     new submissions, cancel queued executions. Stops once the scheduler is
---     idle or the deadline expires.
---   * "cancel": cancel every queued and in-flight execution immediately, then
---     stop.
---
--- In both modes every accepted execution receives exactly one terminal result
--- (SUCCEEDED, FAILED, TIMED_OUT, or CANCELLED). Cleanup (chat streams,
--- extensions, storage providers, worker pool) is idempotent: stopping an
--- already-stopped Runtime is a no-op.
---
---@param options table? { mode="drain"|"cancel"? , timeout=number? } timeout in
---   seconds; when the deadline expires the Runtime stops anyway, cancelling any
---   remaining in-flight work.
---@return nil
function Runtime:stop(options)
    options = options or {}
    if type(options) ~= "table" then
        error("stop options must be a table", 2)
    end
    local mode = options.mode or "drain"
    if mode ~= "drain" and mode ~= "cancel" then
        error("stop mode must be 'drain' or 'cancel'", 2)
    end
    local deadline_ms = nil
    if options.timeout ~= nil then
        if not Validation.is_finite_positive_number(options.timeout) then
            error("stop timeout must be a finite positive number", 2)
        end
        -- Without concurrency there is no scheduled work to bound.
        if self.scheduler then
            deadline_ms = self.scheduler.clock()
                + math.ceil(options.timeout * 1000)
        end
    end

    if self.state == RuntimeState.STOPPED then
        -- Idempotent: already stopped.
        return
    end
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime can only be stopped from RUNNING state", 2)
    end

    if mode == "cancel" then
        self:cancel_all_executions()
    end

    -- Drain: poll until no active executions remain or the deadline expires.
    -- Bounded to a fixed number of polls so a stuck execution cannot block
    -- shutdown forever; after the deadline expires remaining work is cancelled.
    if self.scheduler then
        local polls = 0
        while true do
            if deadline_ms and self.scheduler.clock() >= deadline_ms then
                break
            end
            if self.scheduler:is_idle() then
                break
            end
            polls = polls + 1
            if polls > 1000 then
                break
            end
            self:poll_executions()
        end
    end

    -- Cancel anything still in flight (cancel mode, or drain past deadline, or
    -- any work that did not complete during the bounded drain loop).
    if mode == "cancel" or (deadline_ms and self.scheduler.clock() >= deadline_ms) or
       (self.scheduler and not self.scheduler:is_idle()) then
        self:cancel_all_executions()
    end

    -- Final drain poll to deliver terminal completion events.
    if self.scheduler then
        self:poll_executions()
    end

    local stream_error = self.chat_streams:close_all()
    local extension_error = self.extensions:shutdown_all()
    local closed_providers = {}
    local vector_store_error = close_storage_provider(
        self.config.vector_store,
        closed_providers
    )
    local session_store_error = close_storage_provider(
        self.config.session_store,
        closed_providers
    )
    local aitheron_error
    if self.aitherons then
        aitheron_error = self.aitherons:destroy_all()
    end
    Executions.close_worker_pool(self)
    self.state = RuntimeState.STOPPED
    local errors = {}
    if stream_error then
        errors[#errors + 1] = stream_error
    end
    if extension_error then
        errors[#errors + 1] = extension_error
    end
    if vector_store_error then
        errors[#errors + 1] = "VectorStore close failed: " .. vector_store_error
    end
    if session_store_error then
        errors[#errors + 1] = "SessionStore close failed: " .. session_store_error
    end
    if aitheron_error then
        errors[#errors + 1] = aitheron_error
    end
    if #errors > 0 then
        error(table.concat(errors, "; "), 2)
    end
end

function Runtime:dispose_unstarted()
    if self.state ~= RuntimeState.CREATED then
        error("Runtime can only be disposed before start", 2)
    end
    local extension_error = self.extensions:shutdown_all()
    local closed_providers = {}
    local vector_store_error = close_storage_provider(
        self.config.vector_store,
        closed_providers
    )
    local session_store_error = close_storage_provider(
        self.config.session_store,
        closed_providers
    )
    self.state = RuntimeState.STOPPED

    local errors = {}
    if extension_error then
        errors[#errors + 1] = extension_error
    end
    if vector_store_error then
        errors[#errors + 1] = "Vector store close failed: " .. vector_store_error
    end
    if session_store_error then
        errors[#errors + 1] = "Session store close failed: " .. session_store_error
    end
    if #errors > 0 then
        error(table.concat(errors, "\n"), 2)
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

---@param inputs string[]
---@return AitherEmbeddingResponse[]
function Runtime:embed_many(inputs)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    return Embeddings.generate_many(self.config, inputs)
end

---@param input string
---@param transport AitherTransport
---@return AitherEmbeddingResponse
function Runtime:embed_async(input, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    return Embeddings.generate_async(self.config, input, transport)
end

---@param inputs string[]
---@param transport AitherTransport
---@return AitherEmbeddingResponse[]
function Runtime:embed_many_async(inputs, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    return Embeddings.generate_many_async(self.config, inputs, transport)
end

---@param documents AitherDocument[]
---@return integer
function Runtime:index_documents(documents)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to index documents", 2)
    end

    return Retrieval.index_documents(self.config, documents)
end

---@param documents AitherDocument[]
---@param transport AitherTransport
---@return integer
function Runtime:index_documents_async(documents, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to index documents", 2)
    end

    return Retrieval.index_documents_async(self.config, documents, transport)
end

---@param document_ids string[]
---@return integer
function Runtime:delete_documents(document_ids)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to delete documents", 2)
    end

    return Retrieval.delete_documents(self.config, document_ids)
end

---@param query string
---@param options AitherVectorStoreSearchOptions
---@return AitherVectorSearchResult[]
function Runtime:retrieve(query, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to retrieve documents", 2)
    end

    return Retrieval.retrieve(self.config, query, options)
end

---@param query string
---@param options AitherVectorStoreSearchOptions
---@param transport AitherTransport
---@return AitherVectorSearchResult[]
function Runtime:retrieve_async(query, options, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to retrieve documents", 2)
    end

    return Retrieval.retrieve_async(self.config, query, options, transport)
end

---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatResponse
function Runtime:chat(messages, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to send chat messages", 2)
    end

    return ToolLoop.complete(self, messages, options)
end

function Runtime:tool_events()
    return ToolLoop.events(self)
end

---@param messages AitherChatMessage[]
---@param options table?
---@return integer stream_id
function Runtime:open_chat_stream(messages, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to open a chat stream", 2)
    end
    return self.chat_streams:add(
        ToolLoop.open_stream(self, messages, options)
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
function Runtime:open_aitheron_chat_stream(id, message, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to open an Aitheron chat stream", 2)
    end
    local aitherons = require_aitherons(self, 2)
    ensure_aitheron_has_no_execution(self, id)
    return self.chat_streams:add(
        aitherons:chat_stream(id, message, options),
        id
    )
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatStream
function Runtime:aitheron_chat_stream(id, message, options)
    return self.chat_streams:reader(
        self:open_aitheron_chat_stream(id, message, options)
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

---@param stream_id integer
---@param call_id string
---@param result table Host result envelope: { ok = true, result = value } or { ok = false, error = { code, message } }.
---@return boolean
function Runtime:submit_tool_result(stream_id, call_id, result)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to submit a host tool result", 2)
    end
    return self.chat_streams:submit_tool_result(stream_id, call_id, result)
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
    if self.state ~= RuntimeState.CREATED and self.state ~= RuntimeState.RUNNING then
        error("Runtime must be CREATED or RUNNING to load an extension", 2)
    end
    return self.extensions:load(manifest_path, config)
end

---@param options table
---@return table[]
function Runtime:load_extensions(options)
    if self.state ~= RuntimeState.CREATED and self.state ~= RuntimeState.RUNNING then
        error("Runtime must be CREATED or RUNNING to load extensions", 2)
    end
    return self.extensions:load_all(options)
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

function Runtime:extension_capabilities()
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to inspect extension capabilities", 2)
    end
    return self.extensions:capabilities()
end

function Runtime:invoke_extension_capability(
    capability,
    name,
    operation,
    arguments
)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to invoke an extension capability", 2)
    end
    return self.extensions:invoke_capability(
        capability,
        name,
        operation,
        arguments
    )
end

---@param config AitheronConfig
---@return integer aitheron_id
function Runtime:create_aitheron(config)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create an Aitheron", 2)
    end
    return require_aitherons(self, 2):create(config)
end

---@param configs AitheronConfig[]
---@return AitheronBatchResult[]
function Runtime:create_aitherons_batch(configs)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create Aitherons", 2)
    end
    return require_aitherons(self, 2):create_batch(configs)
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatResponse
function Runtime:aitheron_chat(id, message, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to chat with an Aitheron", 2)
    end
    local aitherons = require_aitherons(self, 2)
    ensure_aitheron_has_no_execution(self, id)
    return aitherons:chat(id, message, options)
end

---@param id integer
function Runtime:clear_aitheron_history(id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to clear Aitheron history", 2)
    end
    local aitherons = require_aitherons(self, 2)
    ensure_aitheron_has_no_execution(self, id)
    aitherons:clear_history(id)
end

---@param session_id string
function Runtime:delete_aitheron_session(session_id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to delete an Aitheron session", 2)
    end
    require_aitherons(self, 2):delete_session(session_id)
end

---@param id integer
function Runtime:destroy_aitheron(id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to destroy an Aitheron", 2)
    end
    local aitherons = require_aitherons(self, 2)
    ensure_aitheron_has_no_execution(self, id)
    local stream_error = self.chat_streams:close_owner(id)
    local destroy_ok, destroy_error = pcall(function()
        aitherons:destroy(id)
    end)
    if not destroy_ok then
        error(destroy_error, 2)
    end
    if stream_error then
        error(stream_error, 2)
    end
end

---@param id integer
---@return table context_usage { context_budget, context_usage, context_usage_history }
function Runtime:aitheron_context_usage(id)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to read Aitheron context usage", 2)
    end
    local aitherons = require_aitherons(self, 2)
    return aitherons:context_usage(id)
end

return Runtime
