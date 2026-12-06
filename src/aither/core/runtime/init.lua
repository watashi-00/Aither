local Config = require("aither.core.config")
local Embeddings = require("aither.core.embeddings")
local Retrieval = require("aither.core.retrieval")
local Chat = require("aither.core.chat")
local ChatStreams = require("aither.core.chat.streams")
local Agents = require("aither.core.agents")
local Extensions = require("aither.core.extensions")
local Scheduler = require("aither.core.scheduler")
local Executions = require("aither.core.runtime.executions")

---@class AitherRuntime
---@field config AitherConfig
---@field state AitherRuntimeState
---@field aitherons AitheronManager?
---@field extensions AitherExtensionManager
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
---@field register_stream_cancel_token fun(self: AitherRuntime, token_id: integer, token: userdata)
---@field unregister_stream_cancel_token fun(self: AitherRuntime, token_id: integer)
---@field load_extension fun(self: AitherRuntime, manifest_path: string, config: table?): table
---@field load_extensions fun(self: AitherRuntime, options: table): table[]
---@field invoke_extension fun(self: AitherRuntime, name: string, method: string, arguments: table?): any
---@field extension_capabilities fun(self: AitherRuntime): table
---@field invoke_extension_capability fun(self: AitherRuntime, capability: string, name: string, operation: string, arguments: table?): any
---@field create_aitheron fun(self: AitherRuntime, config: AitheronConfig): integer
---@field create_agent fun(self: AitherRuntime, config: AitheronConfig): integer Deprecated alias.
---@field aitheron_chat fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse
---@field agent_chat fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse Deprecated alias.
---@field aitheron_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field agent_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): AitherChatStream Deprecated alias.
---@field clear_aitheron_history fun(self: AitherRuntime, id: integer)
---@field clear_agent_history fun(self: AitherRuntime, id: integer) Deprecated alias.
---@field delete_aitheron_session fun(self: AitherRuntime, session_id: string)
---@field destroy_aitheron fun(self: AitherRuntime, id: integer)
---@field destroy_agent fun(self: AitherRuntime, id: integer) Deprecated alias.
---@field chat_streams AitherChatStreams
---@field scheduler AitherScheduler?
---@field worker_pool AitherNativeWorkerPool?
---@field async_tasks table<integer, table>
---@field async_agent_tasks table<integer, integer>
---@field native_tasks table<integer, table>
---@field submit_aitheron_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): integer?, string?
---@field submit_agent_chat_stream fun(self: AitherRuntime, id: integer, message: AitherChatMessage, options: table?): integer?, string? Deprecated alias.
---@field submit_execution fun(self: AitherRuntime, request: table, provider: string, deadline_ms: integer, aitheron_id: integer?): integer?, string?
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
---@field agent_id integer? Deprecated alias for aitheron_id.
---@field event AitherChatStreamEvent?
---@field type "failed"|"cancelled"|"timed_out"?
---@field error string?

---@param config AitherConfig
---@return AitherRuntime
function Runtime.new(config)
    local self = setmetatable({}, Runtime)
    self.config = Config.new(config)
    self.state = RuntimeState.CREATED
    self.aitherons = nil
    if self.config.aitherons_enabled then
        self.aitherons = Agents.new(
            self.config.max_resident_aitherons or 1,
            self.config.chat_provider,
            self.config.timeout,
            self.config.total_timeout,
            self.config.max_aitheron_history_turns,
            self.config.session_store
        )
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
    end
    return self
end

---@return AitherRuntimeState state Current runtime state.
function Runtime:status()
    return self.state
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
    return Executions.submit_agent_chat_stream(self, id, message, options)
end

---@deprecated Use Runtime:submit_aitheron_chat_stream.
function Runtime:submit_agent_chat_stream(id, message, options)
    return self:submit_aitheron_chat_stream(id, message, options)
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
    local closed_providers = {}
    local vector_store_error = close_storage_provider(
        self.config.vector_store,
        closed_providers
    )
    local session_store_error = close_storage_provider(
        self.config.session_store,
        closed_providers
    )
    if self.aitherons then
        self.aitherons:destroy_all()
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

---@deprecated Use Runtime:open_aitheron_chat_stream.
function Runtime:open_agent_chat_stream(id, message, options)
    return self:open_aitheron_chat_stream(id, message, options)
end

---@deprecated Use Runtime:aitheron_chat_stream.
function Runtime:agent_chat_stream(id, message, options)
    return self:aitheron_chat_stream(id, message, options)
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

---@param options table
---@return table[]
function Runtime:load_extensions(options)
    if self.state ~= RuntimeState.RUNNING then
        error("Runtime must be RUNNING to load extensions", 2)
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

---@deprecated Use Runtime:create_aitheron.
function Runtime:create_agent(config)
    return self:create_aitheron(config)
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

---@deprecated Use Runtime:aitheron_chat.
function Runtime:agent_chat(id, message, options)
    return self:aitheron_chat(id, message, options)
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

---@deprecated Use Runtime:clear_aitheron_history.
function Runtime:clear_agent_history(id)
    return self:clear_aitheron_history(id)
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

---@deprecated Use Runtime:destroy_aitheron.
function Runtime:destroy_agent(id)
    return self:destroy_aitheron(id)
end

return Runtime