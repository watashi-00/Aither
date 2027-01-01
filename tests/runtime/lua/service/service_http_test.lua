local Aither = require("aither")
local Errors = require("aither.errors")
local JSON = require("aither.codecs.json")
local HTTPServer = require("aither.service.http_server")
local Routes = require("aither.service.routes")
local Metrics = require("aither.service.metrics")
local MemoryVectorStore = require("aither.providers.memory.vector_store")
local NativeTransport = require("aither.transport.native")
local HTTP = require("aither.protocols.http")
local OllamaEmbeddings = require("aither.providers.ollama.embeddings")
local OllamaChat = require("aither.providers.ollama.chat")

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

local chat_generation_started
local chat_generation_options
local chat_response_body = JSON.encode({
    model = "service-test-chat-model",
    message = { role = "assistant", content = "Hello " },
    done = false
}) .. "\n" .. JSON.encode({
    model = "service-test-chat-model",
    message = { role = "assistant", content = "from chat" },
    done = true,
    done_reason = "stop",
    prompt_eval_count = 2,
    eval_count = 2
}) .. "\n"
local chat_provider_server = HTTPServer.new(function(request)
    if request.method == "POST" and request.path == "/api/show" then
        return 200, { details = {}, model_info = {} }
    end
    local payload = JSON.decode(request.body)
    chat_generation_options = payload.options
    chat_generation_started = NativeTransport.monotonic_ms()
    local prompt = payload.messages[#payload.messages].content
    if prompt == "slow-chat" or prompt == "slower-chat" then
        local delay_ms = prompt == "slower-chat" and 2000 or 300
        while NativeTransport.monotonic_ms() - chat_generation_started < delay_ms do
            coroutine.yield("client_io")
        end
    end
    return 200, chat_response_body
end, {
    host = "127.0.0.1",
    port = 0,
    accept_wait_ms = 5,
    request_timeout_ms = 1000,
    max_concurrent_requests = 2,
    worker_count = 1
})

local async_only_runtime = Aither.new({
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
local chat_not_configured_status, chat_not_configured_body = async_only_routes({
    method = "POST",
    path = "/v1/chat",
    body = JSON.encode({
        messages = JSON.array({ { role = "user", content = "hello" } })
    })
}, {})
assert(chat_not_configured_status == 503)
assert(chat_not_configured_body.error.code == "chat_not_configured")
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

-- Public /readyz probes the providers, so it is rate limited: a
-- burst of 60 probes passes, the next one is a 429 that never
-- reaches the provider, and /healthz stays unlimited.
local Health = require("aither.service.handlers.health")
local readiness_probes = 0
local rate_limited_health = Health.new({
    status = function()
        return "RUNNING"
    end,
    config = {
        timeout = 1,
        embedding_provider = {
            ready_async = function()
                readiness_probes = readiness_probes + 1
                return true
            end
        }
    }
})
for _ = 1, 60 do
    local probe_status = rate_limited_health.ready(
        { request_id = "rate-limit-test" },
        {}
    )
    assert(probe_status == 200)
end
local limited_status, limited_body, limited_headers =
    rate_limited_health.ready({ request_id = "rate-limit-test" }, {})
assert(limited_status == 429)
assert(limited_body.error.code == "rate_limited")
assert(limited_headers["Retry-After"] == "1")
assert(readiness_probes == 60)
local live_status = rate_limited_health.live()
assert(live_status == 200)

-- A configured service token below 32 bytes is rejected at startup.
local short_token_ok, short_token_error = pcall(function()
    return HTTPServer.new(function()
        return 200, { status = "ok" }
    end, {
        host = "127.0.0.1",
        port = 0,
        service_token = "too-short"
    })
end)
assert(not short_token_ok)
assert(tostring(short_token_error):find("between 32 and 1024 bytes", 1, true))

-- Chunked indexing against a store without delete_matching is an explicit
-- 400 chunking_unsupported, never a generic 500.
local unchunked_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        supports_worker_transport = true,
        embed_async = function()
            return { vector = { 1 }, model = "unchunked-test-model" }
        end
    },
    vector_store = {
        upsert = function() end,
        search = function()
            return {}
        end
    }
})
unchunked_runtime:start()
local unchunked_routes = Routes.new(unchunked_runtime)
local chunking_status, chunking_body = unchunked_routes({
    method = "POST",
    path = "/v1/documents/index",
    body = JSON.encode({
        documents = JSON.array({
            { id = "doc", text = "hello world, hello chunking" }
        }),
        options = { chunking = { max_chars = 10 } }
    })
}, {})
assert(chunking_status == 400)
assert(chunking_body.error.code == "chunking_unsupported")

