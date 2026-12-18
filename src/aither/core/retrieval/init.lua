local Embeddings = require("aither.core.embeddings")
local Errors = require("aither.errors")
local Validation = require("aither.utils.validation")
local Observability = require("aither.core.observability")

local Retrieval = {}

local function validate_dense_array(values, name)
    if type(values) ~= "table" then
        error(name .. " must be an array", 3)
    end

    local is_dense, count = Validation.is_dense_array(values)
    if not is_dense then
        error(name .. " must be a dense array", 3)
    end
    return count
end

local function validate_document(document, index)
    local label = "Document"
    if index then
        label = label .. " at index " .. index
    end
    if type(document) ~= "table" then
        error(label .. " must be a table", 3)
    end
    if not Validation.is_non_empty_string(document.id) then
        error(label .. " id must be a non-empty string", 3)
    end
    if not Validation.is_non_empty_string(document.text) then
        error(label .. " text must be a non-empty string", 3)
    end
    if document.metadata ~= nil and type(document.metadata) ~= "table" then
        error(label .. " metadata must be a table when provided", 3)
    end

    return {
        id = document.id,
        text = document.text,
        metadata = document.metadata
    }
end

local function validate_documents(documents)
    local count = validate_dense_array(documents, "Documents")
    local normalized = {}
    local seen_ids = {}

    for index = 1, count do
        local document = validate_document(documents[index], index)
        if seen_ids[document.id] then
            error("Documents contain duplicate id '" .. document.id .. "'", 3)
        end
        seen_ids[document.id] = true
        normalized[index] = document
    end

    return normalized
end


local DEFAULT_EMBEDDING_BATCH_SIZE = 32

local function validate_metadata_filter(filter)
    if filter == nil then
        return nil
    end
    if type(filter) ~= "table" then
        error("Retrieval metadata filter must be a table", 3)
    end
    local normalized = {}
    local count = 0
    for key, value in pairs(filter) do
        if type(key) ~= "string" or not key:match("^[A-Za-z0-9_-]+$") then
            error("Retrieval metadata filter keys must match [A-Za-z0-9_-]+", 3)
        end
        local value_type = type(value)
        if value_type ~= "string" and value_type ~= "boolean"
            and not Validation.is_finite_number(value) then
            error("Retrieval metadata filter values must be strings, "
                .. "finite numbers, or booleans", 3)
        end
        normalized[key] = value
        count = count + 1
    end
    if count == 0 then
        error("Retrieval metadata filter must not be empty", 3)
    end
    return normalized
end

local function validate_index_options(options)
    if options == nil then
        return { embedding_batch_size = DEFAULT_EMBEDDING_BATCH_SIZE }
    end
    if type(options) ~= "table" then
        error("Index options must be a table", 3)
    end
    for key in pairs(options) do
        if key ~= "chunking" and key ~= "embedding_batch_size" then
            error("Unsupported index option: " .. tostring(key), 3)
        end
    end
    local batch_size = options.embedding_batch_size
    if batch_size == nil then
        batch_size = DEFAULT_EMBEDDING_BATCH_SIZE
    end
    if not Validation.is_positive_integer(batch_size) then
        error("Index embedding_batch_size must be a positive integer", 3)
    end
    local chunking
    if options.chunking ~= nil then
        if type(options.chunking) ~= "table" then
            error("Index chunking options must be a table", 3)
        end
        for key in pairs(options.chunking) do
            if key ~= "max_chars" and key ~= "overlap_chars" then
                error("Unsupported chunking option: " .. tostring(key), 3)
            end
        end
        local max_chars = options.chunking.max_chars
        local overlap = options.chunking.overlap_chars or 0
        if not Validation.is_positive_integer(max_chars) then
            error("Chunking max_chars must be a positive integer", 3)
        end
        if not Validation.is_non_negative_integer(overlap)
            or overlap >= max_chars then
            error("Chunking overlap_chars must be a non-negative integer "
                .. "smaller than max_chars", 3)
        end
        chunking = { max_chars = max_chars, overlap_chars = overlap }
    end
    return { chunking = chunking, embedding_batch_size = batch_size }
end

