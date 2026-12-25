local HTTP = require("aither.protocols.http")
local HTTPRequest = require("aither.protocols.http.request")
local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")
local MetadataFilter = require("aither.providers.commons.metadata_filter")
local Cancellation = require("aither.transport.cancellation")
local TombstoneRetention = require(
    "aither.providers.commons.tombstone_retention")

local QdrantVectorStore = {}
local DEFAULT_BASE_URL = "http://127.0.0.1:6333"
local DEFAULT_TIMEOUT = 5
local DEFAULT_MAX_RESPONSE_BYTES = 16 * 1024 * 1024
local UUID_NAMESPACE_DNS = "6ba7b8109dad11d180b400c04fd430c8"

local function validate_dense_array(value, label)
    if type(value) ~= "table" then
        error(label .. " must be a dense array", 3)
    end
    local is_dense, length = Validation.is_dense_array(value)
    if not is_dense then
        error(label .. " must be a dense array", 3)
    end
    return length
end

local function validate_vector(vector, dimensions)
    if type(vector) ~= "table" then
        error("Qdrant VectorStore vector has an invalid dimension", 3)
    end
    local is_dense, vector_dimensions = Validation.is_dense_array(vector)
    if not is_dense or vector_dimensions ~= dimensions then
        error("Qdrant VectorStore vector has an invalid dimension", 3)
    end
    local magnitude_squared = 0
    for index = 1, dimensions do
        local value = vector[index]
        if not Validation.is_finite_number(value) then
            error("Qdrant VectorStore vector must be a dense finite numeric array", 3)
        end
        magnitude_squared = magnitude_squared + value * value
    end
    if not Validation.is_finite_number(magnitude_squared) or magnitude_squared == 0 then
        error("Qdrant VectorStore cosine vectors must have a finite non-zero magnitude", 3)
    end
end

local function validate_document(document)
    if type(document) ~= "table"
        or not Validation.is_non_empty_string(document.id)
        or not Validation.is_non_empty_string(document.text) then
        error("Qdrant VectorStore requires a document with non-empty id and text", 3)
    end
    if document.metadata ~= nil and type(document.metadata) ~= "table" then
        error("Qdrant VectorStore document metadata must be a table", 3)
    end
    return document.metadata or {}
end

local function normalize_base_url(value)
    if type(value) ~= "string" or not value:match("^https?://[^%s]+$")
        or value:find("[?#]") then
        error("Qdrant base_url must be an HTTP or HTTPS URL without a query or fragment", 3)
    end
    local target = HTTPRequest.parse_url(value)
    return value:gsub("/+$", ""), target
end

local function is_loopback(host)
    return host == "localhost" or host == "127.0.0.1" or host == "::1"
end

local function validate_timeout(value, fallback, label)
    if value == nil then
        value = fallback
    end
    if not Validation.is_finite_positive_number(value) then
        error(label .. " must be a finite positive number", 3)
    end
    local milliseconds = math.ceil(value * 1000)
    if milliseconds > 4294967295 then
        error(label .. " exceeds the transport timeout limit", 3)
    end
    return milliseconds
end

local function new_operation_context(store, call_options)
    if call_options == nil then
        call_options = {}
    end
    if type(call_options) ~= "table" then
        error("Qdrant operation options must be a table", 3)
    end
    local fallback_timeout = store.timeout or DEFAULT_TIMEOUT
    local timeout_ms = validate_timeout(
        call_options.timeout,
        fallback_timeout,
        "Qdrant timeout"
    )
    local total_timeout_ms = validate_timeout(
        call_options.total_timeout,
        call_options.timeout or store.total_timeout or fallback_timeout,
        "Qdrant total_timeout"
    )
    if type(store.transport.monotonic_ms) ~= "function" then
        error("Qdrant transport must provide monotonic_ms", 3)
    end
    local started_at_ms = store.transport.monotonic_ms()
    if not Validation.is_finite_number(started_at_ms) then
        error("Qdrant transport returned an invalid monotonic timestamp", 3)
    end
    return {
        timeout_ms = timeout_ms,
        deadline_ms = started_at_ms + total_timeout_ms,
        cancel_token = call_options._aither_cancel_token,
        is_cancelled = call_options._aither_is_cancelled,
        -- On the worker transport the request runs through the pool, so
        -- an execution cancel or client disconnect interrupts it; on
        -- the native transport the cancel token closes the socket.
        transport = call_options._aither_transport
    }
