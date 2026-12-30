local Agent = require("aither.service.handlers.agent")
local Documents = require("aither.service.handlers.documents")
local Chat = require("aither.service.handlers.chat")
local ChatStream = require("aither.service.handlers.chat_stream")
local DocumentDelete = require("aither.service.handlers.document_delete")
local EmbeddingMigration = require("aither.service.handlers.embedding_migration")
local Embeddings = require("aither.service.handlers.embeddings")
local Health = require("aither.service.handlers.health")
local Metrics = require("aither.service.metrics")
local MetricsHandler = require("aither.service.handlers.metrics")
local Persistence = require("aither.service.handlers.persistence")
local Retrieval = require("aither.service.handlers.retrieval")
local Utils = require("aither.service.utils")

local Routes = {}

local function validate_chat_provider(provider)
    if provider == nil then
        return
    end
    if type(provider) ~= "table"
        or provider.supports_worker_transport ~= true
        or type(provider.chat_stream) ~= "function" then
        error(
            "Standalone service requires a chat provider with worker-transport streaming support",
            2
        )
    end
    local allowlist = provider.service_option_allowlist
    if allowlist ~= nil then
        if type(allowlist) ~= "table" then
            error("Chat provider service_option_allowlist must be a table", 2)
        end
        for key, allowed in pairs(allowlist) do
            if type(key) ~= "string" or allowed ~= true then
                error(
                    "Chat provider service_option_allowlist must map option names to true",
                    2
                )
            end
        end
    end
end

local function method_not_allowed(path, methods)
    local allowed = {}
    for method in pairs(methods) do
        allowed[#allowed + 1] = method
    end
    table.sort(allowed)

    return Utils.error_response(
        405,
        "method_not_allowed",
        "Use " .. table.concat(allowed, " or ") .. " for " .. path,
        { Allow = table.concat(allowed, ", ") }
    )
end

function Routes.validate(runtime, options)
    if type(runtime) ~= "table"
        or type(runtime.embed_async) ~= "function"
        or type(runtime.embed_many_async) ~= "function"
        or type(runtime.index_documents_async) ~= "function"
        or type(runtime.delete_documents) ~= "function"
        or type(runtime.embedding_index_status_async) ~= "function"
        or type(runtime.reindex_embeddings_async) ~= "function"
        or type(runtime.prune_tombstones_async) ~= "function"
        or type(runtime.agent_stream) ~= "function"
        or type(runtime.retry_persistence) ~= "function"
        or type(runtime.retrieve_async) ~= "function"
        or type(runtime.status) ~= "function" then
        error("Service routes require a Runtime with embedding and retrieval operations", 2)
    end
    local embedding_provider = runtime.config and runtime.config.embedding_provider
    if type(embedding_provider) ~= "table"
        or embedding_provider.supports_worker_transport ~= true
        or type(embedding_provider.embed_async) ~= "function" then
        error("Standalone service requires an embedding provider with asynchronous worker transport support", 2)
    end
    local chat_provider = runtime.config and runtime.config.chat_provider
    validate_chat_provider(chat_provider)
    if options ~= nil and type(options) ~= "table" then
        error("Service route options must be a table", 2)
    end
    options = options or {}
    return {
        max_batch_size = options.max_batch_size or 64,
        max_results = options.max_results or 100,
        metrics = options.metrics or Metrics.new()
    }
end

function Routes.new(runtime, options)
    options = Routes.validate(runtime, options)
    local max_batch_size = options.max_batch_size
    local max_results = options.max_results
    local metrics = options.metrics
    local health = Health.new(runtime)

    local route_map = {
        ["/healthz"] = {
            GET = health.live
        },
        ["/readyz"] = {
            GET = health.ready
        },
        ["/metrics"] = {
            GET = MetricsHandler.new(metrics)
        },
        ["/v1/persistence"] = {
            GET = Persistence.new(runtime)
        },
        ["/v1/persistence/retry"] = {
            POST = Persistence.retry(runtime)
        },
        ["/v1/agent/run"] = {
            POST = Agent.new(runtime, metrics)
        },
        ["/v1/embeddings"] = {
            POST = Embeddings.new(runtime, max_batch_size)
        },
        ["/v1/chat"] = {
            POST = Chat.new(runtime, metrics)
        },
        ["/v1/chat/stream"] = {
            POST = ChatStream.new(runtime, metrics)
        },
        ["/v1/documents/index"] = {
            POST = Documents.new(runtime, max_batch_size)
        },
        ["/v1/documents/delete"] = {
            POST = DocumentDelete.new(runtime, max_batch_size)
        },
        ["/v1/documents/embedding-index-status"] = {
            POST = EmbeddingMigration.status(runtime, max_batch_size)
        },
        ["/v1/documents/reindex"] = {
            POST = EmbeddingMigration.reindex(runtime, max_batch_size)
        },
        ["/v1/documents/prune-tombstones"] = {
            POST = EmbeddingMigration.prune_tombstones(runtime)
        },
        ["/v1/retrieve"] = {
            POST = Retrieval.new(runtime, max_results)
        }
    }

    return function(request, transport)
        local methods = route_map[request.path]
        if not methods then
            return Utils.error_response(404, "not_found", "Route not found")
        end

        local handler = methods[request.method]
        if not handler then
            return method_not_allowed(request.path, methods)
        end
        return handler(request, transport)
    end
end

return Routes