-- Reserved aither_ metadata is caller input the Runtime rejects
-- during indexing validation; over HTTP that is a 400
-- invalid_request naming the key, never the generic provider
-- error, chunked or not.
local reserved_status, reserved_body = unchunked_routes({
    method = "POST",
    path = "/v1/documents/index",
    body = JSON.encode({
        documents = JSON.array({
            { id = "spoof", text = "spoofed chunk",
              metadata = { aither_source_id = "victim" } }
        })
    })
}, {})
assert(reserved_status == 400)
assert(reserved_body.error.code == "invalid_request")
assert(reserved_body.error.message:find("aither_source_id", 1, true))
assert(reserved_body.error.message:find("reserved for the Runtime", 1, true))
local reserved_chunked_status, reserved_chunked_body = unchunked_routes({
    method = "POST",
    path = "/v1/documents/index",
    body = JSON.encode({
        documents = JSON.array({
            { id = "spoof", text = "spoofed chunk",
              metadata = { aither_chunk_index = 1 } }
        }),
        options = { chunking = { max_chars = 10 } }
    })
}, {})
assert(reserved_chunked_status == 400)
assert(reserved_chunked_body.error.code == "invalid_request")
assert(reserved_chunked_body.error.message:find(
    "aither_chunk_index", 1, true))
unchunked_runtime:stop()

-- Reindexing into a fixed-dimension store with a model that returns
-- other dimensions is an explicit 409 with migration guidance.
local fixed_dimension_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        supports_worker_transport = true,
        embed_async = function()
            return { vector = { 1, 0, 0 }, model = "new-model" }
        end,
        embed_many_async = function(_, inputs)
            local responses = {}
            for index in ipairs(inputs) do
                responses[index] = { vector = { 1, 0, 0 }, model = "new-model" }
            end
            return responses
        end
    },
    vector_store = {
        dimensions = 2,
        upsert = function() end,
        search = function()
            return {}
        end,
        scan_entries = function()
            return { entries = {} }
        end
    }
})
fixed_dimension_runtime:start()
local fixed_dimension_routes = Routes.new(fixed_dimension_runtime)
local fixed_status, fixed_body = fixed_dimension_routes({
    method = "POST",
    path = "/v1/documents/reindex",
    body = "{}"
}, {})
assert(fixed_status == 409)
assert(fixed_body.error.code == "vector_dimension_mismatch")
assert(fixed_body.error.message:find("new collection", 1, true))
-- Migration batch_size is capped at the service batch limit, and a
-- retrieve whose query dimensions do not match the store is a 409,
-- not a generic 500.
local capped_routes = Routes.new(fixed_dimension_runtime, {
    max_batch_size = 4
})
local capped_status, capped_body = capped_routes({
    method = "POST",
    path = "/v1/documents/reindex",
    body = JSON.encode({ options = { batch_size = 5 } })
}, {})
assert(capped_status == 400)
assert(capped_body.error.code == "invalid_request")
assert(capped_body.error.message:find("between 1 and 4", 1, true))
local capped_index_status, capped_index_body = capped_routes({
    method = "POST",
    path = "/v1/documents/index",
    body = JSON.encode({
        documents = JSON.array({
            { id = "doc", text = "hello" }
        }),
        options = { embedding_batch_size = 100000 }
    })
}, {})
assert(capped_index_status == 400)
assert(capped_index_body.error.message:find(
    "embedding_batch_size must be an integer between 1 and 4", 1, true))

