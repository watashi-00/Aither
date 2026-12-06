local Aither = require("aither")
local JSON = require("aither.codecs.json")
local HTTPServer = require("aither.service.http_server")
local Routes = require("aither.service.routes")
local MemoryVectorStore = require("aither.providers.memory_vector_store")
local NativeTransport = require("aither.transport.native")

local function embed(input)
    if input == "fail-operation" then
        error("simulated embedding failure")
    end
    return {
        vector = { #input, 1 },
        model = "service-test-model"
    }
end

local vector_store = MemoryVectorStore.new()
local runtime = Aither.new({
    debug = false,
    timeout = 1,
    embedding_provider = {
        embed = function(_, input)
            return embed(input)
        end,
        embed_many = function(_, inputs)
            local results = {}
            for index, input in ipairs(inputs) do
                results[index] = embed(input)
            end
            return results
        end
    },
    vector_store = vector_store
})
runtime:start()

local server = HTTPServer.new(
    Routes.new(runtime, {
        max_batch_size = 3,
        max_results = 5
    }),
    {
        host = "127.0.0.1",
        port = 0,
        accept_wait_ms = 25,
        request_timeout_ms = 1000,
        max_request_bytes = 1024
    }
)
local port = server:port()
local pool = NativeTransport.new_worker_pool(1, 1, 16)

local function exchange(request, description)
    local request_id, submit_error = pool:submit(
        "127.0.0.1",
        port,
        request,
        1000,
        3000,
        65536
    )
    assert(request_id, submit_error)

    local started_at = NativeTransport.monotonic_ms()
    local served = false
    while not served
        and NativeTransport.monotonic_ms() - started_at < 3000 do
        served = server:serve_once()
    end
    assert(served, "timed out serving " .. description)

    local chunks = {}
    local completed = false
    started_at = NativeTransport.monotonic_ms()
    while not completed
        and NativeTransport.monotonic_ms() - started_at < 3000 do
        for _, event in ipairs(pool:poll()) do
            if event.id == request_id then
                if event.type == "data" then
                    chunks[#chunks + 1] = event.data
                elseif event.type == "failed" then
                    error("HTTP test request failed: " .. tostring(event.error))
                elseif event.type == "completed" then
                    completed = true
                end
            end
        end
    end
    assert(completed, "timed out reading " .. description)

    local raw = table.concat(chunks)
    local status = tonumber(raw:match("^HTTP/1%.1 (%d+)"))
    local body_start = assert(raw:find("\r\n\r\n", 1, true))
    local response_body = JSON.decode(raw:sub(body_start + 4))
    return status, response_body
end

local function send_request(method, path, body, content_type, extra_headers)
    body = body or ""
    local request = method .. " " .. path .. " HTTP/1.1\r\n"
        .. "Host: 127.0.0.1\r\n"
        .. (extra_headers or "")
        .. "Content-Length: " .. #body .. "\r\n"
    if content_type then
        request = request .. "Content-Type: " .. content_type .. "\r\n"
    end
    request = request .. "\r\n" .. body
    return exchange(request, method .. " " .. path)
end

local function post(path, payload, content_type)
    return send_request(
        "POST",
        path,
        type(payload) == "string" and payload or JSON.encode(payload),
        content_type or "application/json"
    )
end

local status, response = send_request("GET", "/healthz")
assert(status == 200 and response.status == "ok")

status, response = post("/v1/embeddings", { input = "hello" })
assert(status == 200)
assert(response.embedding.model == "service-test-model")
assert(response.embedding.dimensions == 2)
assert(#response.embedding.vector == 2)

status, response = post("/v1/embeddings", {
    inputs = JSON.array({ "first", "second" })
})
assert(status == 200 and #response.embeddings == 2)
assert(response.embeddings[1].vector[1] == #"first")
assert(response.embeddings[2].vector[1] == #"second")

status, response = post("/v1/embeddings", { inputs = JSON.array() })
assert(status == 200 and JSON.is_array(response.embeddings))
assert(#response.embeddings == 0)

status, response = post("/v1/documents/index", {
    documents = JSON.array({
        {
            id = "first",
            text = "first document",
            metadata = { source = "test" }
        },
        {
            id = "second",
            text = "second document"
        }
    })
})
assert(status == 200 and response.indexed == 2)

status, response = post("/v1/retrieve", {
    query = "second",
    limit = 2
})
assert(status == 200 and #response.results == 2)
assert(response.results[1].document.id == "second")
assert(response.results[1].document.metadata == nil)
assert(response.results[2].document.metadata.source == "test")

status, response = post("/v1/embeddings", "{")
assert(status == 400 and response.error.code == "invalid_request")

status, response = post("/v1/embeddings", { input = "x" }, "text/plain")
assert(status == 415 and response.error.code == "unsupported_media_type")

status, response = post("/v1/documents/index", {
    documents = JSON.array({
        { id = "duplicate", text = "one" },
        { id = "duplicate", text = "two" }
    })
})
assert(status == 400 and response.error.message:find("duplicate id", 1, true))

status, response = post("/v1/embeddings", {
    inputs = JSON.array({ "one", "two", "three", "four" })
})
assert(status == 400 and response.error.message:find("maximum batch size", 1, true))

status, response = post("/v1/retrieve", {
    query = "query",
    limit = 6
})
assert(status == 400 and response.error.message:find("limit", 1, true))

status, response = post("/v1/embeddings", { input = "fail-operation" })
assert(status == 500 and response.error.message:find("simulated embedding failure", 1, true))

vector_store.upsert = function()
    error("simulated VectorStore upsert failure")
end
status, response = post("/v1/documents/index", {
    documents = JSON.array({ { id = "store-failure", text = "store failure" } })
})
assert(status == 500 and response.error.message:find("simulated VectorStore upsert failure", 1, true))

vector_store.search = function()
    error("simulated VectorStore search failure")
end
status, response = post("/v1/retrieve", { query = "store failure", limit = 1 })
assert(status == 500 and response.error.message:find("simulated VectorStore search failure", 1, true))

status, response = send_request("GET", "/v1/embeddings")
assert(status == 405 and response.error.code == "method_not_allowed")

status, response = post("/v1/unknown", {})
assert(status == 404 and response.error.code == "not_found")

status, response = post("/v1/embeddings", string.rep("x", 1025))
assert(status == 413 and response.error.code == "request_too_large")

status, response = send_request(
    "GET",
    "/healthz",
    "",
    nil,
    "X-Fill: " .. string.rep("x", 16 * 1024) .. "\r\n"
)
assert(status == 431 and response.error.code == "headers_too_large")

status, response = exchange(
    "POST /v1/embeddings HTTP/1.1\r\n"
        .. "Host: 127.0.0.1\r\n"
        .. "Content-Length: 10\r\n"
        .. "Content-Type: application/json\r\n",
    "incomplete HTTP request"
)
assert(status == 408 and response.error.code == "request_timeout")

pool:close()
server:close()
runtime:stop()
print("standalone HTTP service tests passed")
