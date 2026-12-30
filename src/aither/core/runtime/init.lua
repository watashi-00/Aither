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
local ProviderFactory = require("aither.providers.factory")
local ToolLoop = require("aither.core.chat.tool_loop")
local Hooks = require("aither.core.chat.hooks")
local Validation = require("aither.utils.validation")
local Array = require("aither.utils.array")
local AsyncTools = require("aither.core.runtime.async_tools")
local Events = require("aither.core.events")
local Observability = require("aither.core.observability")
local Providers = require("aither.core.runtime.providers")
local Tools = require("aither.core.runtime.tools")
local TokenCounter = require("aither.core.agents.token_counter")

---@class AitherRuntime
---@field config AitherConfig
---@field state AitherRuntimeState
---@field aitherons AitheronManager?
---@field extensions AitherExtensionManager
---@field tool_call_events table[]? Bounded Runtime-wide tool event log, oldest first.
---@field transport_monotonic_ms (fun(): integer)? Clock override for deterministic tests.
---@field status fun(self: AitherRuntime): AitherRuntimeState
---@field retry_persistence fun(self: AitherRuntime, options?: table): table
---@field persistence_status fun(self: AitherRuntime): table
---@field start fun(self: AitherRuntime): AitherRuntime
---@field stop fun(self: AitherRuntime)
---@field embed fun(self: AitherRuntime, input: string, options?: table): AitherEmbeddingResponse
---@field embed_many fun(self: AitherRuntime, inputs: string[], options?: table): AitherEmbeddingResponse[]
---@field embed_async fun(self: AitherRuntime, input: string, transport: AitherTransport): AitherEmbeddingResponse
---@field embed_many_async fun(self: AitherRuntime, inputs: string[], transport: AitherTransport): AitherEmbeddingResponse[]
---@field index_documents fun(self: AitherRuntime, documents: AitherDocument[], options?: AitherIndexOptions): integer
---@field index_documents_async fun(self: AitherRuntime, documents: AitherDocument[], transport: AitherTransport, options?: AitherIndexOptions): integer
---@field delete_documents fun(self: AitherRuntime, document_ids: string[], options?: table): integer
---@field delete_documents_async fun(self: AitherRuntime, document_ids: string[], transport: AitherTransport): integer
---@field prune_tombstones fun(self: AitherRuntime, options?: AitherPruneTombstonesOptions): AitherPruneTombstonesResult
---@field prune_tombstones_async fun(self: AitherRuntime, options: AitherPruneTombstonesOptions?, transport: AitherTransport): AitherPruneTombstonesResult
---@field retrieve fun(self: AitherRuntime, query: string, options: AitherVectorStoreSearchOptions): AitherVectorSearchResult[]
---@field retrieve_async fun(self: AitherRuntime, query: string, options: AitherVectorStoreSearchOptions, transport: AitherTransport): AitherVectorSearchResult[]
---@field embedding_index_status fun(self: AitherRuntime, options?: AitherEmbeddingMigrationOptions): AitherEmbeddingIndexStatus
---@field embedding_index_status_async fun(self: AitherRuntime, options: AitherEmbeddingMigrationOptions?, transport: AitherTransport): AitherEmbeddingIndexStatus
---@field reindex_embeddings fun(self: AitherRuntime, options?: AitherReindexEmbeddingsOptions): AitherReindexEmbeddingsResult
---@field reindex_embeddings_async fun(self: AitherRuntime, options: AitherReindexEmbeddingsOptions?, transport: AitherTransport): AitherReindexEmbeddingsResult
---@field chat fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherChatResponse
---@field run_agent fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherAgentRunResult
---@field agent_stream fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherChatStream
---@field aitheron_run_agent fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherAgentRunResult
---@field aitheron_agent_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field chat_stream fun(self: AitherRuntime, messages: AitherChatMessage[], options: table?): AitherChatStream
---@field use_hook fun(self: AitherRuntime, point: string, callback: function): AitherRuntime
---@field hook_errors fun(self: AitherRuntime): table[]
---@field use_event fun(self: AitherRuntime, callback: function): AitherRuntime
---@field poll_events fun(self: AitherRuntime): table, integer
---@field poll_observability_events fun(self: AitherRuntime): table
---@field usage_snapshot fun(self: AitherRuntime): table
---@field event_count fun(self: AitherRuntime): integer
---@field register_stream_cancel_token fun(self: AitherRuntime, token_id: integer, token: userdata)
---@field unregister_stream_cancel_token fun(self: AitherRuntime, token_id: integer)
---@field load_extension fun(self: AitherRuntime, manifest_path: string, config: table?): table
---@field read_extension_declaration fun(self: AitherRuntime, manifest_path: string): table
---@field load_extensions fun(self: AitherRuntime, options: table): table[]
---@field invoke_extension fun(self: AitherRuntime, name: string, method: string, arguments: table?): any
---@field invoke_declared_extension fun(self: AitherRuntime, name: string, method: string, arguments: table?): any
---@field invoke_undeclared_extension fun(self: AitherRuntime, name: string, method: string, arguments: table?): any
---@field extension_capabilities fun(self: AitherRuntime): table
---@field invoke_extension_capability fun(self: AitherRuntime, capability: string, name: string, operation: string, arguments: table?): any
---@field invoke_undeclared_extension_capability fun(self: AitherRuntime, capability: string, name: string, operation: string, arguments: table?): any
---@field register_token_counter fun(self: AitherRuntime, name: string, counter: fun(text: string): number): table
---@field list_token_counters fun(self: AitherRuntime): string[]
---@field create_aitheron fun(self: AitherRuntime, config: AitheronConfig): integer
---@field create_aitherons_batch fun(self: AitherRuntime, configs: AitheronConfig[]): AitheronBatchResult[]
---@field aitheron_chat fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse
---@field aitheron_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field clear_aitheron_history fun(self: AitherRuntime, id: integer)
---@field delete_aitheron_session fun(self: AitherRuntime, session_id: string)
---@field destroy_aitheron fun(self: AitherRuntime, id: integer)
---@field aitheron_context_usage fun(self: AitherRuntime, id: integer): table
---@field aitheron_remember fun(self: AitherRuntime, id: integer, text: string, options?: table): string
---@field chat_streams AitherChatStreams
---@field scheduler AitherScheduler?
---@field worker_pool AitherNativeWorkerPool?
---@field async_tasks table<integer, table>
---@field async_agent_tasks table<integer, integer>
---@field native_tasks table<integer, table>
---@field submit_aitheron_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): integer?, string?
---@field submit_execution fun(self: AitherRuntime, request: table, provider: string, deadline_ms: integer, aitheron_id: integer?): integer?, string?
---@field poll_executions fun(self: AitherRuntime): AitherExecutionEvents
---@field wait_executions fun(self: AitherRuntime, timeout_ms: integer?): AitherExecutionEvents
---@field wait_executions_for_host fun(self: AitherRuntime, timeout_ms: integer?): table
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
            self.named_chat_providers,
            function(name)
                return self.provider_registries.chat:has(name)
            end,
            self.config.token_counter,
            function(spec)
                return TokenCounter.resolve(spec, function(name)
                    return self.token_counter_registry:find(name)
                end)
            end,
            self.config
        )
    end