-- Split on byte offsets without cutting a UTF-8 continuation byte, and
-- prefer the last whitespace boundary in the second half of the window.
local function chunk_text(text, max_chars, overlap)
    local chunks = {}
    local length = #text
    local start = 1
    while start <= length do
        while start <= length and text:sub(start, start):match("%s") do
            start = start + 1
        end
        if start > length then
            break
        end
        local finish = math.min(start + max_chars - 1, length)
        if finish < length then
            while finish > start do
                local byte = text:byte(finish + 1)
                if byte and byte >= 128 and byte < 192 then
                    finish = finish - 1
                else
                    break
                end
            end
            local boundary
            for index = finish, start + math.floor(max_chars / 2), -1 do
                if text:sub(index, index):match("%s") then
                    boundary = index - 1
                    break
                end
            end
            if boundary and boundary >= start then
                finish = boundary
            end
        end
        while finish > start and text:sub(finish, finish):match("%s") do
            finish = finish - 1
        end
        chunks[#chunks + 1] = {
            text = text:sub(start, finish),
            start_offset = start,
            end_offset = finish
        }
        if finish >= length then
            break
        end
        start = math.max(start + 1, finish - overlap + 1)
    end
    return chunks
end

local function expand_documents(documents, chunking)
    if not chunking then
        return documents
    end
    local expanded = {}
    for _, document in ipairs(documents) do
        local chunks = chunk_text(
            document.text, chunking.max_chars, chunking.overlap_chars)
        for index, chunk in ipairs(chunks) do
            local metadata = {}
            for key, value in pairs(document.metadata or {}) do
                metadata[key] = value
            end
            metadata.aither_source_id = document.id
            metadata.aither_chunk_index = index
            metadata.aither_chunk_count = #chunks
            metadata.aither_chunk_start = chunk.start_offset
            metadata.aither_chunk_end = chunk.end_offset
            expanded[#expanded + 1] = {
                id = document.id .. "#chunk-" .. index,
                text = chunk.text,
                metadata = metadata
            }
        end
    end
    return expanded
end

local function require_vector_store(config)
    if not config.vector_store then
        error("No VectorStore is configured", 3)
    end
    return config.vector_store
end

local function validate_document_ids(document_ids)
    local count = validate_dense_array(document_ids, "Document IDs")
    local normalized = {}
    local seen_ids = {}
    for index = 1, count do
        local id = document_ids[index]
        if not Validation.is_non_empty_string(id) then
            error("Document ID at index " .. index .. " must be a non-empty string", 3)
        end
        if seen_ids[id] then
            error("Document IDs contain duplicate id '" .. id .. "'", 3)
        end
        seen_ids[id] = true
        normalized[index] = id
    end
    return normalized
end

local function upsert_embeddings(config, normalized_documents, embeddings)
    local count = #normalized_documents
    local expected_dimensions = embeddings[1].dimensions
    local entries = {}
    for index = 1, count do
        local embedding = embeddings[index]
        if embedding.dimensions ~= expected_dimensions then
            error("Embedding provider returned inconsistent dimensions in batch", 2)
        end
        entries[index] = {
            document = normalized_documents[index],
            vector = embedding.vector,
            model = embedding.model,
            dimensions = embedding.dimensions
        }
    end

    local vector_store = require_vector_store(config)
    local ok, success, failure = pcall(vector_store.upsert, vector_store, entries, {
        timeout = config.timeout,
        total_timeout = config.total_timeout
    })
    if not ok then
        local message = tostring(success)
        local code
        if message:find("VECTOR_STORE_DIMENSION_MISMATCH", 1, true) then
            code = "dimension_mismatch"
        elseif message:find("VECTOR_STORE_CAPACITY_EXCEEDED", 1, true) then
            code = "capacity_exceeded"
        end
        error(Errors.new("vector_store", {
            operation = "upsert",
            code = code,
            message = message
        }), 0)
    end
    if success == false then
        local code
        if failure == "VECTOR_STORE_DIMENSION_MISMATCH" then
            code = "dimension_mismatch"
        elseif failure == "VECTOR_STORE_CAPACITY_EXCEEDED" then
            code = "capacity_exceeded"
        end
        error(Errors.new("vector_store", {
            operation = "upsert",
            code = code,
            message = "VectorStore upsert failed"
                .. (failure ~= nil and ": " .. tostring(failure) or "")
        }), 2)
    end
    return count
end

local function validate_search_results(results, limit)
    local count = validate_dense_array(results, "VectorStore search results")
    if count > limit then
        error("VectorStore returned more results than the requested limit", 3)
    end

    local normalized = {}
    for index = 1, count do
        local result = results[index]
        if type(result) ~= "table" then
            error("VectorStore result at index " .. index .. " must be a table", 3)
        end

        local document = validate_document(result.document, index)
        local score = result.score
        if not Validation.is_finite_number(score) then
            error("VectorStore result score at index " .. index .. " must be finite", 3)
        end

        normalized[index] = {
            document = document,
            score = score
        }
    end

    return normalized
