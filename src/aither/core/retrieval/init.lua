local Embeddings = require("aither.core.embeddings")
local JSON = require("aither.codecs.json")
local Errors = require("aither.errors")
local Validation = require("aither.utils.validation")
local Observability = require("aither.core.observability")
local Cancellation = require("aither.transport.cancellation")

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

-- Metadata keys starting with "aither_" belong to the Runtime:
-- chunking stamps aither_source_id and the chunk offsets, and
-- Aitheron memory stamps its namespace. A caller-supplied reserved
-- key would be silently overwritten by chunking, or worse, survive
-- on an unchunked document and make another document's reindex
-- cleanup (delete_matching on aither_source_id) or memory retrieval
-- treat it as a chunk or memory fact it is not. Indexing input
-- therefore rejects reserved keys; stored documents read back from
-- a store keep them, and internal writers (Aitheron memory) opt in
-- through the operation context.
local function validate_document(document, index, allow_reserved_metadata)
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
    if document.metadata ~= nil and not allow_reserved_metadata then
        local reserved = {}
        for key in pairs(document.metadata) do
            if type(key) == "string" and key:sub(1, 7) == "aither_" then
                reserved[#reserved + 1] = key
            end
        end
        if #reserved > 0 then
            table.sort(reserved)
            error(label .. " metadata key '" .. reserved[1]
                .. "' is reserved for the Runtime; metadata keys "
                .. "starting with 'aither_' cannot be set by callers", 3)
        end
    end
    if document.metadata ~= nil then
        -- Metadata is persisted as JSON by the built-in stores. Reject
        -- values JSON cannot represent here, before any batch is
        -- embedded or written, instead of failing mid-index or
        -- mid-migration after earlier batches already landed.
        local encodable, encode_error = pcall(JSON.encode, document.metadata)
        if not encodable then
            error(label .. " metadata must be JSON-serializable: "
                .. tostring(encode_error), 3)
        end
    end

    return {
        id = document.id,
        text = document.text,
        metadata = document.metadata
    }
end

local function validate_documents(documents, allow_reserved_metadata)
    local count = validate_dense_array(documents, "Documents")
    local normalized = {}
    local seen_ids = {}

    for index = 1, count do
        local document = validate_document(
            documents[index], index, allow_reserved_metadata)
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

-- Retrieve options are a closed set. An unknown key is a caller bug
-- (a typo, or an option from a newer contract such as hybrid search);
-- ignoring it would silently return results the caller did not ask
-- for, so it fails explicitly instead.
local function validate_retrieve_options(options)
    if type(options) ~= "table"
        or not Validation.is_positive_integer(options.limit) then
        error("Retrieval options.limit must be a positive integer", 3)
    end
    for key in pairs(options) do
        if key ~= "limit" and key ~= "filter" and key ~= "min_score"
            and key ~= "_aither_cancel_token"
            and key ~= "_aither_is_cancelled" then
            error("Unsupported retrieve option: " .. tostring(key), 3)
        end
    end
    if options.min_score ~= nil
        and not Validation.is_finite_number(options.min_score) then
        error("Retrieval options.min_score must be a finite number", 3)
    end
    return {
        limit = options.limit,
        filter = validate_metadata_filter(options.filter),
        min_score = options.min_score
    }
end

local function validate_index_options(options)
    if options == nil then
        return { embedding_batch_size = DEFAULT_EMBEDDING_BATCH_SIZE }
    end
    if type(options) ~= "table" then
        error("Index options must be a table", 3)
    end
    for key in pairs(options) do
        if key ~= "chunking" and key ~= "embedding_batch_size"
            and key ~= "_aither_cancel_token"
            and key ~= "_aither_is_cancelled" then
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

-- Merge reserved cancellation options carried on a public options table
-- into the operation context. SDKs pass the token this way; the service
-- and scheduler pass a predicate through the context instead.
local function context_with_options(context, options)
    if type(options) ~= "table"
        or (options._aither_cancel_token == nil
            and options._aither_is_cancelled == nil) then
        return context
    end
    local merged = {}
    for key, value in pairs(context or {}) do
        merged[key] = value
    end
    if merged.cancel_token == nil then
        merged.cancel_token = options._aither_cancel_token
    end
    if merged.is_cancelled == nil then
        merged.is_cancelled = options._aither_is_cancelled
    end
    return merged
end

local function store_name(config)
    local name = Observability.provider_identity(config.vector_store)
    if name == "unknown" then
        return "VectorStore"
    end
    return name
end

-- Call options for one VectorStore operation: timeouts, the reserved
-- cancellation keys, and the worker transport when the store declares
-- it can run on one. The native token is withheld on the worker
-- transport, which owns cancellation through the execution and rejects
-- token-bearing requests; the predicate still checks between stages.
local function store_options(config, context, transport, extra, store)
    local options = {
        timeout = config.timeout,
        total_timeout = config.total_timeout,
        _aither_cancel_token = transport == nil
            and context and context.cancel_token or nil,
        _aither_is_cancelled = context and context.is_cancelled
            or (type(transport) == "table"
                and transport.is_cancelled or nil)
    }
    store = store or config.vector_store
    if transport ~= nil and type(store) == "table"
        and store.supports_worker_transport == true then
        options._aither_transport = transport
    end
    for key, value in pairs(extra or {}) do
        options[key] = value
    end
    return options
end

local function check_cancelled(config, context, operation, fields)
    local merged = { operation = operation }
    for key, value in pairs(fields or {}) do
        merged[key] = value
    end
    Cancellation.check_context(context, store_name(config), merged)
end

-- Byte length of the UTF-8 character starting at position, or 1
-- when the byte does not start a well-formed character (invalid or
-- truncated input keeps byte-at-a-time behavior instead of merging
-- unrelated bytes into one chunk).
local function utf8_char_length(text, position)
    local byte = text:byte(position)
    if not byte or byte < 128 then
        return 1
    end
    local length
    if byte >= 194 and byte < 224 then
        length = 2
    elseif byte >= 224 and byte < 240 then
        length = 3
    elseif byte >= 240 and byte < 245 then
        length = 4
    else
        return 1
    end
    for offset = 1, length - 1 do
        local continuation = text:byte(position + offset)
        if not continuation
            or continuation < 128 or continuation >= 192 then
            return 1
        end
    end
    return length
end

local function is_continuation_byte(text, position)
    local byte = text:byte(position)
    return byte ~= nil and byte >= 128 and byte < 192
end

-- Split on byte offsets without cutting a UTF-8 character, and
-- prefer the last whitespace boundary in the second half of the
-- window. max_chars is a byte window, but a window smaller than
-- the first character (max_chars = 1 over a two-byte character)
-- still emits that whole character: a chunk is never a partial
-- character, even when it exceeds the window. The overlap start
-- likewise advances to the next character boundary instead of
-- landing inside the overlapped character.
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
        local first_char_finish =
            start + utf8_char_length(text, start) - 1
        if finish < first_char_finish then
            finish = math.min(first_char_finish, length)
        elseif finish < length then
            while finish > start
                and is_continuation_byte(text, finish + 1) do
                finish = finish - 1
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
        while start <= finish and is_continuation_byte(text, start) do
            start = start + 1
        end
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

local DIMENSION_GUIDE = "; if the embedding model changed, run "
    .. "embedding_index_status and reindex_embeddings, configuring a "
    .. "store with matching dimensions when the store is fixed-size"

-- Only the dimension-mismatch phrasing the built-in stores actually
-- raise maps to dimension_mismatch. A bare "dimension" substring would
-- also classify unrelated failures (a dimension lookup outage, a
-- document ID containing the word) as a model migration problem.
local DIMENSION_MISMATCH_PHRASES = {
    "different dimensions",
    "different embedding dimension",
    "invalid dimension",
    "dimension does not match",
    "dimensions do not match",
    "match the configured dimensions",
    "with the configured dimensions"
}

local function dimension_mismatch_code(message)
    local lowered = message:lower()
    for _, phrase in ipairs(DIMENSION_MISMATCH_PHRASES) do
        if lowered:find(phrase, 1, true) then
            return "dimension_mismatch"
        end
    end
    return nil
end

local function store_error_code(failure)
    if Errors.is(failure, "vector_store")
        and failure.code == "dimension_mismatch" then
        return "dimension_mismatch"
    end
    return dimension_mismatch_code(tostring(failure))
end

local function upsert_embeddings(
    config, normalized_documents, embeddings, context, transport
)
    local count = #normalized_documents
    local expected_dimensions = embeddings[1].dimensions
    local expected_model = embeddings[1].model
    local entries = {}
    for index = 1, count do
        local embedding = embeddings[index]
        if embedding.dimensions ~= expected_dimensions
            or embedding.model ~= expected_model then
            error("Embedding provider returned inconsistent models "
                .. "or dimensions in batch", 2)
        end
        entries[index] = {
            document = normalized_documents[index],
            vector = embedding.vector,
            model = embedding.model,
            dimensions = embedding.dimensions
        }
    end

    local vector_store = require_vector_store(config)
    check_cancelled(config, context, "upsert")
    local ok, success, failure = pcall(
        vector_store.upsert, vector_store, entries,
        store_options(config, context, transport))
    if not ok then
        if Errors.is(success, "cancelled") then
            error(success, 0)
        end
        local message = tostring(success)
        local code = store_error_code(success)
        if code then
            message = message .. DIMENSION_GUIDE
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
                .. (code == "dimension_mismatch" and DIMENSION_GUIDE or "")
        }), 2)
    end
    -- No check after the write: the batch is persisted even when
    -- cancellation landed during it, and the caller counts it before
    -- its next check so the partial progress it reports is exact.
    return count
