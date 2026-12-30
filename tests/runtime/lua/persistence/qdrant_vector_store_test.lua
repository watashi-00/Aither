local JSON = require("aither.codecs.json")

local function make_transport(options)
    options = options or {}
    local state = {
        requests = {},
        points = {},
        collection_exists = options.collection_exists or false,
        collection_dimensions = options.collection_dimensions or 3,
        now_ms = 0,
        clock_step = options.clock_step or 1,
        closed = 0,
        tcp_opens = 0,
        tls_opens = 0
    }


    local function point_matches(point, filter)
        if not filter then
            return true
        end
        for _, condition in ipairs(filter.must or {}) do
            if condition.has_id then
                local found = false
                for _, point_id in ipairs(condition.has_id) do
                    if point.id == point_id then
                        found = true
                    end
                end
                if not found then
                    return false
                end
            elseif condition.is_empty then
                if point.payload[condition.is_empty.key] ~= nil then
                    return false
                end
            elseif condition.key then
                local value = point.payload
                for part in condition.key:gmatch("[^%.]+") do
                    value = type(value) == "table" and value[part] or nil
                end
                if condition.range then
                    if type(value) ~= "number"
                        or (condition.range.lte ~= nil
                            and value > condition.range.lte)
                        or (condition.range.gte ~= nil
                            and value < condition.range.gte) then
                        return false
                    end
                elseif value ~= condition.match.value then
                    return false
                end
            end
        end
        for _, condition in ipairs(filter.must_not or {}) do
            if condition.has_id then
                for _, point_id in ipairs(condition.has_id) do
                    if point.id == point_id then
                        return false
                    end
                end
            elseif condition.key then
                local value = point.payload
                for part in condition.key:gmatch("[^%.]+") do
                    value = type(value) == "table" and value[part] or nil
                end
                if value == condition.match.value then
                    return false
                end
            end
        end
        return true
    end

    local function open_channel(
        host, port, timeout_ms, total_timeout_ms, cancel_token
    )
        state.last_cancel_token = cancel_token
        assert(host == "qdrant.test")
        assert(port == 6333)
        local response
        local position
        return {
            send = function(_, request_bytes)
                local request_line = request_bytes:match("^([^\r\n]+)")
                local method, path = request_line:match("^(%u+) ([^ ]+)")
                local headers, body = request_bytes:match("\r\n(.-)\r\n\r\n(.*)$")
                local decoded_body
                if body ~= "" then
                    decoded_body = JSON.decode(body)
                end
                local request = {
                    method = method,
                    path = path,
                    headers = headers,
                    body = decoded_body
                }
                state.requests[#state.requests + 1] = request

                local status = options.status or 200
                local response_body
                if options.status then
                    response_body = JSON.encode({
                        status = { error = "simulated Qdrant failure" }
                    })
                elseif method == "GET" and path == "/collections/documents" then
                    if not state.collection_exists then
                        status = 404
                        response_body = JSON.encode({
                            status = { error = "collection not found" }
                        })
                    else
                        response_body = JSON.encode({
                            result = {
                                config = {
                                    params = {
                                        vectors = {
                                            size = state.collection_dimensions,
                                            distance = "Cosine"
                                        }
                                    }
                                }
                            },
                            status = "ok"
                        })
                    end
                elseif method == "PUT"
                    and path == "/collections/documents/index?wait=true" then
                    response_body = JSON.encode({ result = { status = "completed" } })
                elseif method == "PUT"
                    and path == "/collections/documents/points/payload?wait=true" then
                    for _, point in pairs(state.points) do
                        if point_matches(point, decoded_body.filter) then
                            for key, value in pairs(decoded_body.payload) do
                                point.payload[key] = value
                            end
                        end
                    end
                    response_body = JSON.encode({ result = { status = "completed" } })
                elseif method == "PUT" and path == "/collections/documents" then
                    state.collection_exists = true
                    state.collection_dimensions = decoded_body.vectors.size
                    response_body = JSON.encode({ result = true, status = "ok" })
                elseif method == "PUT"
                    and path == "/collections/documents/points?wait=true" then
                    for _, point in ipairs(decoded_body.points) do
                        state.points[point.id] = point
                    end
                    response_body = JSON.encode({ result = { status = "completed" } })
                elseif method == "POST"
                    and path == "/collections/documents/points/query" then
                    local points = {}
                    for _, point in pairs(state.points) do
                        -- Mirror Qdrant: score_threshold excludes
                        -- points scoring below it, keeping equals.
                        if point_matches(point, decoded_body.filter)
                            and (decoded_body.score_threshold == nil
                                or 0.875 >= decoded_body.score_threshold) then
                            points[#points + 1] = {
                                id = point.id,
                                payload = point.payload,
                                score = 0.875
                            }
                        end
                    end
                    response_body = JSON.encode({
                        result = { points = points },
                        status = "ok"
                    })
                elseif method == "POST"
                    and path == "/collections/documents/points" then
                    local points = {}
                    for _, point_id in ipairs(decoded_body.ids) do
                        local point = state.points[point_id]
                        if point then
                            points[#points + 1] = {
                                id = point_id, payload = point.payload
                            }
                        end
                    end
                    response_body = JSON.encode({
                        result = points, status = "ok"
                    })
                elseif method == "POST"
                    and path == "/collections/documents/points/scroll" then
                    local ids = {}
                    for point_id, point in pairs(state.points) do
                        if point_matches(point, decoded_body.filter) then
                            ids[#ids + 1] = point_id
                        end
                    end
                    table.sort(ids)
                    local points = {}
                    local next_offset
                    local started = decoded_body.offset == nil
                    for _, point_id in ipairs(ids) do
                        if started then
                            if #points < decoded_body.limit then
                                points[#points + 1] = {
                                    id = point_id,
                                    payload = state.points[point_id].payload
                                }
                            else
                                next_offset = points[#points].id
                                break
                            end
                        elseif point_id == decoded_body.offset then
                            started = true
                        end
                    end
                    response_body = JSON.encode({
                        result = {
                            points = points,
                            next_page_offset = next_offset or JSON.null
                        },
                        status = "ok"
                    })
                elseif method == "POST"
                    and path == "/collections/documents/points/count" then
                    local matches = 0
                    for _, point in pairs(state.points) do
                        if point_matches(point, decoded_body.filter) then
                            matches = matches + 1
                        end
                    end
                    response_body = JSON.encode({
                        result = { count = matches },
                        status = "ok"
                    })
                elseif method == "POST"
                    and path == "/collections/documents/points/delete?wait=true" then
                    if decoded_body.points then
                        for _, point_id in ipairs(decoded_body.points) do
                            state.points[point_id] = nil
                        end
                    elseif decoded_body.filter then
                        for point_id, point in pairs(state.points) do
                            if point_matches(point, decoded_body.filter) then
                                state.points[point_id] = nil
                            end
                        end
                    end
                    response_body = JSON.encode({ result = { status = "completed" } })
                else
                    error("Unexpected Qdrant request: " .. tostring(request_line))
                end

                local reason = status == 404 and "Not Found"
                    or (status >= 200 and status < 300 and "OK" or "Service Unavailable")
                response = table.concat({
                    "HTTP/1.1 " .. status .. " " .. reason,
                    "Content-Length: " .. #response_body,
                    "Connection: close",
                    "",
                    response_body
                }, "\r\n")
                position = 1
            end,
            receive = function(_, capacity, receive_timeout_ms)
                assert(receive_timeout_ms <= timeout_ms)
                if position > #response then
                    return nil
                end
                local chunk = response:sub(position, position + capacity - 1)
                position = position + #chunk
                return chunk
            end,
            close = function()
                state.closed = state.closed + 1
            end
        }
    end

    local transport = {
        supports_cancellation = true,
        open_tcp = function(...)
            state.tcp_opens = state.tcp_opens + 1
            return open_channel(...)
        end,
        open_tls = function(...)
            state.tls_opens = state.tls_opens + 1
            return open_channel(...)
        end,
        monotonic_ms = function()
            state.now_ms = state.now_ms + state.clock_step
            return state.now_ms
        end
    }
    return transport, state
end

local QdrantVectorStore = require("aither.providers.qdrant.vector_store")
local transport, state = make_transport()
local store = QdrantVectorStore.new({
    base_url = "https://qdrant.test:6333",
    api_key = "test-api-key",
    collection = "documents",
    dimensions = 3,
    transport = transport
})

local entry = {
    document = {
        id = "doc-1",
        text = "first document",
        metadata = { source = "unit" }
    },
    vector = { 1, 0, 0 },
    model = "embedding-model",
    dimensions = 3
}
assert(store:upsert({ entry }, { timeout = 0.5, total_timeout = 2 }) == true)
assert(state.collection_exists)
assert(state.collection_dimensions == 3)
assert(state.requests[1].method == "GET")
assert(state.requests[2].method == "PUT")
assert(state.requests[2].body.vectors.distance == "Cosine")
assert(state.requests[3].method == "GET")
-- Ensuring the collection also creates the tombstone payload
-- indexes the prune filter uses.
assert(state.requests[4].path
    == "/collections/documents/index?wait=true")
assert(state.requests[4].body.field_name == "aither_tombstone")
assert(state.requests[5].body.field_name
    == "aither_tombstone_deleted_at")
-- The first write also runs the opportunistic tombstone prune,
-- which scrolls tombstone points before the upsert lands.
assert(state.requests[6].path
    == "/collections/documents/points/scroll")
assert(state.requests[7].method == "PUT")
assert(state.requests[7].body.points[1].payload.aither_document_id == "doc-1")
assert(state.requests[7].body.points[1].payload.embedding_model == "embedding-model")
assert(state.requests[1].headers:find("api-key: test-api-key", 1, true))
assert(state.tls_opens > 0)
local point_id = state.requests[7].body.points[1].id
-- Known UUIDv5 vector: DNS namespace plus "doc-1". Point IDs must stay
-- byte-identical to the mapping existing collections already use.
assert(point_id == "eea9cb72-744e-5814-a929-652d970d86ac", point_id)
assert(package.loaded["openssl.digest"] == nil)

assert(store:upsert({ entry }) == true)
assert(state.requests[8].body.points[1].id == point_id)

local results = store:search({ 1, 0, 0 }, {
    limit = 2,
    model = "embedding-model",
    dimensions = 3,
    timeout = 0.5,
    total_timeout = 2
})
assert(#results == 1)
assert(results[1].document.id == "doc-1")
assert(results[1].document.text == "first document")
assert(results[1].document.metadata.source == "unit")
assert(results[1].score == 0.875)
assert(state.requests[9].body.filter.must[1].key == "embedding_model")

-- A 100-byte ID crosses the SHA-1 padding boundary into a second block;
-- known UUIDv5 vector for the DNS namespace plus 100 "a" bytes.
local long_id = string.rep("a", 100)
assert(store:upsert({
    {
        document = { id = long_id, text = "long id document" },
        vector = { 0, 1, 0 },
        model = "embedding-model",
        dimensions = 3
    }
}) == true)
local long_point_id = state.requests[#state.requests].body.points[1].id
assert(long_point_id == "56596f37-716c-57a9-a735-2561f8608390", long_point_id)
assert(store:delete({ long_id }) == 1)

assert(store:delete({ "missing" }) == 0)
assert(store:delete({ "doc-1" }) == 1)
assert(store:delete({ "doc-1" }) == 0)
-- Both deletes left tombstone points under the same point IDs, even
-- the one for an ID that was never present, so a source migration
-- rerun skips them instead of resurrecting the source copies. Search
-- never returns a tombstone and the scan reports the deleted IDs.
local after_delete = store:search({ 1, 0, 0 }, {
    limit = 10, model = "embedding-model", dimensions = 3
})
assert(#after_delete == 0)
local delete_page = store:scan_entries({ limit = 10 })
assert(#delete_page.entries == 0)
local tombstoned = {}
for _, id in ipairs(delete_page.tombstoned_ids) do
    tombstoned[id] = true
end
assert(tombstoned["doc-1"] and tombstoned["missing"]
    and tombstoned[long_id])
-- An explicit upsert overwrites the tombstone point and clears it.
assert(store:upsert({ entry }) == true)
delete_page = store:scan_entries({ limit = 10 })
assert(#delete_page.entries == 1)
assert(delete_page.entries[1].document.id == "doc-1")
for _, id in ipairs(delete_page.tombstoned_ids) do
    assert(id ~= "doc-1")
end
assert(store:close() == true)
assert(state.closed > 0)

local wrong_dimensions = QdrantVectorStore.new({
    base_url = "http://qdrant.test:6333",
    collection = "documents",
    dimensions = 4,
    transport = make_transport({
        collection_exists = true,
        collection_dimensions = 3
    })
})
local mismatch_ok, mismatch_error = pcall(function()
    wrong_dimensions:search({ 1, 0, 0, 0 }, { limit = 1 })
end)
assert(not mismatch_ok)
assert(tostring(mismatch_error):find("configured dimensions", 1, true))

local failure_transport = make_transport({ status = 503 })
local unavailable_store = QdrantVectorStore.new({
    base_url = "http://qdrant.test:6333",
    collection = "documents",
    dimensions = 3,
    transport = failure_transport
})
local unavailable_ok, unavailable_error = pcall(function()
    unavailable_store:search({ 1, 0, 0 }, { limit = 1 })
end)
assert(not unavailable_ok)
assert(tostring(unavailable_error):find("HTTP 503", 1, true))

local deadline_transport, deadline_state = make_transport({ clock_step = 0.25 })
local deadline_store = QdrantVectorStore.new({
    base_url = "http://qdrant.test:6333",
    collection = "documents",
    dimensions = 3,
    transport = deadline_transport,
    timeout = 1,
    total_timeout = 0.003
})
local deadline_ok, deadline_error = pcall(function()
    deadline_store:upsert({ entry }, {
        timeout = 1,
        total_timeout = 0.003
    })
end)
assert(not deadline_ok)
assert(tostring(deadline_error):find("total_timeout", 1, true))
assert(#deadline_state.requests < 4)

local insecure_api_key_ok, insecure_api_key_error = pcall(function()
    QdrantVectorStore.new({
        base_url = "http://qdrant.test:6333",
        api_key = "secret",
        collection = "documents",
        dimensions = 3,
        transport = transport
    })
end)
assert(not insecure_api_key_ok)
assert(tostring(insecure_api_key_error):find("requires HTTPS", 1, true))


-- Metadata filter and delete_matching against the fake endpoint.
local filter_transport, filter_state = make_transport()
local filter_store = QdrantVectorStore.new({
    base_url = "http://qdrant.test:6333",
    collection = "documents",
    dimensions = 3,
    transport = filter_transport
})
assert(filter_store.supports_metadata_filter == true)
assert(filter_store:upsert({
    {
        document = {
            id = "chunk-1", text = "one",
            metadata = { tenant = "a", aither_source_id = "doc" }
        },
        vector = { 1, 0, 0 }, model = "embedding-model", dimensions = 3
    },
    {
        document = {
            id = "chunk-2", text = "two",
            metadata = { tenant = "b", aither_source_id = "doc" }
        },
        vector = { 1, 0, 0 }, model = "embedding-model", dimensions = 3
    }
}) == true)
local filtered = filter_store:search({ 1, 0, 0 }, {
    limit = 10,
    model = "embedding-model",
    dimensions = 3,
    filter = { tenant = "a" }
})
assert(#filtered == 1)
assert(filtered[1].document.id == "chunk-1")
local last_request = filter_state.requests[#filter_state.requests]
assert(last_request.body.filter.must[2].key == "metadata.tenant")
assert(last_request.body.filter.must[2].match.value == "a")
assert(filter_store:delete_matching(
    { aither_source_id = "doc" },
    { exclude_ids = { ["chunk-1"] = true } }
) == 1)
local remaining = filter_store:search({ 1, 0, 0 }, {
    limit = 10, model = "embedding-model", dimensions = 3
})
assert(#remaining == 1)
assert(remaining[1].document.id == "chunk-1")
-- delete_matching tombstoned the removed chunk instead of dropping
-- the point, and search excludes tombstones through must_not.
local search_request = filter_state.requests[#filter_state.requests]
assert(search_request.body.filter.must_not[1].key == "aither_tombstone")
assert(search_request.body.filter.must_not[1].match.value == true)

-- min_score is pushed down as Qdrant score_threshold, inclusive at
-- the boundary score the fake endpoint returns.
assert(filter_store.supports_min_score == true)
local at_threshold = filter_store:search({ 1, 0, 0 }, {
    limit = 10, model = "embedding-model", dimensions = 3,
    min_score = 0.875
})
assert(#at_threshold == 1)
local threshold_request = filter_state.requests[#filter_state.requests]
assert(threshold_request.body.score_threshold == 0.875)
local above_threshold = filter_store:search({ 1, 0, 0 }, {
    limit = 10, model = "embedding-model", dimensions = 3,
    min_score = 0.9
})
assert(#above_threshold == 0)
local bad_min_score_ok, bad_min_score_error = pcall(function()
    filter_store:search({ 1, 0, 0 }, {
        limit = 1, model = "embedding-model", dimensions = 3,
        min_score = math.huge
    })
end)
assert(not bad_min_score_ok)
assert(tostring(bad_min_score_error):find(
    "min_score must be a finite number", 1, true))

-- scan_entries pages through the scroll API without vectors.
assert(filter_store.dimensions == 3)
assert(filter_store:upsert({
    {
        document = { id = "chunk-3", text = "three" },
        vector = { 0, 1, 0 }, model = "old-model", dimensions = 3
    }
}) == true)
local scanned_ids = {}
local scanned_tombstones = {}
local scan_cursor
repeat
    local page = filter_store:scan_entries({
        limit = 1, cursor = scan_cursor
    })
    assert(#page.entries + #page.tombstoned_ids == 1)
    if #page.entries == 1 then
        assert(page.entries[1].document.text ~= nil)
        assert(page.entries[1].dimensions == 3)
        assert(page.entries[1].model == "embedding-model"
            or page.entries[1].model == "old-model")
        scanned_ids[page.entries[1].document.id] = true
    else
        scanned_tombstones[page.tombstoned_ids[1]] = true
    end
    scan_cursor = page.next_cursor
until scan_cursor == nil
assert(scanned_ids["chunk-1"] and scanned_ids["chunk-3"])
assert(scanned_tombstones["chunk-2"])
local scroll_request = filter_state.requests[#filter_state.requests]
assert(scroll_request.path == "/collections/documents/points/scroll")
assert(scroll_request.body.with_vector == false)
assert(scroll_request.body.with_payload == true)

-- Scanning a collection that does not exist fails explicitly and
-- does not create the collection as a side effect of the read.
local missing_transport, missing_state = make_transport()
local missing_store = QdrantVectorStore.new({
    base_url = "https://qdrant.test:6333",
    api_key = "test-api-key",
    collection = "documents",
    dimensions = 3,
    transport = missing_transport
})
local missing_ok, missing_error = pcall(function()
    return missing_store:scan_entries({ limit = 1 })
end)
assert(not missing_ok)
assert(tostring(missing_error):find("does not exist", 1, true),
    tostring(missing_error))
assert(not missing_state.collection_exists)
for _, request in ipairs(missing_state.requests) do
    assert(request.method == "GET",
        "scan must not write, saw " .. request.method .. " " .. request.path)
end
local missing_page = missing_store:scan_entries({
    limit = 1, allow_missing = true
})
assert(#missing_page.entries == 0)
assert(#missing_page.tombstoned_ids == 0)
assert(not missing_state.collection_exists)

-- The reserved cancel token reaches the transport socket, and a
-- cancelled predicate stops the operation before any request.
local native_transport = package.loaded["aither.transport.native"]
package.loaded["aither.transport.native"] = {
    cancel_token_cancelled = function() return false end
}
local cancel_transport, cancel_state = make_transport()
local cancel_store = QdrantVectorStore.new({
    base_url = "https://qdrant.test:6333",
    collection = "documents",
    dimensions = 3,
    transport = cancel_transport
})
assert(cancel_store.supports_worker_transport == true)
cancel_store:search({ 1, 0, 0 }, {
    limit = 1, model = "embedding-model", dimensions = 3,
    _aither_cancel_token = 77
})
assert(cancel_state.last_cancel_token == 77,
    tostring(cancel_state.last_cancel_token))
local requests_before = #cancel_state.requests
local cancel_ok, cancel_err = pcall(function()
    cancel_store:search({ 1, 0, 0 }, {
        limit = 1, model = "embedding-model", dimensions = 3,
        _aither_is_cancelled = function() return true end
    })
end)
assert(not cancel_ok and cancel_err.kind == "cancelled",
    tostring(cancel_err))
assert(#cancel_state.requests == requests_before)
package.loaded["aither.transport.native"] = native_transport

-- Exact search is opt-in per store: the default search payload carries
-- no params (approximate HNSW, unchanged for existing configurations),
-- exact_search = true sends params.exact so Qdrant scores every point
-- the filter admits, and a non-boolean value fails at construction.
local exact_transport, exact_state = make_transport()
local exact_store = QdrantVectorStore.new({
    base_url = "http://qdrant.test:6333",
    collection = "documents",
    dimensions = 3,
    exact_search = true,
    transport = exact_transport
})
assert(exact_store.exact_search == true)
assert(exact_store:upsert({ entry }) == true)
exact_store:search({ 1, 0, 0 }, {
    limit = 10, model = "embedding-model", dimensions = 3
})
local exact_request = exact_state.requests[#exact_state.requests]
assert(exact_request.path == "/collections/documents/points/query")
assert(exact_request.body.params ~= nil
    and exact_request.body.params.exact == true)
local approx_transport, approx_state = make_transport()
local approx_store = QdrantVectorStore.new({
    base_url = "http://qdrant.test:6333",
    collection = "documents",
    dimensions = 3,
    transport = approx_transport
})
assert(approx_store.exact_search == false)
assert(approx_store:upsert({ entry }) == true)
approx_store:search({ 1, 0, 0 }, {
    limit = 10, model = "embedding-model", dimensions = 3
})
assert(approx_state.requests[#approx_state.requests].body.params == nil)
local bad_exact_ok, bad_exact_error = pcall(function()
    QdrantVectorStore.new({
        base_url = "http://qdrant.test:6333",
        collection = "documents",
        dimensions = 3,
        exact_search = "yes",
        transport = approx_transport
    })
end)
assert(not bad_exact_ok)
assert(tostring(bad_exact_error):find(
    "exact_search must be a boolean", 1, true))

-- Tombstone pruning: expired tombstones are removed, fresh ones
-- survive the window, and a tombstone recorded before timestamps
-- existed is backfilled instead of dropped.
local prune_clock = { now = 1000000 }
local prune_transport, prune_state = make_transport()
local prune_store = QdrantVectorStore.new({
    base_url = "http://qdrant.test:6333",
    collection = "documents",
    dimensions = 3,
    tombstone_retention_seconds = 100,
    clock = function() return prune_clock.now end,
    transport = prune_transport
})
assert(prune_store.tombstone_retention_seconds == 100)
assert(prune_store:delete({ "old-id", "fresh-id" }) == 0)
-- Simulate a pre-timestamp tombstone written by an older build.
for _, point in pairs(prune_state.points) do
    if point.payload.aither_document_id == "fresh-id" then
        point.payload.aither_tombstone_deleted_at = nil
    end
end
local prune_result = prune_store:prune_tombstones({
    now_epoch_seconds = prune_clock.now + 50
})
assert(prune_result.pruned == 0 and prune_result.backfilled == 1)
prune_result = prune_store:prune_tombstones({
    now_epoch_seconds = prune_clock.now + 101
})
assert(prune_result.pruned == 1 and prune_result.backfilled == 0)
local prune_page = prune_store:scan_entries({ limit = 10 })
assert(#prune_page.tombstoned_ids == 1)
assert(prune_page.tombstoned_ids[1] == "fresh-id")
-- Automatic pruning on a later write removes the backfilled
-- tombstone once it too leaves the window.
prune_clock.now = prune_clock.now + 10000
assert(prune_store:upsert({ entry }) == true)
prune_page = prune_store:scan_entries({ limit = 10 })
assert(#prune_page.tombstoned_ids == 0)
local bad_retention_ok = pcall(function()
    QdrantVectorStore.new({
        base_url = "http://qdrant.test:6333",
        collection = "documents",
        dimensions = 3,
        tombstone_retention_seconds = 0,
        transport = prune_transport
    })
end)
assert(not bad_retention_ok)

print("Qdrant VectorStore tests passed")