local mismatch_retrieve_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        supports_worker_transport = true,
        embed_async = function()
            return { vector = { 1, 0, 0 }, model = "new-model" }
        end
    },
    vector_store = {
        dimensions = 2,
        upsert = function() end,
        search = function()
            error("PostgreSQL VectorStore query dimension does not "
                .. "match the collection", 0)
        end,
        scan_entries = function()
            return { entries = {} }
        end
    }
})
mismatch_retrieve_runtime:start()
local mismatch_retrieve_routes = Routes.new(mismatch_retrieve_runtime)
local mismatch_status, mismatch_body = mismatch_retrieve_routes({
    method = "POST",
    path = "/v1/retrieve",
    body = JSON.encode({ query = "alpha", limit = 1 })
}, {})
assert(mismatch_status == 409)
assert(mismatch_body.error.code == "vector_dimension_mismatch")
mismatch_retrieve_runtime:stop()
fixed_dimension_runtime:stop()

local sync_only_runtime = Aither.new({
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

local unsupported_chat_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        supports_worker_transport = true,
        embed_async = function()
            return { vector = { 1 }, model = "async-test-model" }
        end
    },
    chat_provider = {
        chat = function()
            return {
                message = { role = "assistant", content = "unused" },
                model = "unused"
            }
        end,
        chat_stream = function()
            return { next = function() end, close = function() end }
        end
    }
})
local unsupported_chat_ok, unsupported_chat_error =
    pcall(Routes.new, unsupported_chat_runtime)
assert(not unsupported_chat_ok)
assert(tostring(unsupported_chat_error):find(
    "worker%-transport streaming support"
))