end

-- Internal per-call tool allowlist used by the standalone service:
-- _aither_allowed_tools is a set of registered tool names this call
-- may offer the provider. It is stripped before provider options are
-- built, so it never reaches a provider or a client. Absent means the
-- historical behavior: every operator-allowlisted tool is offered.
local function extract_allowed_tools(options)
    if type(options) ~= "table"
        or options._aither_allowed_tools == nil then
        return options, nil
    end
    local allowed = options._aither_allowed_tools
    if type(allowed) ~= "table" then
        error("_aither_allowed_tools must be a set of tool names", 3)
    end
    for name, enabled in pairs(allowed) do
        if type(name) ~= "string" or enabled ~= true then
            error("_aither_allowed_tools must map tool names to true", 3)
        end
    end
    local copy = {}
    for key, value in pairs(options) do
        if key ~= "_aither_allowed_tools" then
            copy[key] = value
        end
    end
    return copy, allowed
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
    for _, capability in ipairs(Providers.CAPABILITY_ORDER) do
        self.provider_registries[capability] = Registry.new(capability .. " provider")
    end
    self.tool_registry = Registry.new("tool")
    self.token_counter_registry = Registry.new("token counter")
    Tools.register_host(self)
    self.hooks = {
        before_provider = {},
        after_provider = {},
        before_tool = {},
        after_tool = {}
    }
    self.hook_error_records = {}
    local observability_config = self.config.observability or {}
    self.events = Events.EventDrain.new({
        max_events = observability_config.max_events
    })
    self.observability = Observability.new(
        observability_config,
        self.events,
        function()
            if self.transport_monotonic_ms then
                return self.transport_monotonic_ms()
            end
            if self.scheduler then
                return self.scheduler.clock()
            end
            local ok, transport = pcall(require, "aither.transport.native")
            if ok and type(transport.monotonic_ms) == "function" then
                return transport.monotonic_ms()
            end
            return math.floor(os.clock() * 1000)
        end
    )
    -- Internal handle so retrieval and embedding operations, which only
    -- receive the Runtime config, emit into the same tracker.
    self.config._observability = self.observability
    self.aitherons = nil
    Providers.register_builtins(self.provider_registries)
    self.provider_specs = {}
    for _, capability in ipairs(Providers.CAPABILITY_ORDER) do
        local provider_config = Providers.configuration(self, capability)
        if provider_config then
            self.provider_specs[capability] =
                ProviderFactory.prepare(provider_config, capability)
        end
    end
    self.config.provider_configs = {}
    self.named_chat_provider_specs, self.named_chat_providers =
        Providers.prepare_named_chat(self)
    -- The resolved instances replace the declarations in the config, so
    -- config.chat_providers always reflects what an Aitheron can select.
    -- The table identity is stable: deferred resolution fills it in place
    -- and the Aitheron manager holds the same reference.
    self.config.chat_providers = self.named_chat_providers
    local chat_provider_resolved = true
    for _, capability in ipairs(Providers.CAPABILITY_ORDER) do
        local resolved = Providers.resolve(self, capability, true)
        if capability == "chat" then
            chat_provider_resolved = resolved
        end
    end
    Providers.resolve_named_chat(self, true)
    if chat_provider_resolved then
        Providers.validate_chat(self)
        initialize_aitherons(self)
    end
    self.chat_streams = ChatStreams.new()
    self.scheduler = nil
    self.worker_pool = nil
    self.async_tasks = {}
    self.async_agent_tasks = {}
    -- Accepted scheduled chat streams and whether their terminal stream
    -- event was already delivered, so a stream cancelled or expired
    -- while still queued still emits exactly one terminal event.
    self.async_stream_aitherons = {}
    self.async_stream_terminals_sent = {}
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
    -- Provider factories registered by extensions may require the
    -- extension's internal modules when they are resolved here, so
    -- the loaded extensions' search paths apply for this call only
    -- instead of staying on package.path after loading.
    return self.extensions:with_package_paths(function()
        for _, capability in ipairs(Providers.CAPABILITY_ORDER) do
            Providers.resolve(self, capability, false)
        end
        Providers.resolve_named_chat(self, false)
        Providers.validate_chat(self)
        initialize_aitherons(self)
        return self
    end)