end

local function retrieve_with_embedding(config, embedding, options)
    local vector_store = require_vector_store(config)
    local filter = validate_metadata_filter(options.filter)
    if filter and vector_store.supports_metadata_filter ~= true then
        error("Configured VectorStore does not support metadata filters", 3)
    end
    local ok, results = pcall(vector_store.search, vector_store, embedding.vector, {
        limit = options.limit,
        filter = filter,
        timeout = config.timeout,
        total_timeout = config.total_timeout,
        model = embedding.model,
        dimensions = embedding.dimensions
    })
    if not ok then
        error(Errors.new("vector_store", {
            operation = "search",
            message = tostring(results)
        }), 0)
    end
    return validate_search_results(results, options.limit)
end

local function cleanup_stale_chunks(config, source_documents, indexed_documents)
    local vector_store = require_vector_store(config)
    if type(vector_store.delete_matching) ~= "function" then
        return
    end
    local keep_ids = {}
    for _, document in ipairs(indexed_documents) do
        keep_ids[document.id] = true
    end
    for _, source in ipairs(source_documents) do
        local ok, deleted, failure = pcall(
            vector_store.delete_matching, vector_store,
            { aither_source_id = source.id },
            {
                exclude_ids = keep_ids,
                timeout = config.timeout,
                total_timeout = config.total_timeout
            })
        if not ok then
            error(Errors.new("vector_store", {
                operation = "delete_matching",
                message = tostring(deleted)
            }), 0)
        end
        if deleted == false then
            error(Errors.new("vector_store", {
                operation = "delete_matching",
                message = "VectorStore delete_matching failed"
                    .. (failure ~= nil and ": " .. tostring(failure) or "")
            }), 2)
        end
    end
end

-- One retrieval span per top-level operation; the embedding call inside
-- it becomes a child span through the context handed to the operation.
local function observed(config, context, operation, payload, fn, describe)
    local tracker = config._observability
    if not tracker then
        return fn(context)
    end
    context = context or {}
    if not context.trace_id then
        context.trace_id = tracker:new_trace(context.aitheron_id).trace_id
    end
    local span_id = tracker:new_span_id()
    local started = tracker:now_ms()
    local child_context = {}
    for key, value in pairs(context) do
        child_context[key] = value
    end
    child_context.parent_span_id = span_id
    local ok, result = pcall(fn, child_context)
    local duration_ms = math.max(0, tracker:now_ms() - started)
    local store_name = Observability.provider_identity(config.vector_store)
    local fields = {}
    if ok and describe then
        local described_ok, described = pcall(describe, result)
        if described_ok and type(described) == "table" then
            fields = described
        end
    end
    if not ok then
        local code = Observability.error_code(result, "retrieval_error")
        tracker:emit({
            type = "retrieval",
            operation = operation,
            trace_id = context.trace_id,
            span_id = span_id,
            parent_span_id = context.parent_span_id,
            aitheron_id = context.aitheron_id,
            provider = store_name,
            duration_ms = duration_ms,
            outcome = code == "cancelled" and "cancelled"
                or (code == "timeout" or code == "deadline_exceeded")
                    and "timeout" or "error",
            error_code = code,
            payload = tracker.include_payloads and {
                input = Observability.bounded_payload(payload)
            } or nil
        })
        error(result, 0)
    end
    tracker:emit({
        type = "retrieval",
        operation = operation,
        trace_id = context.trace_id,
        span_id = span_id,
        parent_span_id = context.parent_span_id,
        aitheron_id = context.aitheron_id,
        provider = store_name,
        model = fields.model,
        duration_ms = duration_ms,
        outcome = "success",
        result_count = fields.result_count,
        document_count = fields.document_count,
        payload = tracker.include_payloads and {
            input = Observability.bounded_payload(payload),
            results = Observability.bounded_payload(fields.payload_results)
        } or nil
    })
    return result
end

