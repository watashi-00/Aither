local Documents = require("aither.service.handlers.documents")
local Embeddings = require("aither.service.handlers.embeddings")
local Health = require("aither.service.handlers.health")
local Metrics = require("aither.service.metrics")
local MetricsHandler = require("aither.service.handlers.metrics")
local Persistence = require("aither.service.handlers.persistence")
local Retrieval = require("aither.service.handlers.retrieval")
local Utils = require("aither.service.utils")

local Routes = {}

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

function Routes.new(runtime, options)
    if type(runtime) ~= "table"
        or type(runtime.embed_async) ~= "function"
        or type(runtime.embed_many_async) ~= "function"
        or type(runtime.index_documents_async) ~= "function"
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
    if options ~= nil and type(options) ~= "table" then
        error("Service route options must be a table", 2)
    end
    options = options or {}
    local max_batch_size = options.max_batch_size or 64
    local max_results = options.max_results or 100
    local metrics = options.metrics or Metrics.new()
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
        ["/v1/embeddings"] = {
            POST = Embeddings.new(runtime, max_batch_size)
        },
        ["/v1/documents/index"] = {
            POST = Documents.new(runtime, max_batch_size)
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
