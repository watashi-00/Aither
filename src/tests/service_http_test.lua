local Aither = require("aither")
local JSON = require("aither.codecs.json")
local HTTPServer = require("aither.service.http_server")
local Routes = require("aither.service.routes")
local Metrics = require("aither.service.metrics")
local MemoryVectorStore = require("aither.providers.memory_vector_store")
local NativeTransport = require("aither.transport.native")
local HTTP = require("aither.protocols.http")
local OllamaEmbeddings = require("aither.providers.ollama_embeddings")

local delayed_embedding_started
local provider_ready = true
local readiness_failure = false
local delayed_provider_server = HTTPServer.new(function()
    delayed_embedding_started = NativeTransport.monotonic_ms()
    while NativeTransport.monotonic_ms() - delayed_embedding_started < 400 do
        coroutine.yield("client_io")
    end
    return 200, {
        model = "delayed-service-test-model",
        embeddings = JSON.array({ JSON.array({ 1, 2 }) })
    }
end, {
    host = "127.0.0.1",
    port = 0,
    accept_wait_ms = 5,
    request_timeout_ms = 1000,
    max_concurrent_requests = 2,
    worker_count = 1
})

local async_only_runtime = Aither.new({
    debug = false,
    timeout = 1,
    embedding_provider = {
        supports_worker_transport = true,
        embed_async = function()
            return { vector = { 1 }, model = "async-only-test-model" }
        end
    }
})
async_only_runtime:start()
local async_only_routes = Routes.new(async_only_runtime)
assert(type(async_only_routes) == "function")
local readiness_status, readiness_body = async_only_routes({
    method = "GET",
    path = "/readyz"
}, {})
assert(readiness_status == 503)
assert(readiness_body.error.code == "readiness_unavailable")
local synchronous_embedding_ok, synchronous_embedding_error = pcall(function()
    async_only_runtime:embed("unsupported")
end)
assert(not synchronous_embedding_ok)
assert(tostring(synchronous_embedding_error):find(
    "does not support synchronous embeddings",
    1,
    true
))
async_only_runtime:stop()

local sync_only_runtime = Aither.new({
    debug = false,
    timeout = 1,
    embedding_provider = {
        embed = function()
            return { vector = { 1 }, model = "sync-only-test-model" }
        end
    }
})
sync_only_runtime:start()
local sync_service_ok, sync_service_error = pcall(Routes.new, sync_only_runtime)
assert(not sync_service_ok)
assert(tostring(sync_service_error):find(
    "asynchronous worker transport support",
    1,
    true
))
sync_only_runtime:stop()

local https_embedding_runtime = Aither.new({
    debug = false,
    timeout = 1,
    embedding_provider = OllamaEmbeddings.new({
        model = "https-service-test-model",
        mode = "cloud",
        api_key = "test-api-key",
        base_url = "https://ollama.com"
    })
})
local https_service_ok, https_service_routes =
    pcall(Routes.new, https_embedding_runtime)
assert(https_service_ok, tostring(https_service_routes))
assert(type(https_service_routes) == "function")

