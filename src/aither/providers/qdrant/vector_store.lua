local HTTP = require("aither.protocols.http")
local HTTPRequest = require("aither.protocols.http.request")
local JSON = require("aither.codecs.json")

local QdrantVectorStore = {}
local DEFAULT_BASE_URL = "http://127.0.0.1:6333"
local DEFAULT_TIMEOUT = 5
local DEFAULT_MAX_RESPONSE_BYTES = 16 * 1024 * 1024
local UUID_NAMESPACE_DNS = "6ba7b8109dad11d180b400c04fd430c8"
local HEX_DIGITS = "0123456789abcdef"

local function is_finite_number(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
end

local function is_positive_integer(value)
    return is_finite_number(value)
        and value % 1 == 0
        and value > 0
end

local function validate_dense_array(value, label)
    if type(value) ~= "table" then
        error(label .. " must be a dense array", 3)
    end
    local length = #value
    local count = 0
    for index in pairs(value) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1
            or index > length then
            error(label .. " must be a dense array", 3)
        end
        count = count + 1
    end
    if count ~= length then
        error(label .. " must be a dense array", 3)
    end
    return length
end

local function validate_vector(vector, dimensions)
    if type(vector) ~= "table" or #vector ~= dimensions then
        error("Qdrant VectorStore vector has an invalid dimension", 3)
    end
    local count = 0
    local magnitude_squared = 0
    for index, value in pairs(vector) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1
            or index > dimensions
            or not is_finite_number(value) then
            error("Qdrant VectorStore vector must be a dense finite numeric array", 3)
        end
        count = count + 1
        magnitude_squared = magnitude_squared + value * value
    end
    if count ~= dimensions then
        error("Qdrant VectorStore vector must be a dense finite numeric array", 3)
    end
    if not is_finite_number(magnitude_squared) or magnitude_squared == 0 then
        error("Qdrant VectorStore cosine vectors must have a finite non-zero magnitude", 3)
    end
end

local function validate_document(document)
    if type(document) ~= "table"
        or type(document.id) ~= "string"
        or document.id:match("^%s*$")
        or type(document.text) ~= "string"
        or document.text:match("^%s*$") then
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
    if not is_finite_number(value) or value <= 0 then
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
    if not is_finite_number(started_at_ms) then
        error("Qdrant transport returned an invalid monotonic timestamp", 3)
    end
    return {
        timeout_ms = timeout_ms,
        deadline_ms = started_at_ms + total_timeout_ms
    }
end

local function namespace_bytes()
    return (UUID_NAMESPACE_DNS:gsub("..", function(pair)
        return string.char(tonumber(pair, 16))
    end))
end

local function uuid_v5(digest_module, value)
    local digest = digest_module.new("sha1")
    digest:update(namespace_bytes() .. value)
    local hash = digest:final()
    if type(hash) ~= "string" or #hash < 16 then
        error("luaossl returned an invalid SHA-1 digest", 3)
    end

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

    local response = HTTP.request(
        store.transport,
        store.base_url .. path,
        method,
        headers,
        payload == nil and "" or JSON.encode(payload),
        {
            timeout_ms = timeout_ms,
            total_timeout_ms = total_timeout_ms,
            max_response_bytes = store.max_response_bytes
        }
    )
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

local function ensure_collection(store, context)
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

function QdrantVectorStore.new(options)
    if type(options) ~= "table" then
        error("Qdrant VectorStore options must be a table", 2)
    end
    if type(options.collection) ~= "string"
        or not options.collection:match("^[A-Za-z0-9_-]+$") then
        error("Qdrant collection must contain only letters, digits, underscores, and hyphens", 2)
    end
    if not is_positive_integer(options.dimensions) then
        error("Qdrant VectorStore dimensions must be a positive integer", 2)
    end
    if options.dimensions > 65536 then
        error("Qdrant VectorStore dimensions must not exceed 65536", 2)
    end

    local base_url, target = normalize_base_url(options.base_url or DEFAULT_BASE_URL)
    if options.api_key ~= nil
        and (type(options.api_key) ~= "string" or options.api_key:match("^%s*$")) then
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
    if not is_positive_integer(max_response_bytes) then
        error("Qdrant max_response_bytes must be a positive integer", 2)
    end

    local digest_ok, digest_module = pcall(require, "openssl.digest")
    if not digest_ok then
        error(
            "Qdrant VectorStore requires luaossl for stable point IDs: "
                .. tostring(digest_module),
            2
        )
    end
    if type(digest_module) ~= "table" or type(digest_module.new) ~= "function" then
        error("luaossl openssl.digest must expose new(algorithm)", 2)
    end

    local store = {
        base_url = base_url,
        collection = options.collection,
        dimensions = options.dimensions,
        api_key = options.api_key,
        timeout = options.timeout,
        total_timeout = options.total_timeout,
        max_response_bytes = max_response_bytes,
        transport = options.transport or require("aither.transport.native"),
        digest_module = digest_module,
        collection_ready = false
    }
    if type(store.transport) ~= "table" then
        error("Qdrant VectorStore requires a transport module", 2)
    end

    local provider = {}
    local points_path = "/collections/" .. store.collection .. "/points"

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
                or type(entry.model) ~= "string"
                or entry.model:match("^%s*$")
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
                id = uuid_v5(store.digest_module, document_id),
                vector = entry.vector,
                payload = point_payload(entry, metadata)
            }
        end

        local context = new_operation_context(store, call_options)
        ensure_collection(store, context)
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
            or not is_positive_integer(call_options.limit) then
            error("Qdrant VectorStore search limit must be a positive integer", 2)
        end
        validate_vector(vector, store.dimensions)
        if call_options.model ~= nil
            and (type(call_options.model) ~= "string"
                or call_options.model:match("^%s*$")) then
            error("Qdrant VectorStore search model must be a non-empty string", 2)
        end
        if call_options.dimensions ~= nil
            and call_options.dimensions ~= store.dimensions then
            error("Qdrant VectorStore query dimensions do not match the collection", 2)
        end

        local context = new_operation_context(store, call_options)
        ensure_collection(store, context)
        local filter
        if call_options.model then
            filter = {
                must = {
                    {
                        key = "embedding_model",
                        match = { value = call_options.model }
                    }
                }
            }
        end
        local result = request_json(
            store,
            "POST",
            points_path .. "/query",
            {
                query = vector,
                limit = call_options.limit,
                with_payload = true,
                filter = filter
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
                or not is_finite_number(point.score) then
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
            if type(document_id) ~= "string" or document_id:match("^%s*$") then
                error("Qdrant VectorStore document ID must be a non-empty string", 2)
            end
            if seen_ids[document_id] then
                error("Qdrant VectorStore document IDs contain a duplicate id", 2)
            end
            seen_ids[document_id] = true
            point_ids[index] = uuid_v5(store.digest_module, document_id)
        end

        local context = new_operation_context(store, call_options)
        ensure_collection(store, context)
        local count_result = request_json(
            store,
            "POST",
            points_path .. "/count",
            {
                exact = true,
                filter = {
                    must = {
                        { has_id = point_ids }
                    }
                }
            },
            context
        )
        local deleted_count = count_result.result and count_result.result.count
        if not is_finite_number(deleted_count)
            or deleted_count % 1 ~= 0
            or deleted_count < 0
            or deleted_count > count then
            error("Qdrant API returned an invalid point count", 2)
        end
        if deleted_count == 0 then
            return 0
        end
        request_json(
            store,
            "POST",
            points_path .. "/delete?wait=true",
            { points = point_ids },
            context
        )
        return deleted_count
    end

    function provider:close()
        return true
    end

    return provider
end

return QdrantVectorStore