local https_embedding_runtime = Aither.new({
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
        error(Errors.new("transport", {
            provider = "service-test",
            message = "connection refused",
            retryable = true
        }), 0)
    end
    if input == "typed-provider-failure" then
        error(Errors.new("provider", {
            provider = "service-test",
            message = "sensitive embedding provider detail",
            retryable = false
        }), 0)
    end
    if input == "upstream-server-error" then
        error(Errors.new("upstream_http", {
            provider = "service-test",
            status = 503,
            message = "OpenAI embedding provider API returned HTTP 503",
            retryable = true
        }), 0)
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
local chat_provider_ready = true
local chat_readiness_failure = false
local chat_disconnect_closed = false
local chat_provider = OllamaChat.new({
    model = "service-test-chat-model",
    base_url = "http://127.0.0.1:" .. chat_provider_server:port()
})
local native_chat_stream = chat_provider.chat_stream
local native_chat_ready = chat_provider.ready_async
chat_provider.ready_async = function(self, options)
    assert(options._aither_transport)
    if chat_readiness_failure then
        error("sensitive chat readiness failure")
    end
    if not chat_provider_ready then
        return false
    end
    return native_chat_ready(self, options)
end
chat_provider.chat_stream = function(self, messages, options)
    assert(options._aither_transport)
    local prompt = messages[#messages].content
    if prompt == "provider-failure" then
        error("sensitive prompt: " .. prompt)
    end
    if prompt == "typed-provider-failure" then
        error(Errors.new("provider", {
            provider = "service-test",
            message = "sensitive chat provider detail",
            retryable = false
        }), 0)
    end
    if prompt == "auth-failure" then
        error(Errors.new("provider_auth_failed", {
            provider = "service-test",
            status = 401,
            message = "sensitive credential detail",
            retryable = false
        }), 0)
    end
    if prompt == "rate-limit-failure" then
        error(Errors.new("rate_limited", {
            provider = "service-test",
            status = 429,
            message = "sensitive rate limit detail",
            retryable = true
        }), 0)
    end
    if prompt == "deadline" then
        error(Errors.new("timeout", {
            provider = "service-test",
            message = "request deadline exceeded",
            retryable = true
        }), 0)
    end
    if prompt == "upstream-server-error" then
        error(Errors.new("upstream_http", {
            provider = "service-test",
            status = 503,
            message = "Anthropic chat provider API returned HTTP 503",
            retryable = true
        }), 0)
    end
    if prompt == "queue-full" then
        error(Errors.new("busy", {
            provider = "service-test",
            message = "request queue is full",
            retryable = true
        }), 0)
    end
    if prompt == "stream-failure" then
        local event_number = 0
        return {
            next = function()
                event_number = event_number + 1
                if event_number == 1 then
                    return { type = "delta", content = "partial" }
                end
                error("sensitive prompt stream failure")
            end,
            close = function() end
        }
    end
    if prompt == "disconnect" then
        local event_number = 0
        return {
            next = function()
                event_number = event_number + 1
                if event_number == 1 then
                    coroutine.yield("client_io")
                    return { type = "delta", content = "partial" }
                end
                return {
                    type = "completed",
                    response = {
                        message = { role = "assistant", content = "complete" },
                        model = "service-test-chat-model"
                    }
                }
            end,
            close = function()
                chat_disconnect_closed = true
            end
        }
    end
    return native_chat_stream(self, messages, options)
end
local runtime = Aither.new({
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
    chat_provider = chat_provider,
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
local original_stderr = io.stderr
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
local function capture_stderr()
    local parts = {}
    io.stderr = {
        write = function(_, ...)
            for index = 1, select("#", ...) do
                parts[#parts + 1] = tostring(select(index, ...))
            end
            return io.stderr
        end,
        flush = function()
            return true
        end
    }
    return function()
        return table.concat(parts)
    end
end
local error_logs = capture_stderr()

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
        if target_server ~= chat_provider_server then
            chat_provider_server:serve_once()
        end
    end
    assert(served, "timed out serving " .. description)

    local chunks = {}
    local completed = false
    started_at = NativeTransport.monotonic_ms()
    while not completed
        and NativeTransport.monotonic_ms() - started_at < 3000 do
        target_server:serve_once()
        if target_server ~= chat_provider_server then
            chat_provider_server:serve_once()
        end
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

chat_provider_ready = false
status, response = send_request("GET", "/readyz")
assert(status == 503 and response.error.code == "provider_unavailable")
assert(response.error.message == "Chat provider is unavailable")
chat_provider_ready = true

chat_readiness_failure = true
status, response = send_request("GET", "/readyz")
assert(status == 503 and response.error.code == "provider_unavailable")
assert(response.error.message == "Chat provider is unavailable")
chat_readiness_failure = false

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

-- The in-memory store accepts mixed dimensions, so this fails on
-- capacity (the store already holds two documents), not dimensions.
status, response = post("/v1/documents/index", {
    documents = JSON.array({
        { id = "wrong-dimensions", text = "different-dimension" }
    })
})
assert(status == 409 and response.error.code == "vector_store_capacity_exceeded")

status, response = post("/v1/retrieve", {
    query = "second",
    limit = 2
})
assert(status == 200 and #response.results == 2)
assert(response.results[1].document.id == "second")
assert(response.results[1].document.metadata == nil)
assert(response.results[2].document.metadata.source == "test")

status, response = post("/v1/retrieve", {
    query = "document",
    limit = 2,
    filter = { source = "test" }
})
assert(status == 200 and #response.results == 1)
assert(response.results[1].document.id == "first")

status, response = post("/v1/retrieve", {
    query = "document",
    limit = 2,
    filter = { source = { nested = true } }
})
assert(status == 400 and response.error.code == "invalid_request")

-- min_score thresholds in the store's own scale; unknown fields are
-- rejected instead of silently ignored.
status, response = post("/v1/retrieve", {
    query = "second",
    limit = 2,
    min_score = -100
})
assert(status == 200 and #response.results == 2)
status, response = post("/v1/retrieve", {
    query = "second",
    limit = 2,
    min_score = 100
})
assert(status == 200 and #response.results == 0)
status, response = post("/v1/retrieve", {
    query = "second",
    limit = 2,
    min_score = "high"
})
assert(status == 400 and response.error.code == "invalid_request")
status, response = post("/v1/retrieve", {
    query = "second",
    limit = 2,
    hybrid = true
})
assert(status == 400 and response.error.code == "invalid_request")
assert(response.error.message:find("hybrid", 1, true))

status, response = post("/v1/documents/embedding-index-status", {})
assert(status == 200)
assert(response.model == "service-test-model")
assert(response.dimensions == 2)
assert(response.total == 2 and response.matching == 2)
assert(response.stale == 0 and JSON.is_array(response.stale_models))
assert(response.tombstones == 0)
assert(response.target_accepts_dimensions == true)

status, response = post("/v1/documents/reindex", {
    options = { batch_size = 1 }
})
assert(status == 200)
assert(response.scanned == 2 and response.reindexed == 0)
assert(response.skipped_matching == 2 and response.deleted_stale == 0)
assert(response.skipped_tombstoned == 0)

status, response = post("/v1/documents/reindex", {
    options = { source = { provider = "postgres" } }
})
assert(status == 400 and response.error.code == "invalid_request")
assert(response.error.message:find("embedded Runtime", 1, true))

status, response = post("/v1/documents/delete", {
    ids = JSON.array({ "first", "second" })
})
assert(status == 200 and response.deleted == 2)

-- Tombstones from the delete above are visible in status and prune
-- only past the retention window.
status, response = post("/v1/documents/embedding-index-status", {})
assert(status == 200 and response.tombstones == 2)
status, response = post("/v1/documents/prune-tombstones", {
    options = { retention_seconds = 100000000 }
})
assert(status == 200 and response.pruned == 0)
assert(response.backfilled == 0)
status, response = post("/v1/documents/prune-tombstones", {
    options = { retention_seconds = -1 }
})
assert(status == 400 and response.error.code == "invalid_request")
status, response = post("/v1/documents/prune-tombstones", {
    options = { retention_seconds = 0 }
})
assert(status == 200 and response.pruned == 2)
status, response = post("/v1/documents/embedding-index-status", {})
assert(status == 200 and response.tombstones == 0)

status, response = post("/v1/documents/delete", {
    ids = JSON.array({ "first", "first" })
})
assert(status == 400 and response.error.code == "invalid_request")

status, response = post("/v1/retrieve", {
    query = "second",
    limit = 2
})
assert(status == 200 and #response.results == 0)

status, response = post("/v1/documents/index", {
    documents = JSON.array({
        { id = "chunked", text = "alpha beta gamma" }
    }),
    options = { chunking = { max_chars = 12, overlap_chars = 0 } }
})
assert(status == 200 and response.indexed == 2)

status, response = post("/v1/retrieve", {
    query = "alpha",
    limit = 2,
    filter = { aither_source_id = "chunked" }
})
assert(status == 200 and #response.results == 2)

status, response = post("/v1/documents/index", {
    documents = JSON.array({
        { id = "bad-options", text = "bad options" }
    }),
    options = { chunking = { max_chars = 0 } }
})
assert(status == 400 and response.error.code == "invalid_request")

status, response = post("/v1/documents/delete", {
    ids = JSON.array({ "chunked#chunk-1", "chunked#chunk-2" })
})
assert(status == 200 and response.deleted == 2)

status, response, response_headers = post("/v1/chat", {
    messages = JSON.array({
        { role = "system", content = "Be concise." },
        { role = "user", content = "service-chat-prompt" }
    }),
    options = { temperature = 0.25 }
})
assert(status == 200)
assert(response.message.role == "assistant")
assert(response.message.content == "Hello from chat")
assert(response.model == "service-test-chat-model")
assert(response.finish_reason == "stop")
assert(response.usage.total_tokens == 4,
    "total_tokens=" .. tostring(response.usage.total_tokens))
assert(chat_generation_options.temperature == 0.25)
assert(not response_headers:lower():find("service%-chat%-prompt"))

status, response, response_headers = post("/v1/chat/stream", {
    messages = JSON.array({
        { role = "user", content = "stream-chat-prompt" }
    })
})
assert(status == 200 and type(response) == "string")
assert(response_headers:find("Content-Type: text/event-stream; charset=utf-8", 1, true))
assert(response_headers:find("Cache-Control: no-cache", 1, true))
assert(not response_headers:lower():find("content%-length"))
assert(response:find('event: delta\ndata: {"content":"Hello "}\n\n', 1, true))
assert(response:find("event: completed\ndata: ", 1, true))
assert(response:find('"content":"Hello from chat"', 1, true))

status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "x" } }),
    model = "client-selected-model"
})
assert(status == 400 and response.error.code == "invalid_request")
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "tool", content = "unsupported" } })
})
assert(status == 400 and response.error.code == "invalid_request")
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = { "multimodal" } } })
})
assert(status == 400 and response.error.code == "invalid_content")
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "x" } }),
    options = { tools = JSON.array() }
})
assert(status == 400 and response.error.code == "invalid_request")
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "x" } }),
    options = { nested = { _aither_transport = "forbidden" } }
})
assert(status == 400 and response.error.code == "invalid_request")