local function index_documents_impl(config, documents, options, generate_many, context)
    local normalized_documents = validate_documents(documents)
    if #normalized_documents == 0 then
        return 0
    end
    local index_options = validate_index_options(options)
    local vector_store = require_vector_store(config)
    if index_options.chunking
        and type(vector_store.delete_matching) ~= "function" then
        error(Errors.new("vector_store", {
            code = "chunking_unsupported",
            operation = "index_documents",
            message = "Chunked indexing requires a VectorStore with "
                .. "delete_matching so stale chunks can be removed on reindex"
        }), 0)
    end
    local expanded = expand_documents(normalized_documents, index_options.chunking)
    local batch_size = index_options.embedding_batch_size
    for first = 1, #expanded, batch_size do
        local last = math.min(first + batch_size - 1, #expanded)
        local batch_documents = {}
        local inputs = {}
        for index = first, last do
            batch_documents[#batch_documents + 1] = expanded[index]
            inputs[#inputs + 1] = expanded[index].text
        end
        local embeddings = generate_many(inputs, context)
        upsert_embeddings(config, batch_documents, embeddings)
    end
    cleanup_stale_chunks(config, normalized_documents, expanded)
    return #expanded
end

---@param config AitherConfig
---@param documents AitherDocument[]
---@param options AitherIndexOptions?
---@return integer
function Retrieval.index_documents(config, documents, options, context)
    return observed(
        config, context, "index_documents", documents,
        function(child_context)
            return index_documents_impl(
                config, documents, options, function(inputs, ctx)
                    return Embeddings.generate_many(config, inputs, ctx)
                end, child_context)
        end,
        function(indexed)
            return { document_count = indexed }
        end)
end

---@param config AitherConfig
---@param documents AitherDocument[]
---@param transport AitherTransport
---@param options AitherIndexOptions?
---@return integer
function Retrieval.index_documents_async(
    config, documents, transport, options, context
)
    return observed(
        config, context, "index_documents", documents,
        function(child_context)
            return index_documents_impl(
                config, documents, options, function(inputs, ctx)
                    return Embeddings.generate_many_async(
                        config, inputs, transport, ctx)
                end, child_context)
        end,
        function(indexed)
            return { document_count = indexed }
        end)
end

---@param config AitherConfig
---@param document_ids string[]
---@return integer
local function delete_documents_impl(config, document_ids)
    local normalized_ids = validate_document_ids(document_ids)
    if #normalized_ids == 0 then
        return 0
    end

    local vector_store = require_vector_store(config)
    if type(vector_store.delete) ~= "function" then
        error("Configured VectorStore does not support document deletion", 2)
    end

    local ok, deleted, failure = pcall(vector_store.delete, vector_store, normalized_ids, {
        timeout = config.timeout,
        total_timeout = config.total_timeout
    })
    if not ok then
        error(Errors.new("vector_store", {
            operation = "delete",
            message = tostring(deleted)
        }), 0)
    end
    if deleted == false then
        error(Errors.new("vector_store", {
            operation = "delete",
            message = "VectorStore delete failed"
                .. (failure ~= nil and ": " .. tostring(failure) or "")
        }), 2)
    end
    if not Validation.is_non_negative_integer(deleted)
        or deleted > #normalized_ids then
        error("VectorStore delete must return a valid deleted-document count", 2)
    end
    return deleted
end

function Retrieval.delete_documents(config, document_ids, context)
    return observed(
        config, context, "delete_documents", document_ids,
        function()
            return delete_documents_impl(config, document_ids)
        end,
        function(deleted)
            return { document_count = deleted }
        end)
end

---@param config AitherConfig
---@param query string
---@param options AitherVectorStoreSearchOptions
---@return AitherVectorSearchResult[]
function Retrieval.retrieve(config, query, options, context)
    if type(options) ~= "table"
        or not Validation.is_positive_integer(options.limit) then
        error("Retrieval options.limit must be a positive integer", 2)
    end
    return observed(
        config, context, "retrieve", query,
        function(child_context)
            require_vector_store(config)
            local embedding =
                Embeddings.generate(config, query, child_context)
            local results =
                retrieve_with_embedding(config, embedding, options)
            return { results = results, model = embedding.model }
        end,
        function(outcome)
            return {
                result_count = #outcome.results,
                model = outcome.model,
                payload_results = outcome.results
            }
        end).results
end

---@param config AitherConfig
---@param query string
---@param options AitherVectorStoreSearchOptions
---@param transport AitherTransport
---@return AitherVectorSearchResult[]
function Retrieval.retrieve_async(config, query, options, transport, context)
    if type(options) ~= "table"
        or not Validation.is_positive_integer(options.limit) then
        error("Retrieval options.limit must be a positive integer", 3)
    end
    return observed(
        config, context, "retrieve", query,
        function(child_context)
            require_vector_store(config)
            local embedding = Embeddings.generate_async(
                config, query, transport, child_context)
            local results =
                retrieve_with_embedding(config, embedding, options)
            return { results = results, model = embedding.model }
        end,
        function(outcome)
            return {
                result_count = #outcome.results,
                model = outcome.model,
                payload_results = outcome.results
            }
        end).results
end

return Retrieval