end

local function validate_search_results(results, limit, min_score)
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

        -- Stored documents legitimately carry reserved metadata
        -- (chunk stamps, memory namespace); only indexing input
        -- is barred from setting it.
        local document = validate_document(result.document, index, true)
        local score = result.score
        if not Validation.is_finite_number(score) then
            error("VectorStore result score at index " .. index .. " must be finite", 3)
        end
        -- min_score is inclusive: a score equal to the threshold is
        -- kept. A store that declared supports_min_score but still
        -- returns a result below it violated the contract; fail
        -- explicitly instead of silently filtering or passing it on.
        if min_score ~= nil and score < min_score then
            error("VectorStore returned a result with score " .. score
                .. " below the requested min_score " .. min_score
                .. " despite declaring supports_min_score", 3)
        end

        normalized[index] = {
            document = document,
            score = score
        }
    end

    return normalized
end

-- Capability checks run before the embedding call so an unsupported
-- filter or min_score fails without spending a provider request.
local function require_retrieve_support(config, options)
    local vector_store = require_vector_store(config)
    if options.filter
        and vector_store.supports_metadata_filter ~= true then
        error("Configured VectorStore does not support metadata filters", 3)
    end
    if options.min_score ~= nil
        and vector_store.supports_min_score ~= true then
        error("Configured VectorStore does not support min_score; "
            .. "declare supports_min_score = true only when search "
            .. "honors options.min_score in the store's own score scale", 3)
    end
    return vector_store
end

local function retrieve_with_embedding(
    config, embedding, options, context, transport
)
    local vector_store = require_retrieve_support(config, options)
    check_cancelled(config, context, "search")
    local ok, results = pcall(
        vector_store.search, vector_store, embedding.vector,
        store_options(config, context, transport, {
            limit = options.limit,
            filter = options.filter,
            min_score = options.min_score,
            model = embedding.model,
            dimensions = embedding.dimensions
        }))
    if not ok then
        if Errors.is(results, "cancelled") then
            error(results, 0)
        end
        local message = tostring(results)
        local code = store_error_code(results)
        if code then
            message = message .. DIMENSION_GUIDE
        end
        error(Errors.new("vector_store", {
            operation = "search",
            code = code,
            message = message
        }), 0)
    end
    check_cancelled(config, context, "search")
    return validate_search_results(results, options.limit, options.min_score)
end