local function embed(input)
    if input == "fail-operation" then
        error("simulated embedding failure")
    end
    if input == "provider-unavailable" then
        error("Asynchronous transport failed: connection refused")
    end
    if input == "upstream-server-error" then
        error("Ollama API returned HTTP 503")
    end
    if input == "different-dimension" then
        return {
            vector = { 1, 2, 3 },
            model = "service-test-model"
        }
    end
    return {
        vector = { #input, 1 },
        model = "service-test-model"
    }
end

local vector_store = MemoryVectorStore.new({ max_documents = 2 })
local runtime = Aither.new({
    debug = false,
    timeout = 1,
    embedding_provider = {
        supports_worker_transport = true,
        ready_async = function(_, options)
            assert(options._aither_transport)
            if readiness_failure then
                error("simulated readiness provider failure")
            end
            return provider_ready
        end,
        embed = function(_, input)
            return embed(input)
        end,
        embed_many = function(_, inputs)
            local results = {}
            for index, input in ipairs(inputs) do
                results[index] = embed(input)
            end
            return results
        end,
        embed_async = function(_, input, options)
            if input == "slow" then
                local response = HTTP.open_stream(
                    options._aither_transport,
                    "http://127.0.0.1:" .. delayed_provider_server:port() .. "/api/embed",
                    "POST",
                    { ["Content-Type"] = "application/json" },
                    JSON.encode({ input = input }),
                    {
                        timeout_ms = 1000,
                        total_timeout_ms = 2000,
                        max_response_bytes = 1024
                    }
                )
                local body = response:read_all()
                response:close()
                local decoded = JSON.decode(body)
                return {
                    vector = decoded.embeddings[1],
                    model = decoded.model
                }
            end
            return embed(input)
        end,
        embed_many_async = function(_, inputs)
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

local metrics = Metrics.new()
local server = HTTPServer.new(
    Routes.new(runtime, {
        max_batch_size = 3,
        max_results = 5,
        metrics = metrics
    }),
    {
        host = "127.0.0.1",
        port = 0,
        accept_wait_ms = 25,
        request_timeout_ms = 1000,
        header_timeout_ms = 500,
        max_request_bytes = 1024,
        max_concurrent_requests = 3,
        worker_count = 2,
        metrics = metrics
    }
)
local port = server:port()
local pool = NativeTransport.new_worker_pool(1, 1, 16)
local original_stdout = io.stdout
local function capture_stdout()
    local parts = {}
    io.stdout = {
        write = function(_, ...)
            for index = 1, select("#", ...) do
                parts[#parts + 1] = tostring(select(index, ...))
            end
            return io.stdout
        end,
        flush = function()
            return true
        end
    }
    return function()
        return table.concat(parts)
    end
end
local json_logs = capture_stdout()

local original_listener = server.listener
server.listener = {
    accept = function()
        error("simulated transient accept failure")
    end
}
assert(not server:serve_once(), "transient accept failure should not stop the server")
server.listener = original_listener

local function exchange(request, description, target_server, target_pool)
    target_server = target_server or server
    target_pool = target_pool or pool
    local target_port = target_server:port()
    local request_id, submit_error = target_pool:submit(
        "127.0.0.1",
        target_port,
        request,
        3000,
        5000,
        65536
    )
    assert(request_id, submit_error)

    local started_at = NativeTransport.monotonic_ms()
    local served = false
    while not served
        and NativeTransport.monotonic_ms() - started_at < 3000 do
        served = target_server:serve_once()
    end
    assert(served, "timed out serving " .. description)

    local chunks = {}
    local completed = false
    started_at = NativeTransport.monotonic_ms()
    while not completed
        and NativeTransport.monotonic_ms() - started_at < 3000 do
        for _, event in ipairs(target_pool:poll()) do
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
    local response_headers = raw:sub(1, body_start - 1)
    local response_body = raw:sub(body_start + 4)
    if response_headers:lower():find("content-type: application/json", 1, true) then
        response_body = JSON.decode(response_body)
    end
    return status, response_body, response_headers
end

local function send_request(method, path, body, content_type, extra_headers)
    body = body or ""
    local request = method .. " " .. path .. " HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. port .. "\r\n"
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

local metrics_headers
status, response, metrics_headers = send_request("GET", "/metrics")
assert(status == 200 and type(response) == "string")
assert(metrics_headers:find(
    "Content-Type: text/plain; version=0.0.4; charset=utf-8",
    1,
    true
))
assert(response:find(
    'aither_http_requests_total{route="/healthz",status="200"} 1',
    1,
    true
))
assert(response:find("aither_http_in_flight 1", 1, true))
status, response = send_request("GET", "/metrics")
assert(status == 200 and response:find(
    'aither_http_requests_total{route="/metrics",status="200"} 1',
    1,
    true
))

local original_persistence_status = runtime.persistence_status
runtime.persistence_status = function()
    return {
        vector_store = {
            pending = 2,
            failed = 1,
            oldest_pending_sequence = 4,
            bytes = 123,
            max_bytes = 1024,
            last_error = "credential-must-not-be-exposed"
        }
    }
end
status, response = send_request("GET", "/v1/persistence")
assert(status == 200)
assert(response.stores.vector_store.pending == 2)
assert(response.stores.vector_store.failed == 1)
assert(response.stores.vector_store.last_error == nil)
local method_headers
status, response, method_headers =
    send_request("POST", "/v1/persistence", "{}", "application/json")
assert(status == 405 and response.error.code == "method_not_allowed")
assert(method_headers:find("Allow: GET", 1, true))
runtime.persistence_status = original_persistence_status

local response_headers
status, response, response_headers = send_request("GET", "/readyz")
assert(status == 200 and response.status == "ready")
assert(response_headers:find("X-Request-ID: ", 1, true))

provider_ready = false
status, response = send_request("GET", "/readyz")
assert(status == 503 and response.error.code == "provider_unavailable")
status, response = send_request("GET", "/healthz")
assert(status == 200 and response.status == "ok")
provider_ready = true

readiness_failure = true
status, response, response_headers = send_request("GET", "/readyz")
assert(status == 503 and response.error.code == "provider_unavailable")
assert(response.error.message == "Embedding provider is unavailable")
assert(type(response.error.request_id) == "string")
assert(response_headers:find(
    "X-Request-ID: " .. response.error.request_id,
    1,
    true
))
readiness_failure = false

status, response, method_headers =
    send_request("POST", "/readyz", "{}", "application/json")
assert(status == 405 and response.error.code == "method_not_allowed")
assert(method_headers:find("Allow: GET", 1, true))
status, response, method_headers = send_request("GET", "/v1/retrieve")
assert(status == 405 and response.error.code == "method_not_allowed")
assert(method_headers:find("Allow: POST", 1, true))

status, response = exchange(
    "GET /healthz HTTP/1.1\r\n"
        .. "Host: evil.example:" .. port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "rejected Host header"
)
assert(status == 400 and response.error.code == "invalid_host")

status, response = exchange(
    "GET /healthz HTTP/1.1\r\n"
        .. "Host: localhost:" .. port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "localhost Host header"
)
assert(status == 200 and response.status == "ok")

status, response = exchange(
    "GET /healthz HTTP/1.1\r\n"
        .. "Host: [::1]:" .. port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "IPv6 loopback Host header"
)
assert(status == 200 and response.status == "ok")

status, response = exchange(
    "GET /healthz HTTP/1.1\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "missing Host header"
)
assert(status == 400 and response.error.code == "invalid_host")

status, response = exchange(
    "GET /healthz HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. (port + 1) .. "\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "mismatched Host port"
)
assert(status == 400 and response.error.code == "invalid_host")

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

status, response = post("/v1/documents/index", {
    documents = JSON.array({
        { id = "third", text = "third document" }
    })
})
assert(status == 409 and response.error.code == "vector_store_capacity_exceeded")

status, response = post("/v1/documents/index", {
    documents = JSON.array({
        { id = "wrong-dimensions", text = "different-dimension" }
    })
})
assert(status == 409 and response.error.code == "vector_dimension_mismatch")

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

status, response, response_headers = post("/v1/embeddings", { input = "fail-operation" })
assert(status == 502 and response.error.code == "upstream_error")
assert(response.error.message == "Embedding provider returned an error")
assert(not response.error.message:find("simulated embedding failure", 1, true))
assert(type(response.error.request_id) == "string")
assert(response_headers:find(
    "X-Request-ID: " .. response.error.request_id,
    1,
    true
))

status, response = post("/v1/embeddings", { input = "provider-unavailable" })
assert(status == 503 and response.error.code == "provider_unavailable")
status, response = post("/v1/embeddings", { input = "upstream-server-error" })
assert(status == 503 and response.error.code == "provider_unavailable")

vector_store.upsert = function()
    error("simulated VectorStore upsert failure")
end
status, response = post("/v1/documents/index", {
    documents = JSON.array({ { id = "store-failure", text = "store failure" } })
})
assert(status == 500 and response.error.code == "internal_error")
assert(response.error.message == "The request could not be completed")
assert(not response.error.message:find("simulated VectorStore upsert failure", 1, true))

vector_store.search = function()
    error("simulated VectorStore search failure")
end
status, response = post("/v1/retrieve", { query = "store failure", limit = 1 })
assert(status == 500 and response.error.code == "internal_error")
assert(response.error.message == "The request could not be completed")
assert(not response.error.message:find("simulated VectorStore search failure", 1, true))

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
assert(status == 408 and response.error.code == "header_timeout")

local parallel_pool = NativeTransport.new_worker_pool(2, 2, 32)
local function submit_parallel_request(request)
    local request_id, submit_error = parallel_pool:submit(
        "127.0.0.1",
        port,
        request,
        3000,
        5000,
        65536
    )
    assert(request_id, submit_error)
    return request_id
end

local slow_request_id = submit_parallel_request(
    "POST /v1/embeddings HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. port .. "\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: 16\r\n\r\n"
        .. "{\"input\":\"slow\"}"
)
local health_request_id
local parallel_responses = {
    [slow_request_id] = { chunks = {} }
}
local parallel_deadline = NativeTransport.monotonic_ms() + 5000
while NativeTransport.monotonic_ms() < parallel_deadline do
    server:serve_once()
    delayed_provider_server:serve_once()

    if delayed_embedding_started and not health_request_id then
        health_request_id = submit_parallel_request(
            "GET /healthz HTTP/1.1\r\n"
                .. "Host: 127.0.0.1:" .. port .. "\r\n"
                .. "Content-Length: 0\r\n\r\n"
        )
        parallel_responses[health_request_id] = { chunks = {} }
    end

    for _, event in ipairs(parallel_pool:poll()) do
        local state = parallel_responses[event.id]
        if state then
            if event.type == "data" then
                state.chunks[#state.chunks + 1] = event.data
            elseif event.type == "completed" then
                state.completed_at = NativeTransport.monotonic_ms()
            elseif event.type == "failed" then
                error("parallel HTTP request failed: " .. tostring(event.error))
            end
        end
    end
    if health_request_id
        and parallel_responses[slow_request_id].completed_at
        and parallel_responses[health_request_id].completed_at then
        break
    end
end
assert(health_request_id, "health request was not admitted during provider work")
assert(parallel_responses[slow_request_id].completed_at, "slow embedding did not complete")
assert(parallel_responses[health_request_id].completed_at, "health request did not complete")
assert(
    parallel_responses[health_request_id].completed_at
        < parallel_responses[slow_request_id].completed_at,
    "health request was blocked behind embedding work"
)

local function decode_parallel_response(state)
    local raw = table.concat(state.chunks)
    local response_status = tonumber(raw:match("^HTTP/1%.1 (%d+)"))
    local body_start = assert(raw:find("\r\n\r\n", 1, true))
    return response_status, JSON.decode(raw:sub(body_start + 4))
end
status, response = decode_parallel_response(parallel_responses[slow_request_id])
assert(status == 200 and response.embedding.model == "delayed-service-test-model")
status, response = decode_parallel_response(parallel_responses[health_request_id])
assert(status == 200 and response.status == "ok")

local idle_channels = {}
for index = 1, 2 do
    idle_channels[index] = NativeTransport.open_tcp("127.0.0.1", port, 1000)
    idle_channels[index]:send(
        "GET /healthz HTTP/1.1\r\n"
            .. "Host: 127.0.0.1:" .. port .. "\r\n"
    )
    server:serve_once()
end
assert(server.active_count == 2, "slow clients were not retained as active requests")

local extra_health_id = submit_parallel_request(
    "GET /healthz HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n"
)
local extra_health = { chunks = {} }
parallel_deadline = NativeTransport.monotonic_ms() + 3000
while not extra_health.completed_at and NativeTransport.monotonic_ms() < parallel_deadline do
    server:serve_once()
    for _, event in ipairs(parallel_pool:poll()) do
        if event.id == extra_health_id then
            if event.type == "data" then
                extra_health.chunks[#extra_health.chunks + 1] = event.data
            elseif event.type == "completed" then
                extra_health.completed_at = NativeTransport.monotonic_ms()
            elseif event.type == "failed" then
                error("health request failed with slow clients: " .. tostring(event.error))
            end
        end
    end
end
assert(extra_health.completed_at, "health was blocked by idle clients")
status, response = decode_parallel_response(extra_health)
assert(status == 200 and response.status == "ok")

local third_idle_channel = NativeTransport.open_tcp("127.0.0.1", port, 1000)
third_idle_channel:send(
    "GET /healthz HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. port .. "\r\n"
)
server:serve_once()
assert(server.active_count == 3, "request admission limit was not reached")
local overload_id = submit_parallel_request(
    "POST /v1/embeddings HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. port .. "\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: 13\r\n\r\n"
        .. "{\"input\":\"x\"}"
)
local overload = { chunks = {} }
parallel_deadline = NativeTransport.monotonic_ms() + 3000
while not overload.completed_at and NativeTransport.monotonic_ms() < parallel_deadline do
    server:serve_once()
    for _, event in ipairs(parallel_pool:poll()) do
        if event.id == overload_id then
            if event.type == "data" then
                overload.chunks[#overload.chunks + 1] = event.data
            elseif event.type == "completed" then
                overload.completed_at = NativeTransport.monotonic_ms()
            elseif event.type == "failed" then
                error(
                    "overload request failed: " .. tostring(event.error)
                        .. "; partial response: " .. table.concat(overload.chunks)
                )
            end
        end
    end
end
assert(overload.completed_at, "overload response was not sent")
status, response = decode_parallel_response(overload)
assert(status == 503 and response.error.code == "service_busy")

local reserved_health_id = submit_parallel_request(
    "GET /healthz HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n"
)
local reserved_health = { chunks = {} }
parallel_deadline = NativeTransport.monotonic_ms() + 3000
while not reserved_health.completed_at and NativeTransport.monotonic_ms() < parallel_deadline do
    server:serve_once()
    for _, event in ipairs(parallel_pool:poll()) do
        if event.id == reserved_health_id then
            if event.type == "data" then
                reserved_health.chunks[#reserved_health.chunks + 1] = event.data
            elseif event.type == "completed" then
                reserved_health.completed_at = NativeTransport.monotonic_ms()
            elseif event.type == "failed" then
                error("reserved health request failed: " .. tostring(event.error))
            end
        end
    end
end
assert(reserved_health.completed_at, "reserved health request was not served")
status, response = decode_parallel_response(reserved_health)
assert(status == 200 and response.status == "ok")

for _, channel in ipairs(idle_channels) do
    channel:close()
end
third_idle_channel:close()

local drain_deadline = NativeTransport.monotonic_ms() + 3000
while server.active_count > 0 and NativeTransport.monotonic_ms() < drain_deadline do
    server:serve_once()
end
assert(server.active_count == 0, "HTTP tasks did not drain after client close")
status, response = send_request("GET", "/metrics")
local rejected_busy_total = type(response) == "string"
    and tonumber(response:match("aither_http_rejected_busy_total (%d+)"))
assert(
    status == 200 and rejected_busy_total and rejected_busy_total >= 1,
    "metrics did not expose overload rejections: " .. tostring(response)
)

local captured_json_logs = json_logs()
local has_json_health_log = false
for line in captured_json_logs:gmatch("[^\n]+") do
    local entry = JSON.decode(line)
    assert(type(entry.request_id) == "string")
    assert(type(entry.route) == "string")
    assert(type(entry.status) == "number")
    assert(type(entry.duration_ms) == "number")
    if entry.route == "/healthz" and entry.status == 200 then
        has_json_health_log = true
    end
end
assert(has_json_health_log, "JSON request logs did not contain the health request")

local keyvalue_logs = capture_stdout()
local external_metrics = Metrics.new()
local external_server = HTTPServer.new(
    Routes.new(runtime, { metrics = external_metrics }),
    {
        host = "0.0.0.0",
        port = 0,
        accept_wait_ms = 5,
        request_timeout_ms = 1000,
        metrics = external_metrics,
        log_format = "keyvalue"
    }
)
local external_pool = NativeTransport.new_worker_pool(1, 1, 8)
local external_port = external_server:port()
status, response = exchange(
    "GET /metrics HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. external_port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "unauthenticated external metrics",
    external_server,
    external_pool
)
assert(status == 401 and response.error.code == "unauthorized")
status, response = exchange(
    "GET /healthz HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. external_port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "external health check",
    external_server,
    external_pool
)
assert(status == 200 and response.status == "ok")
external_pool:close()
external_server:close()
local captured_keyvalue_logs = keyvalue_logs()
assert(captured_keyvalue_logs:find(
    "request_id=[^ ]+ route=/metrics status=401 duration_ms=%d+"
))
io.stdout = original_stdout

local run_checks = 0
local tick_count = 0
server:run(function()
    run_checks = run_checks + 1
    return run_checks >= 3
end, function()
    tick_count = tick_count + 1
end)
assert(tick_count == 2, "HTTP server run loop did not invoke its tick callback")

parallel_pool:close()
pool:close()
server:close()
delayed_provider_server:close()
runtime:stop()
print("standalone HTTP service tests passed")