local excessive_messages = JSON.array()
for index = 1, 129 do
    excessive_messages[index] = { role = "user", content = "x" }
end
local chat_routes = Routes.new(runtime, { metrics = metrics })
status, response = chat_routes({
    method = "POST",
    path = "/v1/chat",
    body = JSON.encode({ messages = excessive_messages })
}, {})
assert(status == 400 and response.error.message:find("maximum count", 1, true))

local oversized_chat = JSON.encode({
    messages = JSON.array({
        { role = "user", content = string.rep("x", 256 * 1024 + 1) }
    })
})
status, response = chat_routes({
    method = "POST",
    path = "/v1/chat",
    body = oversized_chat
}, {})
assert(status == 400 and response.error.message:find("aggregate text size", 1, true))

status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "provider-failure" } })
})
assert(status == 502 and response.error.code == "upstream_error")
assert(response.error.message == "Chat provider returned an error")
assert(not JSON.encode(response):find("provider-failure", 1, true))
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "typed-provider-failure" } })
})
assert(status == 502 and response.error.code == "upstream_error")
assert(response.error.message == "Chat provider returned an error")
assert(not JSON.encode(response):find("sensitive chat provider detail", 1, true))
status, response = post("/v1/chat", {
    messages = JSON.array({
        { role = "user", content = "upstream-server-error" }
    })
})
assert(status == 503 and response.error.code == "provider_unavailable")
-- The service error body carries the same registry code the
-- embedded SDKs report for the same failure (#357), with the
-- provider detail redacted.
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "auth-failure" } })
})
assert(status == 502 and response.error.code == "provider_auth_failed")
assert(not JSON.encode(response):find("sensitive credential detail", 1, true))
status, response = post("/v1/chat", {
    messages = JSON.array({
        { role = "user", content = "rate-limit-failure" }
    })
})
assert(status == 429 and response.error.code == "rate_limited")
assert(not JSON.encode(response):find("sensitive rate limit detail", 1, true))
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "deadline" } })
})
assert(status == 408 and response.error.code == "request_timeout")
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "queue-full" } })
})
assert(status == 503 and response.error.code == "service_busy")