end

--- Names of the declared named chat providers, sorted. An Aitheron
--- selects one of these through its provider field; without a name it
--- uses the Runtime-level chat provider.
---@return string[]
function Runtime:list_named_chat_providers()
    local names = {}
    local seen = {}
    for name in pairs(self.named_chat_providers or {}) do
        seen[name] = true
        names[#names + 1] = name
    end
    for name in pairs(self.named_chat_provider_specs or {}) do
        if not seen[name] then
            names[#names + 1] = name
        end
    end
    table.sort(names)
    return names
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
    if self.config.aitherons_enabled
        and type(self.config.token_counter) == "string"
        and not self.token_counter_registry:has(self.config.token_counter) then
        error(
            "Unknown token counter '" .. self.config.token_counter
                .. "'; register it with runtime:register_token_counter before start",
            2
        )
    end
    for _, registry in pairs(self.provider_registries) do
        registry:freeze()
    end
    self.tool_registry:freeze()
    self.token_counter_registry:freeze()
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

--- Blocking form of poll_executions: parks the owner thread until
--- execution events are available, the nearest execution deadline
--- approaches, or timeout_ms expires. Returns the same event table as
--- poll_executions, possibly empty on timeout. A nil timeout_ms waits
--- until the next event or deadline and returns immediately when no
--- execution is in flight. Hosts that cancel executions or deliver host
--- tool results from the owner thread should pass a bounded timeout_ms
--- so those calls are not delayed past it.
---@param timeout_ms integer?
---@return table events
function Runtime:wait_executions(timeout_ms)
    return Executions.wait(self, timeout_ms)
end

--- Host-projected form of wait_executions for SDK coordinators: parks
--- like wait_executions, consumes stream delta and terminal batches
--- inside the wait, and returns only projected completions plus generic
--- requests, cancellations and tool_call_requested events when present.
--- Direct Lua consumers should keep using wait_executions, whose full
--- event shape is unchanged.
---@param timeout_ms integer?
---@return table events
function Runtime:wait_executions_for_host(timeout_ms)
    return Executions.wait_for_host(self, timeout_ms)
end

--- Deliver a host tool result to a scheduled Aitheron chat stream that
--- emitted a tool_call_requested stream event through poll_executions.
---@param id integer Execution identifier from submit_aitheron_chat_stream.
---@param call_id string Host tool call identifier from the stream event.
---@param envelope table { ok = boolean, result = any?, error = table? }
---@return boolean accepted
function Runtime:submit_execution_tool_result(id, call_id, envelope)
    return Executions.submit_tool_result(self, id, call_id, envelope)
end

---@return AitherWorkerPoolStats
function Runtime:concurrency_diagnostics()
    return Executions.concurrency_diagnostics(self)
end

-- Registration snapshot for extension loading. An extension registers
-- providers, tools, token counters, hooks and event callbacks from
-- initialize; when loading then fails, the loader restores this
-- snapshot so no partial registration remains and the load can be
-- retried after the cause is fixed. Only the documented registration
-- surfaces are covered; arbitrary mutation of Runtime state by
-- trusted extension code is not transactional.
local function copy_entries(entries)
    local copy = {}
    for name, entry in pairs(entries) do
        copy[name] = entry
    end
    return copy
end

local function copy_array(values)
    local copy = {}
    for index, value in ipairs(values) do
        copy[index] = value
    end
    return copy
end

function Runtime:_snapshot_registrations()
    local providers = {}
    for capability, registry in pairs(self.provider_registries) do
        providers[capability] = {
            entries = copy_entries(registry.entries),
            frozen = registry.frozen
        }
    end
    local hooks = {}
    for point, callbacks in pairs(self.hooks) do
        hooks[point] = copy_array(callbacks)
    end
    return {
        providers = providers,
        tools = {
            entries = copy_entries(self.tool_registry.entries),
            frozen = self.tool_registry.frozen
        },
        token_counters = {
            entries = copy_entries(self.token_counter_registry.entries),
            frozen = self.token_counter_registry.frozen
        },
        hooks = hooks,
        event_callbacks = copy_array(self.events.callbacks)
    }
end

local function restore_registry(registry, snapshot)
    for name in pairs(registry.entries) do
        registry.entries[name] = nil
    end
    for name, entry in pairs(snapshot.entries) do
        registry.entries[name] = entry
    end
    registry.frozen = snapshot.frozen
end

local function restore_array(values, snapshot)
    for index = #values, 1, -1 do
        values[index] = nil
    end
    for index, value in ipairs(snapshot) do
        values[index] = value
    end
end

function Runtime:_restore_registrations(snapshot)
    for capability, registry in pairs(self.provider_registries) do
        local saved = snapshot.providers[capability]
        if saved then
            restore_registry(registry, saved)
        end
    end
    restore_registry(self.tool_registry, snapshot.tools)
    restore_registry(self.token_counter_registry, snapshot.token_counters)
    for point, callbacks in pairs(self.hooks) do
        local saved = snapshot.hooks[point]
        if saved then
            restore_array(callbacks, saved)
        end
    end
    restore_array(self.events.callbacks, snapshot.event_callbacks)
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

--- Drain pending observability events as one table, the form host SDKs
--- consume across the native boundary. Events are in emission order and
--- the dropped count reports buffer overflow since the last drain, by
--- either this method or poll_events.
---@return table batch { events = table[], dropped = integer }
function Runtime:poll_observability_events()
    local events, dropped = self.events:poll()
    Array.mark(events)
    return { events = events, dropped = dropped }
end

--- Aggregated token usage and cost snapshot for this Runtime: totals, a
--- bounded provider/model breakdown, and a bounded per-Aitheron
--- breakdown. Cost objects are present only where a host-supplied price
--- table priced at least one call.
---@return table snapshot
function Runtime:usage_snapshot()
    return self.observability:snapshot()
end

function Runtime:register_tool(tool)
    local registered = Tools.register(self, tool)
    return registered
end

function Runtime:list_tools()
    return Tools.list_allowed(self)
end

--- Registers a named token counter for Aitheron context budgets. The
-- counter is a synchronous Lua function from text to a token count; it is
-- how a host or extension plugs in a model tokenizer without the Runtime
-- embedding one. Registration is only allowed before start, like provider
-- and tool registration. Aitherons select the counter by name through
-- `token_counter`, per Aitheron or as the Runtime-level default.
---@param name string
---@param counter fun(text: string): number
---@return table entry
function Runtime:register_token_counter(name, counter)
    if self.state ~= RuntimeState.CREATED then
        error("registry_frozen: token counter registry is frozen", 2)
    end
    if type(counter) ~= "function" then
        error(
            "registry_invalid_entry: token counter '" .. tostring(name)
                .. "' must be a function",
            2
        )
    end
    return self.token_counter_registry:register(name, { count = counter })
end

---@return string[]
function Runtime:list_token_counters()
    return self.token_counter_registry:list()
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

--- Discard pending async tool and storage events. Events of other executions
--- stay buffered for poll_executions().
---@return nil
function Runtime:drain_async_events()
    if self.async_tools then
        self.async_tools:poll()
    end
end

--- Cancel every queued and in-flight execution tracked by the scheduler and
--- async tools, then drain terminal events. Used by stop() in cancel mode and
--- as a fallback when the drain deadline expires. Returns the terminal
--- stream and completion events produced while cancelling, so callers can
--- deliver them instead of dropping them with the internal polls.
---@return table events { stream_events = table[], completions = table[] }
function Runtime:cancel_all_executions()
    local collected = { stream_events = {}, completions = {} }
    if not self.scheduler then
        return collected
    end
    local function collect(events)
        for _, event in ipairs(events.stream_events) do
            collected.stream_events[#collected.stream_events + 1] = event
        end
        for _, event in ipairs(events.completions) do
            collected.completions[#collected.completions + 1] = event
        end
    end
    -- Cancel every scheduler task. Agent-stream tasks (aitheron_id ~= nil)
    -- are completed directly by cancel_task; direct executions (no aitheron_id)
    -- move to CANCELLING and are completed by the next poll_executions via
    -- acknowledge_cancel. Executions.cancel also closes the async tool stream
    -- and cancels the worker transport for async agent streams.
    for _, id in ipairs(self.scheduler:task_ids()) do
        Executions.cancel(self, id)
    end
    collect(self:poll_executions())
    -- Acknowledge any remaining CANCELLING direct executions so they reach a
    -- terminal state.
    -- acknowledge_cancel ignores executions that are not CANCELLING.
    for _, id in ipairs(self.scheduler:task_ids()) do
        self.scheduler:acknowledge_cancel(id)
    end
    collect(self:poll_executions())
    return collected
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

    -- Terminal events produced during shutdown go to the host event drain
    -- so every accepted execution stays observable via poll_events() or
    -- use_event callbacks after stop() returns, in both modes.
    local function record_shutdown_events(events)
        if not events then
            return
        end
        for _, event in ipairs(events.stream_events) do
            self.events:push(event)
        end
        for _, event in ipairs(events.completions) do
            self.events:push(event)
        end
    end

    if mode == "cancel" then
        record_shutdown_events(self:cancel_all_executions())
    end

    -- Drain: cancel queued executions so they are not dispatched during
    -- shutdown, then poll until the scheduler is idle or the deadline expires.
    -- The deadline (not an arbitrary poll count) bounds the wait so a
    -- configured timeout is always respected.
    if self.scheduler then
        for _, id in ipairs(self.scheduler:task_ids()) do
            if not self.scheduler:is_dispatched(id) then
                Executions.cancel(self, id)
            end
        end
        record_shutdown_events(self:poll_executions())
        while true do
            if deadline_ms and self.scheduler.clock() >= deadline_ms then
                break
            end
            if self.scheduler:is_idle() then
                break
            end
            -- Park until the next execution event or deadline instead of
            -- busy-spinning poll_executions; the drain deadline bounds
            -- the wait when one is configured.
            local wait_ms = nil
            if deadline_ms then
                wait_ms = math.max(0, deadline_ms - self.scheduler.clock())
            end
            local events = self:wait_executions(wait_ms)
            record_shutdown_events(events)
            if #events.stream_events == 0 and #events.completions == 0
                and #events.requests == 0 and #events.cancellations == 0
                and not self.scheduler:is_idle()
                and not (deadline_ms
                    and self.scheduler.clock() >= deadline_ms) then
                -- Progress needs an owner-thread call that shutdown will
                -- not make (for example a host tool result with no
                -- deadline left to wake for); fall through to the cancel
                -- path below instead of parking again.
                break
            end
        end
    end

    -- Cancel anything still in flight (cancel mode, or drain past deadline, or
    -- any work that did not complete during the bounded drain loop).
    if mode == "cancel" or (deadline_ms and self.scheduler.clock() >= deadline_ms) or
       (self.scheduler and not self.scheduler:is_idle()) then
        record_shutdown_events(self:cancel_all_executions())
    end

    -- Final drain poll to deliver terminal completion events.
    if self.scheduler then
        record_shutdown_events(self:poll_executions())
    end

    local stream_error = self.chat_streams:close_all()
    local extension_error = self.extensions:shutdown_all()
    local closed_providers = {}
    local vector_store_error = Providers.close_storage(
        self.config.vector_store,
        closed_providers
    )
    local session_store_error = Providers.close_storage(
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
    local vector_store_error = Providers.close_storage(
        self.config.vector_store,
        closed_providers
    )
    local session_store_error = Providers.close_storage(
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

-- Reserved cancellation options an SDK or host may attach to an
-- embedding, retrieval, or indexing call. Anything else in the options
-- table is rejected so a misspelled option cannot silently disable
-- cancellation.
local function cancellation_context(options, operation)
    if options == nil then
        return nil
    end
    if type(options) ~= "table" then
        error(operation .. " options must be a table", 3)
    end
    for key in pairs(options) do
        if key ~= "_aither_cancel_token"
            and key ~= "_aither_is_cancelled" then
            error("Unsupported " .. operation .. " option: "
                .. tostring(key), 3)
        end
    end
    if options._aither_cancel_token == nil
        and options._aither_is_cancelled == nil then
        return nil
    end
    return {
        cancel_token = options._aither_cancel_token,
        is_cancelled = options._aither_is_cancelled
    }
end

-- Worker-pool and service executions carry their cancellation as a
-- predicate on the transport, so synchronous stretches between async
-- stages can observe a disconnect or an execution cancel.
local function transport_context(transport)
    if type(transport) == "table"
        and type(transport.is_cancelled) == "function" then
        return { is_cancelled = transport.is_cancelled }
    end
    return nil
end

---@param input string
---@param options table?
---@return AitherEmbeddingResponse
function Runtime:embed(input, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    return Embeddings.generate(
        self.config, input, cancellation_context(options, "embed"))
end

---@param inputs string[]
---@return AitherEmbeddingResponse[]
function Runtime:embed_many(inputs, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    return Embeddings.generate_many(
        self.config, inputs, cancellation_context(options, "embed_many"))
end

---@param input string
---@param transport AitherTransport
---@return AitherEmbeddingResponse
function Runtime:embed_async(input, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    return Embeddings.generate_async(
        self.config, input, transport, transport_context(transport))
end

---@param inputs string[]
---@param transport AitherTransport
---@return AitherEmbeddingResponse[]
function Runtime:embed_many_async(inputs, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to create embeddings", 2)
    end

    return Embeddings.generate_many_async(
        self.config, inputs, transport, transport_context(transport))
end

---@param documents AitherDocument[]
---@param options AitherIndexOptions?
---@return integer
function Runtime:index_documents(documents, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to index documents", 2)
    end

    return Retrieval.index_documents(self.config, documents, options)
end

---@param documents AitherDocument[]
---@param transport AitherTransport
---@param options AitherIndexOptions?
---@return integer
function Runtime:index_documents_async(documents, transport, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to index documents", 2)
    end

    return Retrieval.index_documents_async(
        self.config, documents, transport, options,
        transport_context(transport))
end

---@param document_ids string[]
---@return integer
function Runtime:delete_documents(document_ids, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to delete documents", 2)
    end

    return Retrieval.delete_documents(
        self.config, document_ids,
        cancellation_context(options, "delete_documents"))
end

---@param document_ids string[]
---@param transport AitherTransport
---@return integer
function Runtime:delete_documents_async(document_ids, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to delete documents", 2)
    end

    return Retrieval.delete_documents_async(
        self.config, document_ids, transport,
        transport_context(transport))
end

---@param options AitherPruneTombstonesOptions?
---@return AitherPruneTombstonesResult
function Runtime:prune_tombstones(options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to prune tombstones", 2)
    end

    local cancel_options
    local prune_options = options
    if type(options) == "table" then
        cancel_options = {
            _aither_cancel_token = options._aither_cancel_token,
            _aither_is_cancelled = options._aither_is_cancelled
        }
        prune_options = {
            retention_seconds = options.retention_seconds,
            now_epoch_seconds = options.now_epoch_seconds
        }
        -- Keep unknown keys visible so Retrieval rejects them.
        for key, value in pairs(options) do
            if key ~= "_aither_cancel_token"
                and key ~= "_aither_is_cancelled" then
                prune_options[key] = value
            end
        end
    end
    return Retrieval.prune_tombstones(
        self.config, prune_options,
        cancellation_context(cancel_options, "prune_tombstones"))
end

---@param options AitherPruneTombstonesOptions?
---@param transport AitherTransport
---@return AitherPruneTombstonesResult
function Runtime:prune_tombstones_async(options, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to prune tombstones", 2)
    end

    return Retrieval.prune_tombstones_async(
        self.config, options, transport,
        transport_context(transport))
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

    return Retrieval.retrieve_async(
        self.config, query, options, transport,
        transport_context(transport))
end

-- A migration source arrives either as a VectorStore instance supplied
-- by a Lua host or as a provider configuration (the shape Java and
-- JavaScript can pass). Configurations are instantiated for the call
-- and closed afterwards, even when the migration fails.
local function with_migration_source(self, options, operation)
    if type(options) ~= "table" or options.source == nil
        or (type(options.source) == "table"
            and type(options.source.upsert) == "function"
            and type(options.source.search) == "function") then
        return operation(options)
    end
    local source = Providers.instantiate_vector_store(self, options.source)
    local resolved = {}
    for key, value in pairs(options) do
        resolved[key] = value
    end
    resolved.source = source
    local ok, result = pcall(operation, resolved)
    local close_error = Providers.close_storage(source, {})
    if not ok then
        error(result, 0)
    end
    if close_error then
        error("Source VectorStore close failed after migration: "
            .. close_error, 2)
    end
    return result
end

---@param options AitherEmbeddingMigrationOptions?
---@return AitherEmbeddingIndexStatus
function Runtime:embedding_index_status(options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to inspect the embedding index", 2)
    end
    return with_migration_source(self, options, function(resolved)
        return Retrieval.embedding_index_status(self.config, resolved)
    end)
end

---@param options AitherEmbeddingMigrationOptions?
---@param transport AitherTransport
---@return AitherEmbeddingIndexStatus
function Runtime:embedding_index_status_async(options, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to inspect the embedding index", 2)
    end
    return with_migration_source(self, options, function(resolved)
        return Retrieval.embedding_index_status_async(
            self.config, resolved, transport,
            transport_context(transport))
    end)
end

---@param options AitherReindexEmbeddingsOptions?
---@return AitherReindexEmbeddingsResult
function Runtime:reindex_embeddings(options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to reindex embeddings", 2)
    end
    return with_migration_source(self, options, function(resolved)
        return Retrieval.reindex_embeddings(self.config, resolved)
    end)
end

---@param options AitherReindexEmbeddingsOptions?
---@param transport AitherTransport
---@return AitherReindexEmbeddingsResult
function Runtime:reindex_embeddings_async(options, transport)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to reindex embeddings", 2)
    end
    return with_migration_source(self, options, function(resolved)
        return Retrieval.reindex_embeddings_async(
            self.config, resolved, transport,
            transport_context(transport))
    end)
end

---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatResponse
function Runtime:chat(messages, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to send chat messages", 2)
    end

    local chat_options, allowed_tools = extract_allowed_tools(options)
    return ToolLoop.complete(
        self, messages, chat_options, nil, allowed_tools)
end

function Runtime:tool_events()
    return ToolLoop.events(self)
end

---@param messages AitherChatMessage[]
---@param options table? Agent-loop policy plus chat options.
---@return AitherAgentRunResult
function Runtime:run_agent(messages, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to run an agent", 2)
    end
    local agent_options, allowed_tools = extract_allowed_tools(options)
    return ToolLoop.run_agent(
        self, messages, agent_options, allowed_tools)
end

---@param messages AitherChatMessage[]
---@param options table? Agent-loop policy plus chat options.
---@return integer stream_id
function Runtime:open_agent_stream(messages, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to open an agent stream", 2)
    end
    local agent_options, allowed_tools = extract_allowed_tools(options)
    return self.chat_streams:add(
        ToolLoop.open_agent_stream(
            self, messages, agent_options, allowed_tools)
    )
end

---@param messages AitherChatMessage[]
---@param options table? Agent-loop policy plus chat options.
---@return AitherChatStream
function Runtime:agent_stream(messages, options)
    return self.chat_streams:reader(
        self:open_agent_stream(messages, options)
    )
end

---@param id integer
---@param message AitherChatMessage
---@param options table? Agent-loop policy plus chat options.
---@return AitherAgentRunResult
function Runtime:aitheron_run_agent(id, message, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to run an Aitheron agent", 2)
    end
    local aitherons = require_aitherons(self, 2)
    ensure_aitheron_has_no_execution(self, id)
    return aitherons:run_agent(id, message, options)
end

---@param id integer
---@param message AitherChatMessage
---@param options table? Agent-loop policy plus chat options.
---@return integer stream_id
function Runtime:open_aitheron_agent_stream(id, message, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to open an Aitheron agent stream", 2)
    end
    local aitherons = require_aitherons(self, 2)
    ensure_aitheron_has_no_execution(self, id)
    return self.chat_streams:add(
        aitherons:agent_stream(id, message, options),
        id
    )
end

---@param id integer
---@param message AitherChatMessage
---@param options table? Agent-loop policy plus chat options.
---@return AitherChatStream
function Runtime:aitheron_agent_stream(id, message, options)
    return self.chat_streams:reader(
        self:open_aitheron_agent_stream(id, message, options)
    )
end

---@param messages AitherChatMessage[]
---@param options table?
---@return integer stream_id
function Runtime:open_chat_stream(messages, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to open a chat stream", 2)
    end
    local chat_options, allowed_tools = extract_allowed_tools(options)
    return self.chat_streams:add(
        ToolLoop.open_stream(self, messages, chat_options, allowed_tools)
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

---@param stream_id integer
---@param call_id string
---@param decision boolean|table Approval decision: a boolean, or
--- { approved = boolean, reason = string?, code = string? }.
---@return boolean
function Runtime:submit_tool_approval(stream_id, call_id, decision)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to submit a tool approval", 2)
    end
    return self.chat_streams:submit_tool_approval(
        stream_id, call_id, decision
    )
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

-- Reads the normalized extension declaration document without
-- loading or executing the extension. Build tools and SDK code
-- generators consume this document; see
-- Extensions.read_declaration for the contract.
---@param manifest_path string
---@return table
function Runtime:read_extension_declaration(manifest_path)
    if self.state ~= RuntimeState.CREATED and self.state ~= RuntimeState.RUNNING then
        error("Runtime must be CREATED or RUNNING to read an extension declaration", 2)
    end
    return Extensions.read_declaration(manifest_path)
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

-- Typed SDK dispatch: the operation must be a declared function.
---@param name string
---@param method string
---@param arguments table?
---@return any
function Runtime:invoke_declared_extension(name, method, arguments)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to invoke an extension", 2)
    end
    return self.extensions:invoke(name, method, arguments, "declared")
end

-- Generic SDK escape hatch: declared functions are rejected here so
-- they only run through the typed extension interface.
---@param name string
---@param method string
---@param arguments table?
---@return any
function Runtime:invoke_undeclared_extension(name, method, arguments)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to invoke an extension", 2)
    end
    return self.extensions:invoke(name, method, arguments, "undeclared")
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

function Runtime:invoke_undeclared_extension_capability(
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
        arguments,
        "undeclared"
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

--- Explicitly writes one long-term memory fact for an Aitheron with
--- memory enabled and write_policy "explicit". Returns the
--- deterministic memory document ID. Chat turns are never remembered
--- silently; this call is the only memory write path.
---@param id integer
---@param text string
---@return string document_id
function Runtime:aitheron_remember(id, text, options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to write Aitheron memory", 2)
    end
    local aitherons = require_aitherons(self, 2)
    ensure_aitheron_has_no_execution(self, id)
    return aitherons:remember(
        id, text, cancellation_context(options, "aitheron_remember"))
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