end

local function namespace_bytes()
    return (UUID_NAMESPACE_DNS:gsub("..", function(pair)
        return string.char(tonumber(pair, 16))
    end))
end

-- SHA-1 exists here only for the UUIDv5 name mapping below, never for
-- security. The input is the 16-byte namespace plus one document ID, so
-- a pure Lua implementation costs nothing measurable and the store needs
-- no optional Lua package and no specific transport to derive point IDs.
local function rotate_left(value, bits)
    return ((value << bits) | (value >> (32 - bits))) & 0xffffffff
end

local function sha1(message)
    local length = #message
    local padded = message .. "\128"
        .. string.rep("\0", (55 - length) % 64)
        .. string.pack(">I8", length * 8)

    local h0, h1, h2, h3, h4 =
        0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0
    local words = {}
    for block = 1, #padded, 64 do
        for index = 0, 15 do
            words[index] = string.unpack(">I4", padded, block + index * 4)
        end
        for index = 16, 79 do
            words[index] = rotate_left(
                words[index - 3] ~ words[index - 8]
                    ~ words[index - 14] ~ words[index - 16],
                1
            )
        end

        local a, b, c, d, e = h0, h1, h2, h3, h4
        for index = 0, 79 do
            local f, k
            if index < 20 then
                f = (b & c) | (~b & d)
                k = 0x5a827999
            elseif index < 40 then
                f = b ~ c ~ d
                k = 0x6ed9eba1
            elseif index < 60 then
                f = (b & c) | (b & d) | (c & d)
                k = 0x8f1bbcdc
            else
                f = b ~ c ~ d
                k = 0xca62c1d6
            end
            local temporary = (rotate_left(a, 5) + f + e + k
                + words[index]) & 0xffffffff
            e = d
            d = c
            c = rotate_left(b, 30)
            b = a
            a = temporary
        end

        h0 = (h0 + a) & 0xffffffff
        h1 = (h1 + b) & 0xffffffff
        h2 = (h2 + c) & 0xffffffff
        h3 = (h3 + d) & 0xffffffff
        h4 = (h4 + e) & 0xffffffff
    end

    return string.pack(">I4I4I4I4I4", h0, h1, h2, h3, h4)
end

local function uuid_v5(value)
    local hash = sha1(namespace_bytes() .. value)

    local bytes = {}
    local hexadecimal = {}
    for index = 1, 16 do
        bytes[index] = string.byte(hash, index)
    end
    bytes[7] = bytes[7] % 16 + 80
    bytes[9] = bytes[9] % 64 + 128
    for index, byte in ipairs(bytes) do
        hexadecimal[index] = string.format("%02x", byte)
    end

    local compact = table.concat(hexadecimal)
    return compact:sub(1, 8) .. "-" .. compact:sub(9, 12)
        .. "-" .. compact:sub(13, 16) .. "-" .. compact:sub(17, 20)
        .. "-" .. compact:sub(21, 32)
end

local function decode_error_detail(body)
    local decoded_ok, decoded = pcall(JSON.decode, body)
    if decoded_ok and type(decoded) == "table" then
        local status = decoded.status
        if type(status) == "table" and type(status.error) == "string" then
            return status.error
        end
        if type(decoded.error) == "string" then
            return decoded.error
        end
    end
    if type(body) == "string" and body ~= "" then
        return body:sub(1, 512)
    end
    return "empty response body"
end