status, response = post("/v1/chat/stream", {
    messages = JSON.array({ { role = "user", content = "stream-failure" } })
})
assert(status == 200 and type(response) == "string")
assert(response:find("event: delta", 1, true))
assert(response:find('"code":"upstream_error"', 1, true))
assert(not response:find("sensitive prompt stream failure", 1, true))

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
status, response, response_headers = post(
    "/v1/embeddings",
    { input = "typed-provider-failure" }
)
assert(status == 502 and response.error.code == "upstream_error")
assert(response.error.message == "Embedding provider returned an error")
assert(not JSON.encode(response):find("sensitive embedding provider detail", 1, true))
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

chat_generation_started = nil
local chat_body = JSON.encode({
    messages = JSON.array({ { role = "user", content = "slow-chat" } })
})
local slow_chat_id = submit_parallel_request(
    "POST /v1/chat HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. port .. "\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: " .. #chat_body .. "\r\n\r\n"
        .. chat_body
)
local chat_health_id
parallel_responses[slow_chat_id] = { chunks = {} }
parallel_deadline = NativeTransport.monotonic_ms() + 5000
while NativeTransport.monotonic_ms() < parallel_deadline do
    server:serve_once()
    delayed_provider_server:serve_once()
    chat_provider_server:serve_once()

    if chat_generation_started and not chat_health_id then
        chat_health_id = submit_parallel_request(
            "GET /healthz HTTP/1.1\r\n"
                .. "Host: 127.0.0.1:" .. port .. "\r\n"
                .. "Content-Length: 0\r\n\r\n"
        )
        parallel_responses[chat_health_id] = { chunks = {} }
    end

    for _, event in ipairs(parallel_pool:poll()) do
        local state = parallel_responses[event.id]
        if state then
            if event.type == "data" then
                state.chunks[#state.chunks + 1] = event.data
            elseif event.type == "completed" then
                state.completed_at = NativeTransport.monotonic_ms()
            elseif event.type == "failed" then
                error("parallel chat request failed: " .. tostring(event.error))
            end
        end
    end

    if chat_health_id
        and parallel_responses[slow_chat_id].completed_at
        and parallel_responses[chat_health_id].completed_at then
        break
    end
end
assert(chat_generation_started, "slow chat generation did not start")
assert(chat_health_id, "health was not admitted during chat generation")
assert(parallel_responses[slow_chat_id].completed_at, "slow chat did not complete")
assert(parallel_responses[chat_health_id].completed_at, "chat health did not complete")
assert(
    parallel_responses[chat_health_id].completed_at
        < parallel_responses[slow_chat_id].completed_at,
    "health request was blocked behind chat generation"
)
status, response = decode_parallel_response(parallel_responses[slow_chat_id])
assert(status == 200 and response.message.content == "Hello from chat")
status, response = decode_parallel_response(parallel_responses[chat_health_id])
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
assert(response:find(
    'aither_chat_operations_total{route="/v1/chat",result="success"}',
    1,
    true
))
assert(response:find(
    'aither_chat_operations_total{route="/v1/chat/stream",result="success"}',
    1,
    true
))
assert(response:find(
    'aither_chat_operations_total{route="/v1/chat",result="busy"}',
    1,
    true
))
assert(not response:find("service-test-chat-model", 1, true))
assert(not response:find("service-chat-prompt", 1, true))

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
        log_format = "keyvalue",
        service_token = "service-test-token-0123456789abcdef"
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
-- A query string on a public probe must not break routing or turn the
-- request into an authenticated one.
status, response = exchange(
    "GET /healthz?probe=1 HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. external_port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "external health check with query string",
    external_server,
    external_pool
)
assert(status == 200 and response.status == "ok")
status, response = exchange(
    "GET /readyz?probe=1 HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. external_port .. "\r\n"
        .. "Content-Length: 0\r\n\r\n",
    "external readiness check with query string",
    external_server,
    external_pool
)
assert(status == 200 and response.status == "ready")
local external_chat_body = JSON.encode({
    messages = JSON.array({ { role = "user", content = "authorized-chat" } })
})
local external_chat_request =
    "POST /v1/chat HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. external_port .. "\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: " .. #external_chat_body .. "\r\n\r\n"
        .. external_chat_body
status, response = exchange(
    external_chat_request,
    "unauthenticated external chat",
    external_server,
    external_pool
)
assert(status == 401 and response.error.code == "unauthorized")
status, response = exchange(
    "POST /v1/chat HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. external_port .. "\r\n"
        .. "Authorization: Bearer service-test-token-0123456789abcdef\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: " .. #external_chat_body .. "\r\n\r\n"
        .. external_chat_body,
    "authenticated external chat",
    external_server,
    external_pool
)
assert(status == 200 and response.message.content == "Hello from chat")
external_pool:close()
external_server:close()
local captured_keyvalue_logs = keyvalue_logs()
assert(captured_keyvalue_logs:find(
    "request_id=[^ ]+ route=/metrics status=401 duration_ms=%d+"
))

chat_disconnect_closed = false
local disconnect_body = JSON.encode({
    messages = JSON.array({ { role = "user", content = "disconnect" } })
})
local disconnect_channel = {
    incoming = "POST /v1/chat/stream HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. port .. "\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: " .. #disconnect_body .. "\r\n\r\n"
        .. disconnect_body,
    send_count = 0,
    receive = function(self)
        local incoming = self.incoming
        self.incoming = nil
        return incoming
    end,
    send = function(self, data)
        self.send_count = self.send_count + 1
        if self.send_count > 1 then
            error("simulated client disconnect")
        end
        self.headers = data
    end,
    close = function(self)
        self.closed = true
    end
}
local disconnect_listener = server.listener
local disconnect_accepted = false
server.listener = {
    accept = function()
        if not disconnect_accepted then
            disconnect_accepted = true
            return disconnect_channel
        end
    end,
    port = function()
        return disconnect_listener:port()
    end,
    close = function() end
}
server:serve_once()
assert(disconnect_channel.headers:find("text/event%-stream"))
assert(not chat_disconnect_closed, "stream closed before a client disconnect")
server:serve_once()
server.listener = disconnect_listener
assert(disconnect_channel.closed, "disconnected response channel was not closed")
assert(chat_disconnect_closed, "chat stream was not closed after client disconnect")
assert(server.active_count == 0, "disconnected chat stream task did not finish")

-- A client that disconnects while the provider call is still in
-- flight cancels that call instead of letting it run to completion:
-- the task must finish well before the provider's 2 s delay ends,
-- for both the streaming and the non-streaming chat routes.
for _, route in ipairs({ "/v1/chat", "/v1/chat/stream" }) do
    local slow_body = JSON.encode({
        messages = JSON.array({ { role = "user", content = "slower-chat" } })
    })
    local cancelled_before = metrics.chat_operations[route]
        and metrics.chat_operations[route].cancelled or 0
    local client = NativeTransport.open_tcp("127.0.0.1", port, 1000)
    client:send(
        "POST " .. route .. " HTTP/1.1\r\n"
            .. "Host: 127.0.0.1:" .. port .. "\r\n"
            .. "Content-Type: application/json\r\n"
            .. "Content-Length: " .. #slow_body .. "\r\n\r\n"
            .. slow_body,
        1000
    )
    local disconnect_started = NativeTransport.monotonic_ms()
    client:close()
    local deadline = disconnect_started + 2000
    local cancelled_after = cancelled_before
    while cancelled_after == cancelled_before
        and NativeTransport.monotonic_ms() < deadline do
        server:serve_once()
        chat_provider_server:serve_once()
        NativeTransport.sleep_ms(5)
        cancelled_after = metrics.chat_operations[route]
            and metrics.chat_operations[route].cancelled or 0
    end
    local elapsed = NativeTransport.monotonic_ms() - disconnect_started
    assert(cancelled_after == cancelled_before + 1,
        "disconnect was not recorded as cancelled for " .. route)
    assert(server.active_count == 0,
        "disconnected " .. route .. " task did not finish")
    assert(elapsed < 1500,
        "disconnect did not cancel the in-flight provider call for "
            .. route .. " (took " .. elapsed .. " ms)")
end

-- The same disconnect contract covers retrieval: the query embedding
-- is cancelled in flight instead of running to the provider delay.
do
    local retrieve_body = JSON.encode({ query = "slow", limit = 1 })
    local client = NativeTransport.open_tcp("127.0.0.1", port, 1000)
    client:send(
        "POST /v1/retrieve HTTP/1.1\r\n"
            .. "Host: 127.0.0.1:" .. port .. "\r\n"
            .. "Content-Type: application/json\r\n"
            .. "Content-Length: " .. #retrieve_body .. "\r\n\r\n"
            .. retrieve_body,
        1000
    )
    local disconnect_started = NativeTransport.monotonic_ms()
    client:close()
    local deadline = disconnect_started + 2000
    while server.active_count > 0
        and NativeTransport.monotonic_ms() < deadline do
        server:serve_once()
        delayed_provider_server:serve_once()
        NativeTransport.sleep_ms(5)
    end
    local elapsed = NativeTransport.monotonic_ms() - disconnect_started
    assert(server.active_count == 0,
        "disconnected retrieve task did not finish")
    assert(elapsed < 350,
        "disconnect did not cancel the in-flight query embedding (took "
            .. elapsed .. " ms)")
end

local all_service_logs = captured_json_logs .. captured_keyvalue_logs
assert(not all_service_logs:find("service%-chat%-prompt"))
assert(not all_service_logs:find("provider%-failure"))
assert(not all_service_logs:find("stream%-failure"))
local captured_error_logs = error_logs()
assert(not captured_error_logs:find("sensitive prompt", 1, true))
assert(not captured_error_logs:find("sensitive chat readiness failure", 1, true))
assert(not captured_error_logs:find("sensitive prompt stream failure", 1, true))
io.stdout = original_stdout
io.stderr = original_stderr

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
