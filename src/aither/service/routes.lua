local JSON = require("aither.codecs.json")

local Routes = {}

local function error_response(status, code, message, headers)
    return status, {
        error = {
            code = code,
            message = message
        }
    }, headers
end

local function is_object(value)
    return type(value) == "table"
        and value ~= JSON.null
        and not JSON.is_array(value)
end

local function is_non_empty_string(value)
    return type(value) == "string" and not value:match("^%s*$")
end

local function decode_object(request)
    local ok, value = pcall(JSON.decode, request.body)
    if not ok then
        return nil, tostring(value)
    end
    if not is_object(value) then
        return nil, "Request body must be a JSON object"
    end
    return value
end

local function map_embedding(embedding)
    return {
        model = embedding.model,
        dimensions = embedding.dimensions,
        vector = JSON.array(embedding.vector)
    }
end

local function persistence_status(runtime)
    local status = runtime:persistence_status()
    local stores = {}
    for capability, store_status in pairs(status) do
        stores[capability] = {
            pending = store_status.pending,
            failed = store_status.failed,
            oldest_pending_sequence = store_status.oldest_pending_sequence,
            bytes = store_status.bytes,
            max_bytes = store_status.max_bytes
        }
    end
    return stores
end

local function validate_documents(documents, max_batch_size)
    if not JSON.is_array(documents) then
        return nil, "documents must be a JSON array"
    end
    if #documents > max_batch_size then
        return nil, "documents exceeds the maximum batch size of " .. max_batch_size
    end

    local normalized = {}
    local seen_ids = {}
    for index, document in ipairs(documents) do
        if not is_object(document) then
            return nil, "document at index " .. index .. " must be a JSON object"
        end
        if not is_non_empty_string(document.id) then
            return nil, "document at index " .. index .. " requires a non-empty id"
        end
        if not is_non_empty_string(document.text) then
            return nil, "document at index " .. index .. " requires non-empty text"
        end
        if document.metadata ~= nil and not is_object(document.metadata) then
            return nil, "document metadata must be a JSON object"
        end
        if seen_ids[document.id] then
            return nil, "documents contain duplicate id '" .. document.id .. "'"
        end
        seen_ids[document.id] = true
        normalized[index] = {
            id = document.id,
            text = document.text,
            metadata = document.metadata
        }
    end
    return normalized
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

    local function handle_embedding(request, transport)
        local payload, decode_error = decode_object(request)
        if not payload then
            return error_response(400, "invalid_request", decode_error)
        end

        local has_input = payload.input ~= nil
        local has_inputs = payload.inputs ~= nil
        if has_input == has_inputs then
            return error_response(
                400,
                "invalid_request",
                "Provide exactly one of input or inputs"
            )
        end

        if has_input then
            if not is_non_empty_string(payload.input) then
                return error_response(400, "invalid_request", "input must be a non-empty string")
            end
            return 200, {
                embedding = map_embedding(runtime:embed_async(payload.input, transport))
            }
        end

        if not JSON.is_array(payload.inputs) then
            return error_response(400, "invalid_request", "inputs must be a JSON array")
        end
        if #payload.inputs > max_batch_size then
            return error_response(
                400,
                "invalid_request",
                "inputs exceeds the maximum batch size of " .. max_batch_size
            )
        end
        for index, input in ipairs(payload.inputs) do
            if not is_non_empty_string(input) then
                return error_response(
                    400,
                    "invalid_request",
                    "input at index " .. index .. " must be a non-empty string"
                )
            end
        end

        local embeddings = runtime:embed_many_async(payload.inputs, transport)
        local results = JSON.array()
        for index, embedding in ipairs(embeddings) do
            results[index] = map_embedding(embedding)
        end
        return 200, { embeddings = results }
    end

    local function handle_index(request, transport)
        local payload, decode_error = decode_object(request)
        if not payload then
            return error_response(400, "invalid_request", decode_error)
        end
        local documents, validation_error =
            validate_documents(payload.documents, max_batch_size)
        if not documents then
            return error_response(400, "invalid_request", validation_error)
        end
        local ok, indexed = pcall(
            runtime.index_documents_async,
            runtime,
            documents,
            transport
        )
        if not ok then
            if tostring(indexed):find("VECTOR_STORE_DIMENSION_MISMATCH", 1, true) then
                return error_response(
                    409,
                    "vector_dimension_mismatch",
                    "Document embeddings do not match the VectorStore dimensions"
                )
            end
            if tostring(indexed):find("VECTOR_STORE_CAPACITY_EXCEEDED", 1, true) then
                return error_response(
                    409,
                    "vector_store_capacity_exceeded",
                    "The VectorStore has reached its document capacity"
                )
            end
            error(indexed, 0)
        end
        return 200, { indexed = indexed }
    end

    local function handle_retrieve(request, transport)
        local payload, decode_error = decode_object(request)
        if not payload then
            return error_response(400, "invalid_request", decode_error)
        end
        if not is_non_empty_string(payload.query) then
            return error_response(400, "invalid_request", "query must be a non-empty string")
        end
        if type(payload.limit) ~= "number"
            or payload.limit ~= payload.limit
            or payload.limit == math.huge
            or payload.limit == -math.huge
            or payload.limit % 1 ~= 0
            or payload.limit < 1
            or payload.limit > max_results then
            return error_response(
                400,
                "invalid_request",
                "limit must be an integer between 1 and " .. max_results
            )
        end

        local results = JSON.array()
        for index, result in ipairs(runtime:retrieve_async(payload.query, {
            limit = payload.limit
        }, transport)) do
            local document = {
                id = result.document.id,
                text = result.document.text
            }
            if result.document.metadata ~= nil then
                document.metadata = result.document.metadata
            end
            results[index] = {
                document = document,
                score = result.score
            }
        end
        return 200, { results = results }
    end

    local function handle_readiness(request, transport)
        local function unavailable(code, message)
            local status, body, headers = error_response(503, code, message)
            body.error.request_id = request.request_id
            return status, body, headers
        end

        if request.method ~= "GET" then
            return error_response(
                405,
                "method_not_allowed",
                "Use GET for /readyz",
                { Allow = "GET" }
            )
        end
        if runtime:status() ~= "RUNNING" then
            return unavailable("not_ready", "Runtime is not running")
        end

        local provider = runtime.config.embedding_provider
        if type(provider.ready_async) ~= "function" then
            return unavailable(
                "readiness_unavailable",
                "Embedding provider does not implement readiness checks"
            )
        end

        local timeout = math.min(runtime.config.timeout, 2)
        local total_timeout = math.min(runtime.config.total_timeout or timeout, 2)
        local ok, ready = pcall(provider.ready_async, provider, {
            timeout = timeout,
            total_timeout = total_timeout,
            _aither_transport = transport
        })
        if not ok then
            io.stderr:write(
                "Aither provider readiness failed [",
                tostring(request.request_id or "unknown"),
                "]: ",
                tostring(ready),
                "\n"
            )
            return unavailable("provider_unavailable", "Embedding provider is unavailable")
        end
        if ready ~= true then
            return unavailable("provider_unavailable", "Embedding provider is unavailable")
        end
        return 200, { status = "ready" }
    end

    return function(request, transport)
        if request.path == "/healthz" then
            if request.method ~= "GET" then
                return error_response(
                    405,
                    "method_not_allowed",
                    "Use GET for /healthz",
                    { Allow = "GET" }
                )
            end
            if runtime:status() ~= "RUNNING" then
                return error_response(503, "not_ready", "Runtime is not running")
            end
            return 200, { status = "ok" }
        end
        if request.path == "/readyz" then
            return handle_readiness(request, transport)
        end
        if request.path == "/v1/persistence" then
            if request.method ~= "GET" then
                return error_response(
                    405,
                    "method_not_allowed",
                    "Use GET for /v1/persistence",
                    { Allow = "GET" }
                )
            end
            return 200, { stores = persistence_status(runtime) }
        end

        local handlers = {
            ["/v1/embeddings"] = handle_embedding,
            ["/v1/documents/index"] = handle_index,
            ["/v1/retrieve"] = handle_retrieve
        }
        local handler = handlers[request.path]
        if not handler then
            return error_response(404, "not_found", "Route not found")
        end
        if request.method ~= "POST" then
            return error_response(
                405,
                "method_not_allowed",
                "Use POST for " .. request.path,
                { Allow = "POST" }
            )
        end
        return handler(request, transport)
    end
end

return Routes