local function request_json(store, method, path, payload, context, allowed_statuses)
    Cancellation.check({
        _aither_cancel_token = context.cancel_token,
        _aither_is_cancelled = context.is_cancelled
    }, "Qdrant VectorStore")
    local remaining_ms = context.deadline_ms - store.transport.monotonic_ms()
    if remaining_ms <= 0 then
        error("Qdrant operation exceeded total_timeout", 3)
    end
    local total_timeout_ms = math.max(1, math.ceil(remaining_ms))
    local timeout_ms = math.min(context.timeout_ms, total_timeout_ms)
    local headers = {
        ["Content-Type"] = "application/json"
    }
    if store.api_key then
        headers["api-key"] = store.api_key
    end

    local request_ok, response = pcall(HTTP.request,
        context.transport or store.transport,
        store.base_url .. path,
        method,
        headers,
        payload == nil and "" or JSON.encode(payload),
        {
            timeout_ms = timeout_ms,
            total_timeout_ms = total_timeout_ms,
            cancel_token = context.transport == nil
                and context.cancel_token or nil,
            max_response_bytes = store.max_response_bytes
        }
    )
    if not request_ok then
        if Cancellation.is_cancelled({
            _aither_cancel_token = context.cancel_token,
            _aither_is_cancelled = context.is_cancelled
        }) then
            error(Cancellation.error("Qdrant VectorStore"), 0)
        end
        error(response, 0)
    end
    if response.status < 200 or response.status >= 300 then
        if allowed_statuses and allowed_statuses[response.status] then
            return nil, response.status
        end
        error(
            "Qdrant API returned HTTP " .. response.status .. ": "
                .. decode_error_detail(response.body),
            3
        )
    end

    local decoded_ok, decoded = pcall(JSON.decode, response.body)
    if not decoded_ok then
        error("Qdrant API returned invalid JSON: " .. tostring(decoded), 3)
    end
    if type(decoded) ~= "table" then
        error("Qdrant API returned an invalid JSON object", 3)
    end
    return decoded, response.status
end

local function ensure_collection(store, context, create_missing,
    allow_missing)
    if store.collection_ready then
        return
    end

    local collection_path = "/collections/" .. store.collection
    local result, status = request_json(
        store,
        "GET",
        collection_path,
        nil,
        context,
        { [404] = true }
    )
    if status == 404 and create_missing == false then
        if allow_missing then
            return false
        end
        -- A scan is a read: reporting on a collection that was never
        -- created must not create it as a side effect.
        error("Qdrant collection '" .. store.collection
            .. "' does not exist; scan_entries does not create "
            .. "collections, so index documents first or check the "
            .. "configured collection name", 2)
    end
    if status == 404 then
        request_json(
            store,
            "PUT",
            collection_path,
            {
                vectors = {
                    size = store.dimensions,
                    distance = "Cosine"
                }
            },
            context,
            { [409] = true }
        )
        result = request_json(store, "GET", collection_path, nil, context)
    end

    local config = result and result.result and result.result.config
    local params = config and config.params
    local vectors = params and params.vectors
    if type(vectors) ~= "table"
        or vectors.size ~= store.dimensions
        or vectors.distance ~= "Cosine" then
        error(
            "Qdrant collection must use one unnamed cosine vector with the configured dimensions",
            2
        )
    end
    -- Payload indexes for the tombstone prune filter. Created on
    -- every ensure so collections created before pruning existed
    -- gain them too; Qdrant accepts re-creating an existing index.
    request_json(
        store, "PUT", collection_path .. "/index?wait=true",
        { field_name = "aither_tombstone", field_schema = "bool" },
        context)
    request_json(
        store, "PUT", collection_path .. "/index?wait=true",
        {
            field_name = "aither_tombstone_deleted_at",
            field_schema = "float"
        },
        context)
    store.collection_ready = true
end

local function point_payload(entry, metadata)
    return {
        aither_document_id = entry.document.id,
        document_text = entry.document.text,
        metadata = metadata,
        embedding_model = entry.model,
        dimensions = entry.dimensions
    }
end