local function cleanup_stale_chunks(
    config, source_documents, indexed_documents, context, transport
)
    local vector_store = require_vector_store(config)
    if type(vector_store.delete_matching) ~= "function" then
        return
    end
    local keep_ids = {}
    for _, document in ipairs(indexed_documents) do
        keep_ids[document.id] = true
    end
    for _, source in ipairs(source_documents) do
        check_cancelled(config, context, "delete_matching")
        local ok, deleted, failure = pcall(
            vector_store.delete_matching, vector_store,
            { aither_source_id = source.id },
            store_options(config, context, transport, {
                exclude_ids = keep_ids
            }))
        if not ok then
            if Errors.is(deleted, "cancelled") then
                error(deleted, 0)
            end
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
        if not Validation.is_non_negative_integer(deleted) then
            error("VectorStore delete_matching must return a valid "
                .. "deleted-document count", 2)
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

local function index_documents_impl(
    config, documents, options, generate_many, context, transport
)
    context = context_with_options(context, options)
    local normalized_documents = validate_documents(
        documents,
        context ~= nil and context.allow_reserved_metadata == true)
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
    -- Indexing is not atomic across batches: batches already upserted
    -- stay indexed when a later batch is cancelled, and stale-chunk
    -- cleanup only runs after every batch succeeds. The cancelled
    -- error therefore carries how much was persisted and whether
    -- cleanup is still pending, instead of leaving the caller to guess.
    local indexed = 0
    local function partial_fields()
        return {
            operation = "index_documents",
            indexed_count = indexed,
            total_count = #expanded,
            cleanup_pending = index_options.chunking ~= nil
        }
    end
    local ok, failure = pcall(function()
        for first = 1, #expanded, batch_size do
            check_cancelled(config, context, "index_documents",
                partial_fields())
            local last = math.min(first + batch_size - 1, #expanded)
            local batch_documents = {}
            local inputs = {}
            for index = first, last do
                batch_documents[#batch_documents + 1] = expanded[index]
                inputs[#inputs + 1] = expanded[index].text
            end
            local embeddings = generate_many(inputs, context)
            upsert_embeddings(
                config, batch_documents, embeddings, context, transport)
            indexed = indexed + #batch_documents
        end
        check_cancelled(config, context, "index_documents",
            partial_fields())
        cleanup_stale_chunks(
            config, normalized_documents, expanded, context, transport)
    end)
    if not ok then
        if Errors.is(failure, "cancelled") then
            for key, value in pairs(partial_fields()) do
                if failure[key] == nil then
                    failure[key] = value
                end
            end
        end
        error(failure, 0)
    end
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
                end, child_context, nil)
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
                end, child_context, transport)
        end,
        function(indexed)
            return { document_count = indexed }
        end)
end

-- Deleting a document ID deletes the document in every form it was
-- indexed: the plain entry under the ID itself and, when the store
-- supports delete_matching, every chunk stamped with that ID as
-- aither_source_id. A chunked source has no entry under its own ID,
-- so deleting only the ID left its chunks searchable. The return
-- value counts requested IDs that had something removed (plain
-- entry, chunks, or both), never chunks, so it stays within the
-- requested ID count. The plain delete still runs for chunked IDs:
-- it removes a plain copy indexed beside the chunks and records
-- the source tombstone. A store without delete_matching cannot
-- have accepted chunked indexing, so its plain delete is complete.
---@param config AitherConfig
---@param document_ids string[]
---@return integer
local function delete_documents_impl(config, document_ids, context, transport)
    local normalized_ids = validate_document_ids(document_ids)
    if #normalized_ids == 0 then
        return 0
    end

    local vector_store = require_vector_store(config)
    if type(vector_store.delete) ~= "function" then
        error("Configured VectorStore does not support document deletion", 2)
    end

    local deleted = 0
    local function call_delete(ids)
        check_cancelled(config, context, "delete",
            { deleted_count = deleted })
        local ok, count, failure = pcall(
            vector_store.delete, vector_store, ids,
            store_options(config, context, transport))
        if not ok then
            if Errors.is(count, "cancelled") then
                if count.deleted_count == nil then
                    count.deleted_count = deleted
                end
                error(count, 0)
            end
            error(Errors.new("vector_store", {
                operation = "delete",
                message = tostring(count)
            }), 0)
        end
        if count == false then
            error(Errors.new("vector_store", {
                operation = "delete",
                message = "VectorStore delete failed"
                    .. (failure ~= nil and ": " .. tostring(failure) or "")
            }), 2)
        end
        if not Validation.is_non_negative_integer(count)
            or count > #ids then
            error("VectorStore delete must return a valid "
                .. "deleted-document count", 2)
        end
        return count
    end

    local chunked_ids = {}
    local plain_ids = {}
    if type(vector_store.delete_matching) == "function" then
        for _, id in ipairs(normalized_ids) do
            check_cancelled(config, context, "delete_matching",
                { deleted_count = deleted })
            local ok, removed, failure = pcall(
                vector_store.delete_matching, vector_store,
                { aither_source_id = id },
                store_options(config, context, transport))
            if not ok then
                if Errors.is(removed, "cancelled") then
                    if removed.deleted_count == nil then
                        removed.deleted_count = deleted
                    end
                    error(removed, 0)
                end
                error(Errors.new("vector_store", {
                    operation = "delete_matching",
                    message = tostring(removed)
                }), 0)
            end
            if removed == false then
                error(Errors.new("vector_store", {
                    operation = "delete_matching",
                    message = "VectorStore delete_matching failed"
                        .. (failure ~= nil
                            and ": " .. tostring(failure) or "")
                }), 2)
            end
            if not Validation.is_non_negative_integer(removed) then
                error("VectorStore delete_matching must return a valid "
                    .. "deleted-document count", 2)
            end
            if removed > 0 then
                chunked_ids[#chunked_ids + 1] = id
                deleted = deleted + 1
            else
                plain_ids[#plain_ids + 1] = id
            end
        end
    else
        plain_ids = normalized_ids
    end

    if #plain_ids > 0 then
        deleted = deleted + call_delete(plain_ids)
    end
    -- Chunked IDs are deleted one by one so a plain copy beside the
    -- chunks is removed without double counting the ID.
    for _, id in ipairs(chunked_ids) do
        call_delete({ id })
    end
    check_cancelled(config, context, "delete",
        { deleted_count = deleted })
    return deleted
end

function Retrieval.delete_documents(config, document_ids, context)
    return observed(
        config, context, "delete_documents", document_ids,
        function(child_context)
            return delete_documents_impl(
                config, document_ids, child_context, nil)
        end,
        function(deleted)
            return { document_count = deleted }
        end)
end

---@param config AitherConfig
---@param document_ids string[]
---@param transport AitherTransport
---@return integer
function Retrieval.delete_documents_async(
    config, document_ids, transport, context
)
    return observed(
        config, context, "delete_documents", document_ids,
        function(child_context)
            return delete_documents_impl(
                config, document_ids, child_context, transport)
        end,
        function(deleted)
            return { document_count = deleted }
        end)
end

-- Prune tombstones older than the store retention window. Built-in
-- stores also prune opportunistically on writes; this is the explicit
-- operator path, and the backfill path for tombstones recorded before
-- timestamps existed, which gain a deletion time instead of being
-- dropped. A custom store without prune_tombstones fails explicitly.
local function prune_tombstones_impl(config, options, context, transport)
    if options ~= nil and type(options) ~= "table" then
        error("prune_tombstones options must be a table", 2)
    end
    options = options or {}
    for key in pairs(options) do
        if key ~= "retention_seconds" and key ~= "now_epoch_seconds" then
            error("Unsupported prune_tombstones option: "
                .. tostring(key), 2)
        end
    end
    local vector_store = require_vector_store(config)
    if type(vector_store.prune_tombstones) ~= "function" then
        error(Errors.new("vector_store", {
            operation = "prune_tombstones",
            code = "prune_unsupported",
            message = "Configured VectorStore does not support "
                .. "tombstone pruning"
        }), 0)
    end
    check_cancelled(config, context, "prune_tombstones")
    local store_call_options = store_options(config, context, transport)
    store_call_options.retention_seconds = options.retention_seconds
    store_call_options.now_epoch_seconds = options.now_epoch_seconds
    local ok, result = pcall(
        vector_store.prune_tombstones, vector_store, store_call_options)
    if not ok then
        if Errors.is(result, "cancelled") then
            error(result, 0)
        end
        error(Errors.new("vector_store", {
            operation = "prune_tombstones",
            message = tostring(result)
        }), 0)
    end
    if type(result) ~= "table"
        or not Validation.is_non_negative_integer(result.pruned)
        or not Validation.is_non_negative_integer(result.backfilled) then
        error("VectorStore prune_tombstones must return pruned and "
            .. "backfilled counts", 2)
    end
    check_cancelled(config, context, "prune_tombstones",
        { pruned = result.pruned, backfilled = result.backfilled })
    return { pruned = result.pruned, backfilled = result.backfilled }
end

function Retrieval.prune_tombstones(config, options, context)
    return observed(
        config, context, "prune_tombstones", options,
        function(child_context)
            return prune_tombstones_impl(
                config, options, child_context, nil)
        end,
        function(result)
            return { document_count = result.pruned }
        end)
end

function Retrieval.prune_tombstones_async(config, options, transport, context)
    return observed(
        config, context, "prune_tombstones", options,
        function(child_context)
            return prune_tombstones_impl(
                config, options, child_context, transport)
        end,
        function(result)
            return { document_count = result.pruned }
        end)
end

---@param config AitherConfig
---@param query string
---@param options AitherVectorStoreSearchOptions
---@return AitherVectorSearchResult[]
function Retrieval.retrieve(config, query, options, context)
    local normalized = validate_retrieve_options(options)
    return observed(
        config, context_with_options(context, options), "retrieve", query,
        function(child_context)
            require_retrieve_support(config, normalized)
            local embedding =
                Embeddings.generate(config, query, child_context)
            local results = retrieve_with_embedding(
                config, embedding, normalized, child_context, nil)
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
    local normalized = validate_retrieve_options(options)
    return observed(
        config, context_with_options(context, options), "retrieve", query,
        function(child_context)
            require_retrieve_support(config, normalized)
            local embedding = Embeddings.generate_async(
                config, query, transport, child_context)
            local results = retrieve_with_embedding(
                config, embedding, normalized, child_context, transport)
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

-- Embedding model migration.
--
-- Search filters by the query embedding model and dimensions, so swapping
-- the embedding model orphans every entry indexed with the old model: the
-- entries stay in the store but never match again. The operations below
-- make that state visible (embedding_index_status) and repairable
-- (reindex_embeddings) from the document text and metadata the store
-- already keeps, instead of requiring the host to re-supply every
-- document. Stores opt in with scan_entries; adapters without it fail
-- explicitly rather than reporting an empty index.

local function migration_error(code, operation, message)
    return Errors.new("vector_store", {
        code = code,
        operation = operation,
        message = message
    })
end

local function validate_migration_options(options, allow_delete_stale)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Embedding migration options must be a table", 3)
    end
    for key in pairs(options) do
        if key ~= "source" and key ~= "batch_size"
            and key ~= "model" and key ~= "dimensions"
            and key ~= "_aither_cancel_token"
            and key ~= "_aither_is_cancelled"
            and not (allow_delete_stale and key == "delete_stale") then
            error("Unsupported embedding migration option: "
                .. tostring(key), 3)
        end
    end
    local batch_size = options.batch_size
    if batch_size == nil then
        batch_size = DEFAULT_EMBEDDING_BATCH_SIZE
    end
    if not Validation.is_positive_integer(batch_size) then
        error("Embedding migration batch_size must be a positive integer", 3)
    end
    if (options.model == nil) ~= (options.dimensions == nil) then
        error("Embedding migration model and dimensions must be "
            .. "provided together", 3)
    end
    if options.model ~= nil
        and (not Validation.is_non_empty_string(options.model)
            or not Validation.is_positive_integer(options.dimensions)) then
        error("Embedding migration model must be a non-empty string and "
            .. "dimensions a positive integer", 3)
    end
    if options.delete_stale ~= nil
        and type(options.delete_stale) ~= "boolean" then
        error("Embedding migration delete_stale must be a boolean", 3)
    end
    if options.source ~= nil and type(options.source) ~= "table" then
        error("Embedding migration source must be a VectorStore "
            .. "configuration or instance", 3)
    end
    return {
        source = options.source,
        batch_size = batch_size,
        model = options.model,
        dimensions = options.dimensions,
        delete_stale = options.delete_stale == true
    }
end

local function require_scan_store(store, operation, label)
    if type(store.scan_entries) ~= "function" then
        error(migration_error("scan_unsupported", operation,
            (label or "Configured")
                .. " VectorStore does not support scan_entries, so "
                .. "stored documents cannot be inspected or reindexed; "
                .. "reindex from the source documents with "
                .. "index_documents, or use a VectorStore that implements "
                .. "scan_entries"), 0)
    end
    return store
end

-- A store with queued outbox writes does not reflect every accepted
-- document yet. Scanning it would miss queued entries, and a queued old
-- upsert landing after a reindex would overwrite the migrated entry, so
-- migration refuses until the queue drains.
local function pending_writes(store, operation, label)
    if type(store.status) ~= "function" then
        return 0
    end
    local ok, status = pcall(store.status, store)
    if not ok then
        error(migration_error(nil, operation,
            label .. " VectorStore status failed: " .. tostring(status)), 0)
    end
    if type(status) == "table"
        and type(status.pending) == "number"
        and status.pending > 0 then
        return status.pending
    end
    return 0
end

local function require_no_pending_writes(store, operation, label)
    local pending = pending_writes(store, operation, label)
    if pending > 0 then
        error(migration_error("persistence_pending", operation,
            label .. " VectorStore has " .. pending
                .. " pending outbox writes; call retry_persistence until "
                .. "the queue drains before inspecting or reindexing "
                .. "embeddings"), 0)
    end
end

-- An outbox store accepts a write by queueing it and still returns
-- success, so a migration write is only confirmed once the queue is
-- empty again. Anything still queued is declared, not counted as a
-- migrated or deleted entry.
local function require_writes_confirmed(store, operation, label, detail)
    local pending = pending_writes(store, operation, label)
    if pending > 0 then
        error(migration_error("persistence_pending", operation,
            label .. " VectorStore queued the migration write in its "
                .. "outbox (" .. pending .. " pending writes) instead of "
                .. "confirming it remotely; " .. detail
                .. "; call retry_persistence until the queue drains, "
                .. "then rerun the migration to confirm the result"), 0)
    end
end

local function store_dimensions(store, operation)
    if store.dimensions == nil then
        return nil
    end
    if not Validation.is_positive_integer(store.dimensions) then
        error(migration_error(nil, operation,
            "VectorStore dimensions must be a positive integer when "
                .. "declared"), 0)
    end
    return store.dimensions
end

local function resolve_target_embedding(options, generate_one, context)
    -- An explicit model and dimensions pair is an assertion about the
    -- configured provider, not a substitute for asking it: a stale
    -- assertion would classify entries against a model the provider no
    -- longer returns. The probe always runs and a mismatch fails
    -- before anything is scanned or written.
    local probe = generate_one("aither embedding index probe", context)
    if options.model ~= nil
        and (probe.model ~= options.model
            or probe.dimensions ~= options.dimensions) then
        error(migration_error("embedding_model_mismatch",
            "embedding_migration",
            "Explicit embedding model '" .. options.model .. "' with "
                .. options.dimensions .. " dimensions does not match "
                .. "the configured embedding provider, which returned '"
                .. probe.model .. "' with " .. probe.dimensions
                .. " dimensions; fix the explicit pair or the provider "
                .. "configuration"), 0)
    end
    return { model = probe.model, dimensions = probe.dimensions }
end

local function validate_scanned_entry(entry, operation)
    if type(entry) ~= "table" then
        error(migration_error("stored_entry_invalid", operation,
            "VectorStore scan_entries returned a non-table entry"), 0)
    end
    local document_ok, document = pcall(
        validate_document, entry.document, nil, true)
    if not document_ok then
        local id = type(entry.document) == "table"
            and entry.document.id or nil
        error(migration_error("stored_entry_invalid", operation,
            "Stored document "
                .. (type(id) == "string" and ("'" .. id .. "' ") or "")
                .. "cannot be reindexed from the VectorStore because its "
                .. "stored text or metadata is missing or invalid ("
                .. tostring(document) .. "); reindex it from the source "
                .. "documents with index_documents or delete it"), 0)
    end
    if not Validation.is_non_empty_string(entry.model)
        or not Validation.is_positive_integer(entry.dimensions) then
        error(migration_error("stored_entry_invalid", operation,
            "Stored document '" .. document.id .. "' has no valid "
                .. "embedding model and dimensions recorded, so it cannot "
                .. "be classified as current or stale"), 0)
    end
    return {
        document = document,
        model = entry.model,
        dimensions = entry.dimensions
    }
end

-- Page through scan_entries, validating the adapter contract as it goes:
-- bounded pages, dense entries, no duplicate document IDs across entries
-- and tombstones, and a cursor that always makes progress. A tombstone
-- records an ID deleted from the store, so a source migration can tell
-- "deleted from the target" apart from "never migrated" and skip the ID
-- instead of resurrecting it. A store that violates the contract fails
-- the migration instead of silently skipping or double counting entries.
local function scan_store(
    config, store, batch_size, operation, on_page, context, transport,
    allow_missing
)
    local cursor
    local seen_cursors = {}
    local seen_ids = {}
    local scanned = 0
    while true do
        check_cancelled(config, context, operation)
        local ok, page = pcall(
            store.scan_entries, store,
            store_options(config, context, transport, {
                limit = batch_size,
                cursor = cursor,
                allow_missing = allow_missing or nil
            }, store))
        if not ok then
            if Errors.is(page, "cancelled") then
                error(page, 0)
            end
            error(migration_error(nil, operation,
                "VectorStore scan_entries failed: " .. tostring(page)), 0)
        end
        if type(page) ~= "table" or type(page.entries) ~= "table" then
            error(migration_error("stored_entry_invalid", operation,
                "VectorStore scan_entries must return a table with an "
                    .. "entries array"), 0)
        end
        local is_dense, count = Validation.is_dense_array(page.entries)
        local tombstoned_ids = page.tombstoned_ids
        local tombstone_count = 0
        if tombstoned_ids ~= nil then
            local tombstones_dense
            tombstones_dense, tombstone_count =
                Validation.is_dense_array(tombstoned_ids)
            if not tombstones_dense then
                error(migration_error("stored_entry_invalid", operation,
                    "VectorStore scan_entries returned a non-dense "
                        .. "tombstoned_ids array"), 0)
            end
        else
            tombstoned_ids = {}
        end
        if not is_dense or count + tombstone_count > batch_size then
            error(migration_error("stored_entry_invalid", operation,
                "VectorStore scan_entries returned more entries and "
                    .. "tombstoned IDs than the requested limit or a "
                    .. "non-dense array"), 0)
        end
        local entries = {}
        for index = 1, count do
            local entry = validate_scanned_entry(page.entries[index], operation)
            if seen_ids[entry.document.id] then
                error(migration_error("stored_entry_invalid", operation,
                    "VectorStore scan_entries returned document '"
                        .. entry.document.id .. "' more than once"), 0)
            end
            seen_ids[entry.document.id] = true
            entries[index] = entry
        end
        for index = 1, tombstone_count do
            local id = tombstoned_ids[index]
            if not Validation.is_non_empty_string(id) then
                error(migration_error("stored_entry_invalid", operation,
                    "VectorStore scan_entries returned an invalid "
                        .. "tombstoned ID"), 0)
            end
            if seen_ids[id] then
                error(migration_error("stored_entry_invalid", operation,
                    "VectorStore scan_entries returned document '"
                        .. id .. "' more than once"), 0)
            end
            seen_ids[id] = true
        end
        -- Validate the cursor before handing the page to the caller:
        -- a repeating cursor must fail the scan before this page is
        -- written anywhere, not after.
        local next_cursor = page.next_cursor
        if next_cursor ~= nil
            and (not Validation.is_non_empty_string(next_cursor)
                or count + tombstone_count == 0
                or next_cursor == cursor
                or seen_cursors[next_cursor]) then
            error(migration_error("stored_entry_invalid", operation,
                "VectorStore scan_entries returned a cursor that does "
                    .. "not make progress"), 0)
        end
        scanned = scanned + count
        if count > 0 or tombstone_count > 0 then
            on_page(entries, tombstoned_ids)
        end
        if next_cursor == nil then
            return scanned
        end
        seen_cursors[next_cursor] = true
        cursor = next_cursor
    end
end

local function is_current(entry, target)
    return entry.model == target.model
        and entry.dimensions == target.dimensions
end

local function embedding_index_status_impl(
    config, options, generate_one, context, transport
)
    context = context_with_options(context, options)
    local normalized = validate_migration_options(options, false)
    local target_store = require_vector_store(config)
    local source = normalized.source or target_store
    require_scan_store(source, "embedding_index_status")
    require_no_pending_writes(source, "embedding_index_status", "Source")
    local target = resolve_target_embedding(normalized, generate_one, context)
    local fixed_dimensions = store_dimensions(
        target_store, "embedding_index_status")

    local total = 0
    local matching = 0
    local tombstones = 0
    local groups = {}
    local group_order = {}
    scan_store(config, source, normalized.batch_size,
        "embedding_index_status", function(entries, tombstoned_ids)
            tombstones = tombstones + #tombstoned_ids
            for _, entry in ipairs(entries) do
                total = total + 1
                if is_current(entry, target) then
                    matching = matching + 1
                else
                    local key = entry.model .. "\0" .. entry.dimensions
                    if not groups[key] then
                        groups[key] = {
                            model = entry.model,
                            dimensions = entry.dimensions,
                            count = 0
                        }
                        group_order[#group_order + 1] = groups[key]
                    end
                    groups[key].count = groups[key].count + 1
                end
            end
        end, context, transport)
    table.sort(group_order, function(left, right)
        if left.model == right.model then
            return left.dimensions < right.dimensions
        end
        return left.model < right.model
    end)
    return {
        model = target.model,
        dimensions = target.dimensions,
        total = total,
        matching = matching,
        stale = total - matching,
        tombstones = tombstones,
        -- Marked as an array so an empty group list crosses the SDK
        -- and HTTP boundaries as [] instead of {}.
        stale_models = JSON.array(group_order),
        store_dimensions = fixed_dimensions,
        target_accepts_dimensions = fixed_dimensions == nil
            or fixed_dimensions == target.dimensions
    }
end

local function reindex_embeddings_impl(
    config, options, generate_one, generate_many, context, transport
)
    context = context_with_options(context, options)
    local normalized = validate_migration_options(options, true)
    local target_store = require_vector_store(config)
    local source = normalized.source or target_store
    local from_source = normalized.source ~= nil
    if normalized.delete_stale and not from_source then
        error(migration_error(nil, "reindex_embeddings",
            "delete_stale requires a source VectorStore; in-place "
                .. "reindexing replaces each stale entry under the same "
                .. "document ID, so there is no old copy left to delete"), 0)
    end
    if from_source and source == target_store then
        error(migration_error(nil, "reindex_embeddings",
            "source must be a different VectorStore than the configured "
                .. "one; omit source to reindex in place"), 0)
    end
    require_scan_store(source, "reindex_embeddings")
    if normalized.delete_stale
        and type(source.delete) ~= "function" then
        error(migration_error("delete_unsupported", "reindex_embeddings",
            "delete_stale requires a source VectorStore with delete; "
                .. "reindex without delete_stale and remove the old "
                .. "entries with the store's own tooling"), 0)
    end
    require_no_pending_writes(source, "reindex_embeddings", "Source")
    require_no_pending_writes(target_store, "reindex_embeddings", "Target")
    local target = resolve_target_embedding(normalized, generate_one, context)
    local fixed_dimensions = store_dimensions(
        target_store, "reindex_embeddings")
    if fixed_dimensions ~= nil and fixed_dimensions ~= target.dimensions then
        error(migration_error("dimension_mismatch", "reindex_embeddings",
            "Configured VectorStore is fixed at " .. fixed_dimensions
                .. " dimensions but embedding model '" .. target.model
                .. "' returns " .. target.dimensions .. "; configure a "
                .. "new store with dimensions = " .. target.dimensions
                .. " (a new table_name for PostgreSQL, a new collection "
                .. "for Qdrant), pass the old store as source to "
                .. "reindex_embeddings, and switch the Runtime to the new "
                .. "store after it succeeds"), 0)
    end

    -- Source migration must not overwrite a newer target entry with
    -- the older source copy. Snapshot the target first: an ID already
    -- in the target with different text or metadata is a conflict and
    -- aborts before any write, and an ID already migrated identically
    -- is skipped instead of being re-embedded over itself. An ID
    -- deleted from the target carries a tombstone there, so a rerun
    -- skips it instead of resurrecting the source copy; an explicit
    -- index_documents or upsert of that ID clears the tombstone. A
    -- custom target store that reports no tombstones keeps the old
    -- behavior and a rerun re-adds IDs deleted only from it.
    local target_entries = {}
    local target_tombstones = {}
    if from_source then
        require_scan_store(target_store, "reindex_embeddings", "Target")
        -- A fresh target table or collection does not exist yet and
        -- scans as empty without being created; every other scan of a
        -- missing store fails explicitly.
        scan_store(config, target_store, normalized.batch_size,
            "reindex_embeddings", function(entries, tombstoned_ids)
                for _, entry in ipairs(entries) do
                    target_entries[entry.document.id] = {
                        document_json = JSON.encode(entry.document),
                        model = entry.model,
                        dimensions = entry.dimensions
                    }
                end
                for _, id in ipairs(tombstoned_ids) do
                    target_tombstones[id] = true
                end
            end, context, transport, true)
    end

    -- Preflight the whole source before writing anything: entry and
    -- metadata validation, cursor progress, and target conflicts all
    -- fail here, so a bad entry on a later page cannot leave earlier
    -- pages migrated behind an error that looks like nothing happened.
    scan_store(config, source, normalized.batch_size,
        "reindex_embeddings", function(entries)
            if not from_source then
                return
            end
            for _, entry in ipairs(entries) do
                local existing = target_entries[entry.document.id]
                if existing
                    and existing.document_json
                        ~= JSON.encode(entry.document) then
                    error(migration_error("target_conflict",
                        "reindex_embeddings",
                        "Target VectorStore already holds document '"
                            .. entry.document.id .. "' with different "
                            .. "text or metadata than the source copy; "
                            .. "refusing to overwrite the target entry "
                            .. "with the older source entry and no "
                            .. "entries were written; reconcile the "
                            .. "document or remove it from one store "
                            .. "and rerun"), 0)
                end
            end
        end, context, transport)

    local reindexed = 0
    local skipped_matching = 0
    local skipped_tombstoned = 0
    local migrated_ids = {}
    local deleted_stale = 0

    -- A failure after some batches landed leaves a partially migrated
    -- index that search can already see. Declare that state in the
    -- error instead of letting the caller assume nothing changed.
    local function fail_with_state(failure)
        if Errors.is(failure, "cancelled") then
            failure.operation = "reindex_embeddings"
            failure.reindexed_count = reindexed
            failure.skipped_matching = skipped_matching
            failure.skipped_tombstoned = skipped_tombstoned
            failure.deleted_stale_count = deleted_stale
            failure.delete_stale_pending = normalized.delete_stale
            error(failure, 0)
        end
        local state = "; migration state: " .. reindexed
            .. " entries were reindexed and confirmed in the target "
            .. "before the failure and remain searchable, "
            .. skipped_matching .. " already-current entries were "
            .. "skipped, " .. skipped_tombstoned
            .. " entries deleted from the target were skipped, and "
            .. deleted_stale
            .. " stale source entries were deleted; entries not yet "
            .. "processed keep their previous state, so fix the cause "
            .. "and rerun the migration to resume"
        if Errors.is(failure, "vector_store") then
            error(migration_error(failure.code, "reindex_embeddings",
                tostring(failure) .. state), 0)
        end
        error(migration_error(nil, "reindex_embeddings",
            tostring(failure) .. state), 0)
    end

    -- Like indexing, reindexing is not atomic across batches: batches
    -- already migrated stay migrated when a later batch is cancelled,
    -- and rerunning resumes because migrated entries now match the
    -- target model. The cancelled error carries the confirmed counts.
    local scan_ok, scanned = pcall(scan_store, config, source,
        normalized.batch_size, "reindex_embeddings", function(entries)
            local documents = {}
            local inputs = {}
            for _, entry in ipairs(entries) do
                local existing = from_source
                    and target_entries[entry.document.id] or nil
                if from_source
                    and target_tombstones[entry.document.id] then
                    -- Deleted from the target after an earlier
                    -- migration (or before this one): the tombstone
                    -- is the deletion intent, so the source copy is
                    -- not re-added and delete_stale leaves it alone.
                    skipped_tombstoned = skipped_tombstoned + 1
                elseif existing
                    and existing.model == target.model
                    and existing.dimensions == target.dimensions then
                    -- Already migrated identically (checked in
                    -- preflight); leave the target entry untouched.
                    skipped_matching = skipped_matching + 1
                    if normalized.delete_stale then
                        migrated_ids[entry.document.id] = true
                    end
                elseif from_source or not is_current(entry, target) then
                    documents[#documents + 1] = entry.document
                    inputs[#inputs + 1] = entry.document.text
                else
                    skipped_matching = skipped_matching + 1
                end
            end
            if #documents == 0 then
                return
            end
            local embeddings = generate_many(inputs, context)
            for _, embedding in ipairs(embeddings) do
                if embedding.model ~= target.model
                    or embedding.dimensions ~= target.dimensions then
                    error(migration_error(
                        "embedding_model_mismatch", "reindex_embeddings",
                        "Embedding provider returned model '"
                            .. embedding.model .. "' with "
                            .. embedding.dimensions .. " dimensions during "
                            .. "reindexing, expected '" .. target.model
                            .. "' with " .. target.dimensions .. "; no "
                            .. "entries from this batch were written"), 0)
                end
            end
            upsert_embeddings(
                config, documents, embeddings, context, transport)
            require_writes_confirmed(target_store, "reindex_embeddings",
                "Target", #documents
                    .. " entries from this batch are queued, not "
                    .. "confirmed in the target")
            reindexed = reindexed + #documents
            if normalized.delete_stale then
                for _, document in ipairs(documents) do
                    migrated_ids[document.id] = true
                end
            end
        end, context, transport)
    if not scan_ok then
        fail_with_state(scanned)
    end

    if normalized.delete_stale then
        -- Delete only migrated IDs that are still stale in the source.
        -- If source and target turn out to be the same physical table or
        -- collection, the migrated entries already carry the new model
        -- there and are left alone instead of being deleted.
        local delete_ok, delete_failure = pcall(function()
            require_no_pending_writes(
                target_store, "reindex_embeddings", "Target")
            local stale_ids = {}
            scan_store(config, source, normalized.batch_size,
                "reindex_embeddings", function(entries)
                    for _, entry in ipairs(entries) do
                        if migrated_ids[entry.document.id]
                            and not is_current(entry, target) then
                            stale_ids[#stale_ids + 1] = entry.document.id
                        end
                    end
                end, context, transport)
            for first = 1, #stale_ids, normalized.batch_size do
                local batch = {}
                for index = first,
                    math.min(first + normalized.batch_size - 1, #stale_ids) do
                    batch[#batch + 1] = stale_ids[index]
                end
                check_cancelled(config, context, "reindex_embeddings", {
                    reindexed_count = reindexed,
                    deleted_stale_count = deleted_stale,
                    delete_stale_pending = true
                })
                local ok, deleted, failure = pcall(
                    source.delete, source, batch,
                    store_options(config, context, transport, nil, source))
                if not ok then
                    if Errors.is(deleted, "cancelled") then
                        error(deleted, 0)
                    end
                    error(migration_error(nil, "reindex_embeddings",
                        "Source VectorStore delete failed after migration: "
                            .. tostring(deleted)), 0)
                end
                if deleted == false then
                    error(migration_error(nil, "reindex_embeddings",
                        "Source VectorStore delete failed after migration"
                            .. (failure ~= nil
                                and ": " .. tostring(failure) or "")), 0)
                end
                if not Validation.is_non_negative_integer(deleted)
                    or deleted > #batch then
                    error(migration_error(nil, "reindex_embeddings",
                        "Source VectorStore delete must return a valid "
                            .. "deleted-document count"), 0)
                end
                require_writes_confirmed(source, "reindex_embeddings",
                    "Source", "the stale-entry delete is queued, not "
                        .. "confirmed in the source")
                deleted_stale = deleted_stale + deleted
            end
        end)
        if not delete_ok then
            fail_with_state(delete_failure)
        end
    end

    return {
        model = target.model,
        dimensions = target.dimensions,
        scanned = scanned,
        reindexed = reindexed,
        skipped_matching = skipped_matching,
        skipped_tombstoned = skipped_tombstoned,
        deleted_stale = deleted_stale
    }
end

local function migration_payload(options)
    if type(options) ~= "table" then
        return nil
    end
    -- Source configurations can carry credentials; never put them in
    -- observability payloads.
    return {
        delete_stale = options.delete_stale,
        batch_size = options.batch_size,
        has_source = options.source ~= nil
    }
end

---@param config AitherConfig
---@param options AitherEmbeddingMigrationOptions?
---@return AitherEmbeddingIndexStatus
function Retrieval.embedding_index_status(config, options, context)
    return observed(
        config, context, "embedding_index_status",
        migration_payload(options),
        function(child_context)
            return embedding_index_status_impl(
                config, options, function(input, ctx)
                    return Embeddings.generate(config, input, ctx)
                end, child_context, nil)
        end,
        function(status)
            return {
                model = status.model,
                document_count = status.total
            }
        end)
end

---@param config AitherConfig
---@param options AitherEmbeddingMigrationOptions?
---@param transport AitherTransport
---@return AitherEmbeddingIndexStatus
function Retrieval.embedding_index_status_async(
    config, options, transport, context
)
    return observed(
        config, context, "embedding_index_status",
        migration_payload(options),
        function(child_context)
            return embedding_index_status_impl(
                config, options, function(input, ctx)
                    return Embeddings.generate_async(
                        config, input, transport, ctx)
                end, child_context, transport)
        end,
        function(status)
            return {
                model = status.model,
                document_count = status.total
            }
        end)
end

---@param config AitherConfig
---@param options AitherReindexEmbeddingsOptions?
---@return AitherReindexEmbeddingsResult
function Retrieval.reindex_embeddings(config, options, context)
    return observed(
        config, context, "reindex_embeddings",
        migration_payload(options),
        function(child_context)
            return reindex_embeddings_impl(
                config, options,
                function(input, ctx)
                    return Embeddings.generate(config, input, ctx)
                end,
                function(inputs, ctx)
                    return Embeddings.generate_many(config, inputs, ctx)
                end, child_context, nil)
        end,
        function(result)
            return {
                model = result.model,
                document_count = result.reindexed
            }
        end)
end

---@param config AitherConfig
---@param options AitherReindexEmbeddingsOptions?
---@param transport AitherTransport
---@return AitherReindexEmbeddingsResult
function Retrieval.reindex_embeddings_async(
    config, options, transport, context
)
    return observed(
        config, context, "reindex_embeddings",
        migration_payload(options),
        function(child_context)
            return reindex_embeddings_impl(
                config, options,
                function(input, ctx)
                    return Embeddings.generate_async(
                        config, input, transport, ctx)
                end,
                function(inputs, ctx)
                    return Embeddings.generate_many_async(
                        config, inputs, transport, ctx)
                end, child_context, transport)
        end,
        function(result)
            return {
                model = result.model,
                document_count = result.reindexed
            }
        end)
end


return Retrieval