-- A tombstone replaces the document point under the same point ID:
-- the ID stays recorded as deleted, so a source migration rerun skips
-- it instead of resurrecting the source copy, and an explicit upsert
-- overwrites the tombstone point and clears it. The vector is a unit
-- vector because the collection fixes one size; search filters
-- tombstones out and scan_entries reports them as tombstoned IDs.
local function tombstone_point(store, document_id, deleted_at)
    local vector = {}
    for index = 1, store.dimensions do
        vector[index] = index == 1 and 1 or 0
    end
    return {
        id = uuid_v5(document_id),
        vector = vector,
        payload = {
            aither_document_id = document_id,
            aither_tombstone = true,
            aither_tombstone_deleted_at = deleted_at
                or (store.clock and store.clock() or os.time())
        }
    }
end

local function is_tombstone_payload(payload)
    return type(payload) == "table"
        and payload.aither_tombstone == true
end

local TOMBSTONE_BATCH_SIZE = 256

function QdrantVectorStore.new(options)
    if type(options) ~= "table" then
        error("Qdrant VectorStore options must be a table", 2)
    end
    if type(options.collection) ~= "string"
        or not options.collection:match("^[A-Za-z0-9_-]+$") then
        error("Qdrant collection must contain only letters, digits, underscores, and hyphens", 2)
    end
    if not Validation.is_positive_integer(options.dimensions) then
        error("Qdrant VectorStore dimensions must be a positive integer", 2)
    end
    if options.dimensions > 65536 then
        error("Qdrant VectorStore dimensions must not exceed 65536", 2)
    end

    local base_url, target = normalize_base_url(options.base_url or DEFAULT_BASE_URL)
    if options.api_key ~= nil
        and not Validation.is_non_empty_string(options.api_key) then
        error("Qdrant api_key must be a non-empty string when provided", 2)
    end
    if options.api_key and target.scheme ~= "https" and not is_loopback(target.host) then
        error("Qdrant api_key requires HTTPS unless the base_url is loopback", 2)
    end
    if options.timeout ~= nil then
        validate_timeout(options.timeout, DEFAULT_TIMEOUT, "Qdrant timeout")
    end
    if options.total_timeout ~= nil then
        validate_timeout(
            options.total_timeout,
            options.timeout or DEFAULT_TIMEOUT,
            "Qdrant total_timeout"
        )
    end
    local max_response_bytes = options.max_response_bytes
        or DEFAULT_MAX_RESPONSE_BYTES
    if not Validation.is_positive_integer(max_response_bytes) then
        error("Qdrant max_response_bytes must be a positive integer", 2)
    end
    -- Exact search skips the HNSW index and scores every point the
    -- filter admits (Qdrant params.exact). It is off by default, so
    -- existing configurations keep approximate search; hosts enable it
    -- for small collections or when a ranking must be reproducible
    -- ground truth rather than an ANN approximation.
    if options.exact_search ~= nil
        and type(options.exact_search) ~= "boolean" then
        error("Qdrant exact_search must be a boolean when provided", 2)
    end
    local tombstone_retention = TombstoneRetention.validate_retention(
        options.tombstone_retention_seconds, "Qdrant VectorStore")
    if options.clock ~= nil and type(options.clock) ~= "function" then
        error("Qdrant VectorStore clock must be a function", 2)
    end

    local store = {
        base_url = base_url,
        collection = options.collection,
        dimensions = options.dimensions,
        exact_search = options.exact_search == true,
        api_key = options.api_key,
        timeout = options.timeout,
        total_timeout = options.total_timeout,
        max_response_bytes = max_response_bytes,
        tombstone_retention_seconds = tombstone_retention,
        clock = options.clock,
        transport = options.transport or require("aither.transport.native"),
        collection_ready = false
    }
    if type(store.transport) ~= "table" then
        error("Qdrant VectorStore requires a transport module", 2)
    end

    local provider = {
        supports_metadata_filter = true,
        supports_worker_transport = true,
        supports_min_score = true,
        dimensions = store.dimensions,
        tombstone_retention_seconds = store.tombstone_retention_seconds,
        exact_search = store.exact_search
    }
    local points_path = "/collections/" .. store.collection .. "/points"

    -- Scroll every tombstone point, delete the ones older than the
    -- retention window, and backfill a deletion time onto tombstones
    -- recorded before timestamps existed instead of dropping them.
    local function prune_tombstones(context, retention, now)
        local cutoff = now - retention
        local expired_point_ids = {}
        local backfill_ids = {}
        local offset
        local seen_offsets = {}
        while true do
            local result = request_json(
                store,
                "POST",
                points_path .. "/scroll",
                {
                    limit = 256,
                    offset = offset,
                    with_payload = true,
                    with_vector = false,
                    filter = {
                        must = {
                            {
                                key = "aither_tombstone",
                                match = { value = true }
                            }
                        }
                    }
                },
                context
            )
            local points = result.result and result.result.points
            if type(points) ~= "table" then
                error("Qdrant API returned invalid scroll results", 2)
            end
            for _, point in ipairs(points) do
                local payload = point.payload
                if not is_tombstone_payload(payload)
                    or not Validation.is_non_empty_string(
                        payload.aither_document_id)
                    or not Validation.is_non_empty_string(point.id) then
                    error("Qdrant API returned an invalid tombstone point", 2)
                end
                local deleted_at = payload.aither_tombstone_deleted_at
                if not Validation.is_finite_number(deleted_at) then
                    backfill_ids[#backfill_ids + 1] = point.id
                elseif deleted_at <= cutoff then
                    expired_point_ids[#expired_point_ids + 1] = point.id
                end
            end
            offset = result.result.next_page_offset
            if offset == JSON.null then
                offset = nil
            end
            if offset == nil then
                break
            end
            if not Validation.is_non_empty_string(offset)
                or seen_offsets[offset] then
                error("Qdrant API returned an invalid scroll cursor", 2)
            end
            seen_offsets[offset] = true
        end
        for first = 1, #expired_point_ids, TOMBSTONE_BATCH_SIZE do
            local point_ids = {}
            for index = first, math.min(
                first + TOMBSTONE_BATCH_SIZE - 1,
                #expired_point_ids) do
                point_ids[#point_ids + 1] = expired_point_ids[index]
            end
            -- Conditional on the point still being an expired
            -- tombstone: an upsert between the scroll and this
            -- delete revives the ID under the same point ID, and
            -- deleting by ID alone would remove the live document.
            request_json(
                store,
                "POST",
                points_path .. "/delete?wait=true",
                {
                    filter = {
                        must = {
                            { has_id = point_ids },
                            {
                                key = "aither_tombstone",
                                match = { value = true }
                            },
                            {
                                key = "aither_tombstone_deleted_at",
                                range = { lte = cutoff }
                            }
                        }
                    }
                },
                context
            )
        end
        for first = 1, #backfill_ids, TOMBSTONE_BATCH_SIZE do
            local point_ids = {}
            for index = first, math.min(
                first + TOMBSTONE_BATCH_SIZE - 1, #backfill_ids) do
                point_ids[#point_ids + 1] = backfill_ids[index]
            end
            -- Set only the timestamp, conditional on the point
            -- still being a tombstone without one, so a document
            -- revived since the scroll is never overwritten.
            request_json(
                store,
                "PUT",
                points_path .. "/payload?wait=true",
                {
                    payload = {
                        aither_tombstone_deleted_at = now
                    },
                    filter = {
                        must = {
                            { has_id = point_ids },
                            {
                                key = "aither_tombstone",
                                match = { value = true }
                            },
                            {
                                is_empty = {
                                    key = "aither_tombstone_deleted_at"
                                }
                            }
                        }
                    }
                },
                context
            )
        end
        store.last_tombstone_prune_at = now
        return {
            pruned = #expired_point_ids,
            backfilled = #backfill_ids
        }
    end

    -- Opportunistic pruning on writes, throttled per store instance.
    local function prune_expired_tombstones(context)
        local now = store.clock and store.clock() or os.time()
        if store.last_tombstone_prune_at ~= nil
            and now - store.last_tombstone_prune_at
                < TombstoneRetention.PRUNE_INTERVAL_SECONDS then
            return
        end
        prune_tombstones(
            context, store.tombstone_retention_seconds, now)
    end

    function provider:upsert(entries, call_options)
        local count = validate_dense_array(entries, "Qdrant VectorStore entries")
        if count == 0 then
            return true
        end

        local points = {}
        local seen_ids = {}
        for index = 1, count do
            local entry = entries[index]
            if type(entry) ~= "table"
                or not Validation.is_non_empty_string(entry.model)
                or entry.dimensions ~= store.dimensions then
                error(
                    "Qdrant VectorStore entry must include a model and match the configured dimensions",
                    2
                )
            end
            validate_vector(entry.vector, store.dimensions)
            local metadata = validate_document(entry.document)
            local document_id = entry.document.id
            if seen_ids[document_id] then
                error(
                    "Qdrant VectorStore entries contain duplicate document id '"
                        .. document_id .. "'",
                    2
                )
            end
            seen_ids[document_id] = true
            points[index] = {
                id = uuid_v5(document_id),
                vector = entry.vector,
                payload = point_payload(entry, metadata)
            }
        end

        local context = new_operation_context(store, call_options)
        ensure_collection(store, context)
        prune_expired_tombstones(context)
        request_json(
            store,
            "PUT",
            points_path .. "?wait=true",
            { points = points },
            context
        )
        return true
    end

    function provider:search(vector, call_options)
        if type(call_options) ~= "table"
            or not Validation.is_positive_integer(call_options.limit) then
            error("Qdrant VectorStore search limit must be a positive integer", 2)
        end
        validate_vector(vector, store.dimensions)
        if call_options.model ~= nil
            and not Validation.is_non_empty_string(call_options.model) then
            error("Qdrant VectorStore search model must be a non-empty string", 2)
        end
        if call_options.dimensions ~= nil
            and call_options.dimensions ~= store.dimensions then
            error("Qdrant VectorStore query dimensions do not match the collection", 2)
        end

        if call_options.min_score ~= nil
            and not Validation.is_finite_number(call_options.min_score) then
            error("Qdrant VectorStore min_score must be a finite number", 2)
        end
        local metadata_filter = MetadataFilter.validate(
            call_options.filter, "Qdrant VectorStore")
        local context = new_operation_context(store, call_options)
        ensure_collection(store, context)
        local must = {}
        if call_options.model then
            must[#must + 1] = {
                key = "embedding_model",
                match = { value = call_options.model }
            }
        end
        if metadata_filter then
            local keys = {}
            for key in pairs(metadata_filter) do
                keys[#keys + 1] = key
            end
            table.sort(keys)
            for _, key in ipairs(keys) do
                must[#must + 1] = {
                    key = "metadata." .. key,
                    match = { value = metadata_filter[key] }
                }
            end
        end
        local filter = {
            must = #must > 0 and must or nil,
            must_not = {
                {
                    key = "aither_tombstone",
                    match = { value = true }
                }
            }
        }
        local result = request_json(
            store,
            "POST",
            points_path .. "/query",
            {
                query = vector,
                limit = call_options.limit,
                with_payload = true,
                filter = filter,
                params = store.exact_search
                    and { exact = true } or nil,
                -- Qdrant excludes points scoring below the threshold,
                -- so a score equal to min_score is kept (inclusive)
                -- and the limit applies after the threshold.
                score_threshold = call_options.min_score
            },
            context
        )
        local points = result.result and result.result.points
        if type(points) ~= "table" then
            error("Qdrant API returned invalid search results", 2)
        end

        local results = {}
        for index, point in ipairs(points) do
            local payload = point.payload
            if type(payload) ~= "table"
                or type(payload.aither_document_id) ~= "string"
                or type(payload.document_text) ~= "string"
                or not Validation.is_finite_number(point.score) then
                error("Qdrant API returned an invalid search point", 2)
            end
            local metadata = payload.metadata or {}
            if type(metadata) ~= "table" then
                error("Qdrant API returned invalid document metadata", 2)
            end
            results[index] = {
                document = {
                    id = payload.aither_document_id,
                    text = payload.document_text,
                    metadata = metadata
                },
                score = point.score
            }
        end
        return results
    end

    function provider:delete_matching(filter, call_options)
        local normalized = MetadataFilter.validate(filter, "Qdrant VectorStore")
        if normalized == nil then
            error("Qdrant VectorStore delete_matching requires a filter", 2)
        end
        local must = {}
        local keys = {}
        for key in pairs(normalized) do
            keys[#keys + 1] = key
        end
        table.sort(keys)
        for _, key in ipairs(keys) do
            must[#must + 1] = {
                key = "metadata." .. key,
                match = { value = normalized[key] }
            }
        end
        local delete_filter = {
            must = must,
            must_not = {
                {
                    key = "aither_tombstone",
                    match = { value = true }
                }
            }
        }
        local exclude_ids = {}
        if call_options and type(call_options.exclude_ids) == "table" then
            for id in pairs(call_options.exclude_ids) do
                if Validation.is_non_empty_string(id) then
                    exclude_ids[#exclude_ids + 1] =
                        uuid_v5(id)
                end
            end
        end
        if #exclude_ids > 0 then
            delete_filter.must_not[#delete_filter.must_not + 1] =
                { has_id = exclude_ids }
        end
        local context = new_operation_context(store, call_options)
        ensure_collection(store, context)
        prune_expired_tombstones(context)
        -- Scroll the matched points first: each removed document
        -- leaves a tombstone point under its own ID, which a
        -- delete-by-filter cannot record. Points inserted after the
        -- scroll are not matched, the same quiesce-writers boundary
        -- migration already documents.
        local deleted_ids = {}
        local offset
        local seen_offsets = {}
        while true do
            local result = request_json(
                store,
                "POST",
                points_path .. "/scroll",
                {
                    limit = 256,
                    offset = offset,
                    with_payload = true,
                    with_vector = false,
                    filter = delete_filter
                },
                context
            )
            local points = result.result and result.result.points
            if type(points) ~= "table" then
                error("Qdrant API returned invalid scroll results", 2)
            end
            for _, point in ipairs(points) do
                local payload = point.payload
                if type(payload) ~= "table"
                    or not Validation.is_non_empty_string(
                        payload.aither_document_id)
                    or is_tombstone_payload(payload) then
                    error("Qdrant API returned an invalid scroll point", 2)
                end
                deleted_ids[#deleted_ids + 1] =
                    payload.aither_document_id
            end
            offset = result.result.next_page_offset
            if offset == JSON.null then
                offset = nil
            end
            if offset == nil then
                break
            end
            if not Validation.is_non_empty_string(offset)
                or seen_offsets[offset] then
                error("Qdrant API returned an invalid scroll cursor", 2)
            end
            seen_offsets[offset] = true
        end
        if #deleted_ids == 0 then
            return 0
        end
        for first = 1, #deleted_ids, TOMBSTONE_BATCH_SIZE do
            local points = {}
            for index = first, math.min(
                first + TOMBSTONE_BATCH_SIZE - 1, #deleted_ids) do
                points[#points + 1] =
                    tombstone_point(store, deleted_ids[index])
            end
            request_json(
                store,
                "PUT",
                points_path .. "?wait=true",
                { points = points },
                context
            )
        end
        return #deleted_ids
    end

    function provider:delete(document_ids, call_options)
        local count = validate_dense_array(
            document_ids,
            "Qdrant VectorStore document IDs"
        )
        if count == 0 then
            return 0
        end

        local point_ids = {}
        local seen_ids = {}
        for index = 1, count do
            local document_id = document_ids[index]
            if not Validation.is_non_empty_string(document_id) then
                error("Qdrant VectorStore document ID must be a non-empty string", 2)
            end
            if seen_ids[document_id] then
                error("Qdrant VectorStore document IDs contain a duplicate id", 2)
            end
            seen_ids[document_id] = true
            point_ids[index] = uuid_v5(document_id)
        end

        local context = new_operation_context(store, call_options)
        ensure_collection(store, context)
        prune_expired_tombstones(context)
        -- Count the documents actually present before replacing
        -- every requested point with a tombstone, present or not:
        -- the delete is the intent, and a later source migration
        -- must not re-add the ID.
        local existing = request_json(
            store,
            "POST",
            points_path,
            {
                ids = point_ids,
                with_payload = true,
                with_vector = false
            },
            context
        )
        local existing_points = existing.result
        if type(existing_points) ~= "table" then
            error("Qdrant API returned invalid point results", 2)
        end
        local deleted_count = 0
        for _, point in ipairs(existing_points) do
            if not is_tombstone_payload(point.payload) then
                deleted_count = deleted_count + 1
            end
        end
        if deleted_count > count then
            error("Qdrant API returned an invalid point count", 2)
        end
        for first = 1, count, TOMBSTONE_BATCH_SIZE do
            local points = {}
            for index = first, math.min(
                first + TOMBSTONE_BATCH_SIZE - 1, count) do
                points[#points + 1] =
                    tombstone_point(store, document_ids[index])
            end
            request_json(
                store,
                "PUT",
                points_path .. "?wait=true",
                { points = points },
                context
            )
        end
        return deleted_count
    end

    function provider:scan_entries(call_options)
        if type(call_options) ~= "table"
            or not Validation.is_positive_integer(call_options.limit) then
            error("Qdrant VectorStore scan_entries limit must be a positive integer", 2)
        end
        if call_options.cursor ~= nil
            and not Validation.is_non_empty_string(call_options.cursor) then
            error("Qdrant VectorStore scan_entries cursor must be a non-empty string", 2)
        end
        local context = new_operation_context(store, call_options)
        if ensure_collection(store, context, false,
            call_options.allow_missing == true) == false then
            return { entries = {}, tombstoned_ids = {} }
        end
        local result = request_json(
            store,
            "POST",
            points_path .. "/scroll",
            {
                limit = call_options.limit,
                offset = call_options.cursor,
                with_payload = true,
                with_vector = false
            },
            context
        )
        local points = result.result and result.result.points
        if type(points) ~= "table" then
            error("Qdrant API returned invalid scroll results", 2)
        end
        local entries = {}
        local tombstoned_ids = {}
        for _, point in ipairs(points) do
            local payload = point.payload
            if is_tombstone_payload(payload)
                and Validation.is_non_empty_string(
                    payload.aither_document_id) then
                tombstoned_ids[#tombstoned_ids + 1] =
                    payload.aither_document_id
            else
                if type(payload) ~= "table"
                    or type(payload.aither_document_id) ~= "string"
                    or type(payload.document_text) ~= "string"
                    or type(payload.embedding_model) ~= "string"
                    or not Validation.is_positive_integer(payload.dimensions) then
                    error("Qdrant API returned an invalid scroll point", 2)
                end
                local metadata = payload.metadata or {}
                if type(metadata) ~= "table" then
                    error("Qdrant API returned invalid document metadata", 2)
                end
                entries[#entries + 1] = {
                    document = {
                        id = payload.aither_document_id,
                        text = payload.document_text,
                        metadata = metadata
                    },
                    model = payload.embedding_model,
                    dimensions = payload.dimensions
                }
            end
        end
        local next_cursor = result.result.next_page_offset
        if next_cursor == JSON.null then
            next_cursor = nil
        end
        if next_cursor ~= nil
            and not Validation.is_non_empty_string(next_cursor) then
            error("Qdrant API returned an invalid scroll cursor", 2)
        end
        return {
            entries = entries,
            tombstoned_ids = tombstoned_ids,
            next_cursor = next_cursor
        }
    end

    function provider:prune_tombstones(call_options)
        local retention, now = TombstoneRetention.resolve_prune_options(
            call_options, store.tombstone_retention_seconds,
            "Qdrant VectorStore")
        local context = new_operation_context(store, call_options)
        if ensure_collection(store, context, false, true) == false then
            return { pruned = 0, backfilled = 0 }
        end
        return prune_tombstones(context, retention, now)
    end

    function provider:close()
        return true
    end

    return provider
end

return QdrantVectorStore
