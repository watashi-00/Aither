local JSON = require("aither.codecs.json")
local Errors = require("aither.errors")
local HTTPParser = require("aither.service.http_parser")
local Metrics = require("aither.service.metrics")
local NativeTransport = require("aither.transport.native")
local ServiceUtils = require("aither.service.utils")
local WorkerTransport = require("aither.transport.worker_pool")
local Validation = require("aither.utils.validation")

local HTTPServer = {}
HTTPServer.__index = HTTPServer

local DEFAULT_OPTIONS = {
    host = "127.0.0.1",
    port = 8080,
    backlog = 512,
    accept_wait_ms = 10,
    request_timeout_ms = 30000,
    header_timeout_ms = 5000,
    max_request_bytes = 1024 * 1024,
    max_header_bytes = 16 * 1024,
    max_headers = 100,
    max_concurrent_requests = 128,
    worker_count = 4,
    log_format = "json"
}

local MAX_SERVICE_TOKEN_BYTES = 1024
local HEALTH_PROBE_LIMIT = 2
local HEALTH_PROBE_TIMEOUT_MS = 100
local OVERLOAD_RESPONSE_TIMEOUT_MS = 10
local MAX_CLIENT_TASKS_PER_TICK = 32
local MAX_REJECTIONS_PER_TICK = 4
local ACCEPT_BATCH_LIMIT = 128

local STATUS_REASONS = {
    [200] = "OK",
    [400] = "Bad Request",
    [404] = "Not Found",
    [405] = "Method Not Allowed",
    [408] = "Request Timeout",
    [409] = "Conflict",
    [413] = "Payload Too Large",
    [415] = "Unsupported Media Type",
    [431] = "Request Header Fields Too Large",
    [401] = "Unauthorized",
    [403] = "Forbidden",
    [429] = "Too Many Requests",
    [500] = "Internal Server Error",
    [502] = "Bad Gateway",
    [503] = "Service Unavailable"
}

local function error_body(code, message)
    return {
        error = {
            code = code,
            message = message
        }
    }
end

local function is_embedding_route(request)
    return request.path == "/v1/embeddings"
        or request.path == "/v1/documents/index"
        or request.path == "/v1/documents/embedding-index-status"
        or request.path == "/v1/documents/reindex"
        or request.path == "/v1/retrieve"
end

local function is_chat_route(request)
    return request.path == "/v1/chat"
        or request.path == "/v1/chat/stream"
        or request.path == "/v1/agent/run"
end

local function handler_error_response(request, failure)
    if Errors.is(failure) then
        if failure.kind == "provider_auth_failed" then
            -- The body carries the same registry code the embedded
            -- SDKs report for this failure; the provider detail and
            -- credentials stay out of the message.
            return 502, error_body(
                "provider_auth_failed",
                "Chat provider rejected the configured credentials"
            )
        end
        if failure.kind == "rate_limited" then
            return 429, error_body(
                "rate_limited",
                "Chat provider rate limited the request"
            )
        end
        if failure.kind == "busy" and is_chat_route(request) then
            return 503, error_body(
                "service_busy",
                "The service is at its request capacity"
            )
        end
        if failure.kind == "timeout" then
            if is_chat_route(request) then
                return 408, error_body(
                    "request_timeout",
                    "Chat provider operation timed out"
                )
            end
            if is_embedding_route(request) then
                return 503, error_body(
                    "provider_unavailable",
                    "Embedding provider is unavailable"
                )
            end
        elseif failure.kind == "transport"
            or (failure.kind == "upstream_http"
                and type(failure.status) == "number"
                and failure.status >= 500) then
            if is_chat_route(request) then
                return 503, error_body(
                    "provider_unavailable",
                    "Chat provider is unavailable"
                )
            end
            if is_embedding_route(request) then
                return 503, error_body(
                    "provider_unavailable",
                    "Embedding provider is unavailable"
                )
            end
        elseif failure.kind == "upstream_http" then
            if is_chat_route(request) then
                return 502, error_body(
                    "upstream_error",
                    "Chat provider returned an error"
                )
            end
            if is_embedding_route(request) then
                return 502, error_body(
                    "upstream_error",
                    "Embedding provider returned an error"
                )
            end
        elseif failure.kind == "provider" then
            if is_chat_route(request) then
                return 502, error_body(
                    "upstream_error",
                    "Chat provider returned an error"
                )
            end
            if is_embedding_route(request) then
                return 502, error_body(
                    "upstream_error",
                    "Embedding provider returned an error"
                )
            end
        elseif failure.kind == "vector_store" then
            return 500, error_body(
                "internal_error",
                "The request could not be completed"
            )
        end
    end

    if is_chat_route(request) then
        return 502, error_body("upstream_error", "Chat provider returned an error")
    end
    if is_embedding_route(request) then
        return 502, error_body("upstream_error", "Embedding provider returned an error")
    end
    return 500, error_body("internal_error", "The request could not be completed")
end

local function bad_request(status, code, message)
    return nil, status, error_body(code, message)
end

local function receive_chunk(channel, timeout_ms, capacity)
    local receive = channel.try_receive or channel.receive
    local ok, chunk, read_status
    if receive == channel.try_receive then
        ok, chunk, read_status = pcall(receive, channel, capacity or 8192)
    else
        ok, chunk, read_status = pcall(receive, channel, capacity or 8192, timeout_ms)
    end
    if not ok then
        local message = tostring(chunk)
        local normalized_message = message:lower()
        if normalized_message:find("timeout", 1, true)
            or normalized_message:find("timed out", 1, true) then
            return nil, "pending"
        end
        error(message, 0)
    end
    if read_status == "pending" then
        return nil, "pending"
    end
    return chunk
end

local function remaining_request_timeout(deadline_ms)
    local remaining_ms = deadline_ms - NativeTransport.monotonic_ms()
    if remaining_ms <= 0 then
        return nil
    end
    return math.max(1, math.ceil(remaining_ms))
end

local function constant_time_token_match(expected, authorization)
    if type(expected) ~= "string" or type(authorization) ~= "string" then
        return false
    end
    local scheme, supplied = authorization:match("^([%a]+)[ \t]+(.+)$")
    if not scheme or scheme:lower() ~= "bearer" or #supplied > MAX_SERVICE_TOKEN_BYTES then
        return false
    end

    local difference = #expected ~ #supplied
    for index = 1, MAX_SERVICE_TOKEN_BYTES do
        local expected_byte = expected:byte(index) or 0
        local supplied_byte = supplied:byte(index) or 0
        difference = difference | (expected_byte ~ supplied_byte)
    end
    return difference == 0
end

local function is_public_health_request(request)
    return request.method == "GET"
        and request.content_length == 0
        and (request.path == "/healthz" or request.path == "/readyz")
end

-- Bearer token scopes. observe reads metrics and persistence status,
-- data calls chat, embeddings, documents, and retrieval, tools
-- additionally executes operator-allowlisted tools named by a chat or
-- agent request, and admin triggers operational actions such as a
-- persistence retry. The legacy single service_token carries every
-- scope; scoped tokens carry only the scopes they were issued with.
local TOKEN_SCOPES = {
    observe = true,
    data = true,
    tools = true,
    admin = true
}

local function all_scopes()
    return { observe = true, data = true, tools = true, admin = true }
end

local function normalize_service_tokens(options)
    local tokens = {}
    local by_value = {}
    local function add(token, scopes)
        if not Validation.is_bearer_token(token) then
            error(
                "HTTP server service tokens must be bearer "
                    .. "tokens of between 32 and 1024 bytes",
                3
            )
        end
        local entry = by_value[token]
        if not entry then
            entry = { token = token, scopes = {} }
            by_value[token] = entry
            tokens[#tokens + 1] = entry
        end
        for scope in pairs(scopes) do
            entry.scopes[scope] = true
        end
    end
    if options.service_token ~= nil then
        add(options.service_token, all_scopes())
    end
    if options.service_tokens ~= nil then
        if type(options.service_tokens) ~= "table" then
            error("HTTP server service_tokens must be an array", 3)
        end
        for _, entry in ipairs(options.service_tokens) do
            if type(entry) ~= "table"
                or type(entry.scopes) ~= "table"
                or #entry.scopes == 0 then
                error(
                    "HTTP server service_tokens entries require a token "
                        .. "and a non-empty scopes array",
                    3
                )
            end
            local scopes = {}
            for _, scope in ipairs(entry.scopes) do
                if not TOKEN_SCOPES[scope] then
                    error(
                        "Unknown service token scope: " .. tostring(scope),
                        3
                    )
                end
                scopes[scope] = true
            end
            add(entry.token, scopes)
        end
    end
    return tokens
end

-- Scopes that satisfy a route. Chat and agent routes accept data or
-- tools, because a tools token is issued for those routes and the
-- handler still requires tools before executing a named tool.
local function required_scopes(request)
    if request.path == "/metrics"
        or (request.path == "/v1/persistence"
            and request.method == "GET") then
        return { "observe" }
    end
    if request.path == "/v1/persistence/retry" then
        return { "admin" }
    end
    if request.path == "/v1/chat"
        or request.path == "/v1/chat/stream"
        or request.path == "/v1/agent/run" then
        return { "data", "tools" }
    end
    if request.path == "/v1/embeddings"
        or request.path == "/v1/retrieve"
        or request.path:sub(1, 14) == "/v1/documents/" then
        return { "data" }
    end
    return nil
end

-- Returns the scope set the request carries, or nil when a token is
-- required and none matched. Every configured token is compared so
-- the match does not leak which entry matched through timing.
local function authenticate(self, request)
    if is_public_health_request(request) then
        return {}
    end
    local tokens = self.options.service_tokens
    if #tokens == 0 then
        if request.path == "/metrics"
            and self.options.host ~= "127.0.0.1"
            and self.options.host ~= "::1" then
            return nil
        end
        return all_scopes()
    end
    local matched = nil
    for _, entry in ipairs(tokens) do
        if constant_time_token_match(
            entry.token, request.headers.authorization) then
            matched = matched or {}
            for scope in pairs(entry.scopes) do
                matched[scope] = true
            end
        end
    end
    return matched
end

local function receive_request_chunk(
    channel,
    options,
    deadline_ms,
    timeout_code,
    timeout_message
)
    while true do
        local timeout_ms = remaining_request_timeout(deadline_ms)
        if timeout_ms == nil then
            return nil, 408, timeout_code, timeout_message
        end
        local chunk, status, code, message = receive_chunk(
            channel,
            math.min(timeout_ms, options.request_timeout_ms, 1)
        )
        if status ~= "pending" then
            return chunk, status, code, message
        end
        if remaining_request_timeout(deadline_ms) == nil then
            return nil, 408, timeout_code, timeout_message
        end
        coroutine.yield("client_io")
    end
end

local function read_request_headers(
    channel,
    options,
    request_deadline_ms,
    expected_port,
    task
)
    local health_probe = task.health_probe
    local header_timeout_ms = health_probe
        and HEALTH_PROBE_TIMEOUT_MS
        or options.header_timeout_ms
    local header_deadline_ms = math.min(
        request_deadline_ms,
        task.accepted_at_ms + header_timeout_ms
    )
    local timeout_code = header_deadline_ms < request_deadline_ms
        and "header_timeout"
        or "request_timeout"
    local timeout_message = timeout_code == "header_timeout"
        and "Request headers timed out"
        or "Request timed out"
    local buffer = ""
    local header_end
    while not header_end do
        local chunk, status, code, message =
            receive_request_chunk(
                channel,
                options,
                header_deadline_ms,
                timeout_code,
                timeout_message
            )
        if status then
            return bad_request(status, code, message)
        end
        if chunk == nil then
            return bad_request(400, "invalid_request", "Request ended before its headers were complete")
        end
        task.request_bytes_received = true
        if health_probe then
            task.health_probe_has_data = true
        end
        buffer = buffer .. chunk
        if health_probe then
            local request_line_end = buffer:find("\r\n", 1, true)
            if request_line_end then
                local request_line = HTTPParser.parse_request_line(
                    buffer:sub(1, request_line_end - 1)
                )
                if not request_line
                    or request_line.method ~= "GET"
                    or (request_line.path ~= "/healthz"
                        and request_line.path ~= "/readyz") then
                    return bad_request(
                        503,
                        "service_busy",
                        "The service is at its request capacity"
                    )
                end
            end
        end
        header_end = buffer:find("\r\n\r\n", 1, true)
        if not header_end and #buffer > options.max_header_bytes then
            return bad_request(431, "headers_too_large", "Request headers exceed the configured limit")
        end
    end

    local request, body_buffer_or_status, error_code, error_message =
        HTTPParser.parse_head(buffer, expected_port, options)
    if not request then
        return bad_request(body_buffer_or_status, error_code, error_message)
    end
    local content_length = request.content_length
    if health_probe
        and (request.method ~= "GET"
            or (request.path ~= "/healthz" and request.path ~= "/readyz")
            or content_length ~= 0) then
        return bad_request(503, "service_busy", "The service is at its request capacity")
    end

    request.body_buffer = body_buffer_or_status
    return request
end

local function read_request_body(channel, options, request, deadline_ms)
    local content_length = request.content_length
    local body = request.body_buffer
    while #body < content_length do
        local chunk, status, code, message =
            receive_request_chunk(
                channel,
                options,
                deadline_ms,
                "request_timeout",
                "Request timed out"
            )
        if status then
            return bad_request(status, code, message)
        end
        if chunk == nil then
            return bad_request(400, "invalid_request", "Request body ended before Content-Length bytes arrived")
        end
        body = body .. chunk
    end

    request.body = body:sub(1, content_length)
    request.content_length = nil
    request.body_buffer = nil
    return request
end

local function write_response(channel, status, body, headers, timeout_ms)
    local encoded = type(body) == "string" and body or JSON.encode(body)
    local response_headers = {
        "HTTP/1.1 " .. status .. " " .. (STATUS_REASONS[status] or "Unknown"),
        "Content-Type: application/json; charset=utf-8",
        "Content-Length: " .. #encoded,
        "Connection: close",
        "X-Content-Type-Options: nosniff"
    }
    for name, value in pairs(headers or {}) do
        if name:lower() == "content-type" then
            response_headers[2] = name .. ": " .. value
        else
            response_headers[#response_headers + 1] = name .. ": " .. value
        end
    end
    channel:send(table.concat(response_headers, "\r\n") .. "\r\n\r\n" .. encoded, timeout_ms)
end

local function write_stream_response(channel, status, response, headers, timeout_ms)
    local response_headers = {
        "HTTP/1.1 " .. status .. " " .. (STATUS_REASONS[status] or "Unknown"),
        "Content-Type: text/event-stream; charset=utf-8",
        "Cache-Control: no-cache",
        "Connection: close",
        "X-Content-Type-Options: nosniff"
    }
    for name, value in pairs(headers or {}) do
        local normalized_name = name:lower()
        if normalized_name == "content-length"
            or normalized_name == "transfer-encoding" then
            error("Streaming responses cannot set HTTP body framing headers", 2)
        end
        if normalized_name == "content-type" then
            response_headers[2] = name .. ": " .. value
        else
            response_headers[#response_headers + 1] = name .. ": " .. value
        end
    end
    channel:send(table.concat(response_headers, "\r\n") .. "\r\n\r\n", timeout_ms)

    while true do
        local chunk = response.stream:next()
        if chunk == nil then
            return
        end
        if type(chunk) ~= "string" then
            error("Streaming response returned a non-string event", 2)
        end
        channel:send(chunk, timeout_ms)
    end
end

function HTTPServer.new(handler, options)
    if type(handler) ~= "function" then
        error("HTTP server handler must be a function", 2)
    end
    if options ~= nil and type(options) ~= "table" then
        error("HTTP server options must be a table", 2)
    end
    options = options or {}

    local normalized = {}
    for key, default in pairs(DEFAULT_OPTIONS) do
        normalized[key] = options[key]
        if normalized[key] == nil then
            normalized[key] = default
        end
    end
    normalized.service_tokens = normalize_service_tokens(options)
    normalized.metrics = options.metrics or Metrics.new()
    if not Validation.is_non_empty_string(normalized.host) then
        error("HTTP server host must be a non-empty string", 2)
    end
    if not Validation.is_integer_in_range(normalized.port, 0, 65535) then
        error("HTTP server port must be an integer between 0 and 65535", 2)
    end
    if not Validation.is_integer_in_range(normalized.backlog, 1, 1024) then
        error("HTTP server backlog must be an integer between 1 and 1024", 2)
    end
    if not Validation.is_integer_in_range(normalized.accept_wait_ms, 1, 60000) then
        error("HTTP server accept_wait_ms must be between 1 and 60000", 2)
    end
    if not Validation.is_integer_in_range(normalized.request_timeout_ms, 1, 4294967295) then
        error("HTTP server request_timeout_ms must be a positive 32-bit integer", 2)
    end
    if not Validation.is_integer_in_range(normalized.header_timeout_ms, 1, 4294967295) then
        error("HTTP server header_timeout_ms must be a positive 32-bit integer", 2)
    end
    if not Validation.is_integer_in_range(
        normalized.max_request_bytes,
        1,
        16 * 1024 * 1024
    ) then
        error("HTTP server max_request_bytes must be between 1 and 16 MiB", 2)
    end
    if not Validation.is_integer_in_range(
        normalized.max_header_bytes,
        1,
        1024 * 1024
    ) then
        error("HTTP server max_header_bytes must be between 1 byte and 1 MiB", 2)
    end
    if not Validation.is_integer_in_range(
        normalized.max_headers,
        1,
        10000
    ) then
        error("HTTP server max_headers must be between 1 and 10000", 2)
    end
    if not Validation.is_integer_in_range(
        normalized.max_concurrent_requests,
        1,
        1024
    ) then
        error("HTTP server max_concurrent_requests must be between 1 and 1024", 2)
    end
    if not Validation.is_integer_in_range(normalized.worker_count, 1, 256)
        or normalized.worker_count > normalized.max_concurrent_requests then
        error("HTTP server worker_count must be between 1 and max_concurrent_requests", 2)
    end
    if normalized.service_token ~= nil
        and not Validation.is_bearer_token(normalized.service_token) then
        error("HTTP server service_token must be a bearer token of between 32 and 1024 bytes", 2)
    end
    if normalized.log_format ~= "json" and normalized.log_format ~= "keyvalue" then
        error("HTTP server log_format must be 'json' or 'keyvalue'", 2)
    end
    if type(normalized.metrics) ~= "table"
        or type(normalized.metrics.record_request) ~= "function"
        or type(normalized.metrics.request_started) ~= "function"
        or type(normalized.metrics.request_finished) ~= "function"
        or type(normalized.metrics.record_busy_rejection) ~= "function" then
        error("HTTP server requires a valid service metrics collector", 2)
    end

    local listener = NativeTransport.listen_tcp(
        normalized.host,
        normalized.port,
        normalized.backlog
    )
    -- Twice the request bound, for the same completing-task overlap
    -- the Runtime execution pool documents: a handler slot frees
    -- before its native provider task observes EOF or cancellation,
    -- and the replacement request must queue in the pool instead of
    -- failing with transport QUEUE_FULL.
    local pool_ok, worker_pool = pcall(
        NativeTransport.new_worker_pool,
        normalized.worker_count,
        normalized.max_concurrent_requests * 2,
        normalized.max_concurrent_requests * 2
    )
    if not pool_ok then
        listener:close()
        error(worker_pool, 0)
    end

    local self = setmetatable({
        handler = handler,
        options = normalized,
        metrics = normalized.metrics,
        listener = listener,
        worker_pool = worker_pool,
        tasks = {},
        pending_rejections = {},
        pending_rejection_head = 1,
        pending_rejection_tail = 0,
        native_tasks = {},
        active_count = 0,
        health_probe_count = 0,
        last_client_task_id = 0,
        next_task_id = 0,
        next_request_id = 0,
        accepting = true
    }, HTTPServer)
    return self
end

function HTTPServer:port()
    if not self.listener then
        error("HTTP server is closed", 2)
    end
    return self.listener:port()
end

local function new_request_id(self)
    self.next_request_id = self.next_request_id + 1
    return tostring(os.time()) .. "-" .. tostring(self.next_request_id)
end

local function record_request(self, request_id, accepted_at_ms, request, status)
    local route = Metrics.route_for(request)
    local duration_ms = math.max(
        0,
        NativeTransport.monotonic_ms() - accepted_at_ms
    )
    self.metrics:record_request(route, status)

    local log_entry = {
        request_id = request_id,
        route = route,
        status = status,
        duration_ms = duration_ms
    }
    local line
    if self.options.log_format == "json" then
        line = JSON.encode(log_entry)
    else
        line = string.format(
            "request_id=%s route=%s status=%d duration_ms=%d",
            request_id,
            route,
            status,
            duration_ms
        )
    end
    io.stdout:write(line, "\n")
    io.stdout:flush()
end

local function close_task(self, task)
    if task.metrics_started then
        if not task.response_recorded
            and (task.request or task.request_bytes_received) then
            record_request(self, task.request_id, task.accepted_at_ms, task.request, 499)
        end
        self.metrics:request_finished()
        task.metrics_started = false
    end
    if task.native_id then
        self.native_tasks[task.native_id] = nil
    end
    if task.response_stream then
        local response_stream = task.response_stream
        task.response_stream = nil
        local close_ok = pcall(function()
            response_stream.stream:close()
        end)
        if not close_ok and task.request and is_chat_route(task.request) then
            io.stderr:write("Aither HTTP chat stream cleanup failed\n")
            io.stderr:flush()
        end
    end
    if task.channel then
        pcall(function()
            task.channel:close()
        end)
    end
    if task.inbound_channel then
        pcall(function()
            task.inbound_channel:close()
        end)
        task.inbound_channel = nil
    end
    self.tasks[task.id] = nil
    self.active_count = self.active_count - 1
    if task.health_probe then
        self.health_probe_count = self.health_probe_count - 1
    end
end

local function send_task_response(self, task, status, body, headers)
    task.responded = true
    if not task.response_recorded then
        if task.request or task.request_bytes_received then
            record_request(self, task.request_id, task.accepted_at_ms, task.request, status)
        end
        task.response_recorded = true
    end
    if status == 503
        and type(body) == "table"
        and type(body.error) == "table"
        and body.error.code == "service_busy" then
        self.metrics:record_busy_rejection()
    end
    local response_headers = {
        ["X-Request-ID"] = task.request_id
    }
    for name, value in pairs(headers or {}) do
        response_headers[name] = value
    end
    local timeout_ms = math.min(self.options.request_timeout_ms, 100)
    if ServiceUtils.is_stream_response(body) then
        for name, value in pairs(body.headers) do
            response_headers[name] = value
        end
        task.response_stream = body
        write_stream_response(
            task.inbound_channel,
            status,
            body,
            response_headers,
            timeout_ms
        )
        body.stream:close()
        task.response_stream = nil
    else
        write_response(
            task.inbound_channel,
            status,
            body,
            response_headers,
            timeout_ms
        )
    end
end

local function process_request(self, task)
    local request_deadline_ms = task.accepted_at_ms
        + self.options.request_timeout_ms
    local request, status, body = read_request_headers(
        task.inbound_channel,
        self.options,
        request_deadline_ms,
        self.listener:port(),
        task
    )
    if not request then
        send_task_response(self, task, status, body)
        return
    end
    task.request = request
    request.request_id = task.request_id

    local auth_scopes = authenticate(self, request)
    if auth_scopes == nil then
        send_task_response(
            self,
            task,
            401,
            error_body("unauthorized", "A valid bearer token is required"),
            { ["WWW-Authenticate"] = "Bearer" }
        )
        return
    end
    request.auth_scopes = auth_scopes
    local scopes = required_scopes(request)
    local scope = scopes and scopes[1]
    local scope_satisfied = scope == nil
    for _, candidate in ipairs(scopes or {}) do
        if auth_scopes[candidate] == true then
            scope_satisfied = true
        end
    end
    if not scope_satisfied then
        send_task_response(
            self,
            task,
            403,
            error_body(
                "insufficient_scope",
                "This route requires a bearer token with the "
                    .. scope .. " scope"
            ),
            { ["WWW-Authenticate"] =
                'Bearer error="insufficient_scope", scope="'
                    .. scope .. '"' }
        )
        return
    end

    local body_request, body_status, body_error =
        read_request_body(task.inbound_channel, self.options, request, request_deadline_ms)
    if not body_request then
        send_task_response(self, task, body_status, body_error)
        return
    end

    local content_type = request.headers["content-type"]
    if request.method == "POST" then
        local media_type = content_type and content_type:match("^%s*([^;]+)")
        if not media_type or media_type:lower() ~= "application/json" then
            send_task_response(
                self,
                task,
                415,
                error_body("unsupported_media_type", "Content-Type must be application/json")
            )
            return
        end
    end

    local handler_ok, response_status, response_body, response_headers =
        pcall(self.handler, request, WorkerTransport.new(self.worker_pool, task))
    if task.client_disconnected then
        -- The provider call was cancelled because the client went
        -- away; there is nobody left to answer or to log an error for.
        return
    end
    if not handler_ok then
        local handler_error = response_status
        local handler_error_message = tostring(handler_error)
        if is_chat_route(request) then
            io.stderr:write("Aither HTTP chat handler failed [", task.request_id, "]\n")
        else
            io.stderr:write(
                "Aither HTTP handler failed [",
                task.request_id,
                "]: ",
                handler_error_message,
                "\n"
            )
        end
        response_status, response_body = handler_error_response(request, handler_error)
        response_body.error.request_id = task.request_id
        response_headers = nil
    end
    if not Validation.is_integer_in_range(response_status, 200, 599)
        or (type(response_body) ~= "table"
            and type(response_body) ~= "string"
            and not ServiceUtils.is_stream_response(response_body)) then
        io.stderr:write(
            "Aither HTTP handler returned an invalid response [",
            task.request_id,
            "]\n"
        )
        response_status = 500
        response_body = error_body("internal_error", "The request could not be completed")
        response_body.error.request_id = task.request_id
        response_headers = nil
    end
    send_task_response(self, task, response_status, response_body, response_headers)
end

local function resume_task(self, task)
    local ok, yielded, value = coroutine.resume(task.coroutine)
    if task.native_id and task.channel and not task.channel.terminal then
        self.native_tasks[task.native_id] = task
    end
    if not ok then
        local failure = tostring(yielded)
        if task.client_disconnected then
            -- Expected: the client went away and the provider call was
            -- cancelled; nothing to log or answer.
        elseif task.request and is_chat_route(task.request) then
            io.stderr:write("Aither HTTP chat response connection failed [", task.request_id, "]\n")
        else
            io.stderr:write("Aither HTTP connection failed: ", failure, "\n")
        end
        if not task.responded
            and not task.client_disconnected
            and task.inbound_channel then
            pcall(function()
                send_task_response(
                    self,
                    task,
                    500,
                    {
                        error = {
                            code = "internal_error",
                            message = "The request could not be completed",
                            request_id = task.request_id
                        }
                    }
                )
            end)
        end
        close_task(self, task)
        return true
    end

    if coroutine.status(task.coroutine) == "dead" then
        close_task(self, task)
        return true
    end
    if yielded == "client_io" then
        task.state = "client_io"
    elseif yielded == "io" then
        task.state = "io"
    elseif yielded == "sleep" then
        -- Retry backoff slice: the serve loop resumes the task at the
        -- slice deadline, or immediately when the client disconnects,
        -- so the backoff observes the disconnect instead of blocking
        -- the loop for the whole delay.
        task.state = "sleep"
        task.wake_ms = NativeTransport.monotonic_ms()
            + (type(value) == "number" and value or 0)
    else
        io.stderr:write("Aither HTTP task yielded an unsupported value\n")
        close_task(self, task)
        return true
    end
    return false
end

local function reject_overload(self, rejection)
    local channel = rejection.channel
    local receive_ok, received = pcall(receive_chunk, channel, 1, 16384)

    local ok, failure = pcall(function()
        write_response(
            channel,
            503,
            error_body("service_busy", "The service is at its request capacity"),
            { ["X-Request-ID"] = rejection.request_id },
            OVERLOAD_RESPONSE_TIMEOUT_MS
        )
    end)
    if not ok then
        io.stderr:write("Aither HTTP overload response failed: ", tostring(failure), "\n")
    end
    if receive_ok and type(received) == "string" and #received > 0 then
        record_request(
            self,
            rejection.request_id,
            rejection.accepted_at_ms,
            nil,
            503
        )
    end
    pcall(function()
        channel:close()
    end)
end

local function queue_rejection(self, channel)
    self.metrics:record_busy_rejection()
    local pending_count = self.pending_rejection_tail
        - self.pending_rejection_head + 1
    if pending_count >= self.options.max_concurrent_requests then
        pcall(function()
            channel:close()
        end)
        return
    end

    self.pending_rejection_tail = self.pending_rejection_tail + 1
    self.pending_rejections[self.pending_rejection_tail] = {
        channel = channel,
        request_id = new_request_id(self),
        accepted_at_ms = NativeTransport.monotonic_ms()
    }
end

local function admit_channel(self, channel)
    local health_probe = false
    if self.accepting
        and self.active_count >= self.options.max_concurrent_requests then
        if self.health_probe_count >= HEALTH_PROBE_LIMIT then
            local replaceable_id
            for id, task in pairs(self.tasks) do
                if task.health_probe and not task.health_probe_has_data then
                    replaceable_id = id
                    break
                end
            end
            if replaceable_id then
                close_task(self, self.tasks[replaceable_id])
            end
        end
        health_probe = self.health_probe_count < HEALTH_PROBE_LIMIT
    end
    if not self.accepting
        or (self.active_count >= self.options.max_concurrent_requests and not health_probe) then
        queue_rejection(self, channel)
        return
    end

    self.next_task_id = self.next_task_id + 1
    local task = {
        id = self.next_task_id,
        request_id = nil,
        accepted_at_ms = NativeTransport.monotonic_ms(),
        inbound_channel = channel,
        state = "ready",
        health_probe = health_probe,
        responded = false,
        metrics_started = true
    }
    task.request_id = new_request_id(self)
    task.coroutine = coroutine.create(function()
        process_request(self, task)
    end)
    self.tasks[task.id] = task
    self.active_count = self.active_count + 1
    self.metrics:request_started()
    if health_probe then
        self.health_probe_count = self.health_probe_count + 1
    end
end

-- A task waiting on provider I/O is only resumed by worker-pool
-- events, so a client that disconnects mid-request would otherwise
-- keep the provider call running until it answers. Probe the client
-- socket without blocking: EOF or a receive error means the client is
-- gone (a half-close is treated as a disconnect, matching the
-- connection-close contract), and cancelling the worker channel
-- interrupts the in-flight provider request. Extra bytes from a
-- still-connected client are discarded; responses close the
-- connection, so pipelined input has no meaning here.
local function cancel_disconnected_task(task)
    if task.client_disconnected
        or not task.inbound_channel
        or type(task.inbound_channel.try_receive) ~= "function" then
        return
    end
    local ok, chunk, status = pcall(
        task.inbound_channel.try_receive,
        task.inbound_channel,
        8192
    )
    if ok and (chunk ~= nil or status == "pending") then
        return
    end
    task.client_disconnected = true
    if task.channel then
        pcall(function()
            task.channel:close()
        end)
    end
end

function HTTPServer:serve_once()
    if not self.listener then
        error("HTTP server is closed", 2)
    end

    local completed = false
    local accepted_count = 0
    local wait_timeout_ms = self.options.accept_wait_ms
    for _, task in pairs(self.tasks) do
        if task.state == "sleep" and task.wake_ms ~= nil then
            local until_wake_ms = task.wake_ms
                - NativeTransport.monotonic_ms()
            if until_wake_ms < wait_timeout_ms then
                wait_timeout_ms = math.max(0, until_wake_ms)
            end
        end
    end
    while accepted_count < ACCEPT_BATCH_LIMIT do
        local accepted_ok, channel = pcall(function()
            return self.listener:accept(
                wait_timeout_ms,
                self.options.request_timeout_ms
            )
        end)
        if not accepted_ok then
            io.stderr:write("Aither HTTP accept failed: ", tostring(channel), "\n")
            break
        end
        if not channel then
            break
        end
        accepted_count = accepted_count + 1
        admit_channel(self, channel)
        wait_timeout_ms = 0
    end

    local ready_tasks = {}
    for _, event in ipairs(self.worker_pool:poll()) do
        local task = self.native_tasks[event.id]
        if task and task.channel then
            if event.type == "data" then
                task.channel:push(event.data)
            else
                self.native_tasks[event.id] = nil
                task.channel:finish(event.type, event.error)
            end
            if task.state == "io" then
                ready_tasks[task.id] = task
            end
        end
    end

    for id, task in pairs(ready_tasks) do
        if self.tasks[id] == task then
            completed = resume_task(self, task) or completed
            ready_tasks[id] = nil
        end
    end

    for _, task in pairs(self.tasks) do
        if task.state == "io" or task.state == "sleep" then
            cancel_disconnected_task(task)
        end
    end

    local sleeping_ids = {}
    for id, task in pairs(self.tasks) do
        if task.state == "sleep"
            and (task.client_disconnected
                or (task.wake_ms or 0)
                    <= NativeTransport.monotonic_ms()) then
            sleeping_ids[#sleeping_ids + 1] = id
        end
    end
    table.sort(sleeping_ids)
    for _, id in ipairs(sleeping_ids) do
        local task = self.tasks[id]
        if task and task.state == "sleep" then
            task.wake_ms = nil
            completed = resume_task(self, task) or completed
        end
    end

    local probe_task_ids = {}
    local task_ids = {}
    for id, task in pairs(self.tasks) do
        if task.state == "ready" or task.state == "client_io" then
            if task.health_probe then
                probe_task_ids[#probe_task_ids + 1] = id
            else
                task_ids[#task_ids + 1] = id
            end
        end
    end
    table.sort(probe_task_ids)
    for _, id in ipairs(probe_task_ids) do
        local task = self.tasks[id]
        if task then
            completed = resume_task(self, task) or completed
        end
    end
    table.sort(task_ids)
    local start_index = 1
    while start_index <= #task_ids
        and task_ids[start_index] <= self.last_client_task_id do
        start_index = start_index + 1
    end
    if start_index > #task_ids then
        start_index = 1
    end
    local task_count = math.min(#task_ids, MAX_CLIENT_TASKS_PER_TICK)
    for offset = 0, task_count - 1 do
        local index = ((start_index + offset - 1) % #task_ids) + 1
        local id = task_ids[index]
        local task = self.tasks[id]
        if task then
            completed = resume_task(self, task) or completed
            self.last_client_task_id = id
        end
    end

    local rejected_count = 0
    while rejected_count < MAX_REJECTIONS_PER_TICK
        and self.pending_rejection_head <= self.pending_rejection_tail do
        local rejection_index = self.pending_rejection_head
        local rejection = self.pending_rejections[rejection_index]
        self.pending_rejections[rejection_index] = nil
        self.pending_rejection_head = rejection_index + 1
        rejected_count = rejected_count + 1
        reject_overload(self, rejection)
    end
    if self.pending_rejection_head > self.pending_rejection_tail then
        self.pending_rejection_head = 1
        self.pending_rejection_tail = 0
    end

    return completed
end

function HTTPServer:run(should_stop, on_tick)
    if should_stop ~= nil and type(should_stop) ~= "function" then
        error("HTTP server stop predicate must be a function", 2)
    end
    if on_tick ~= nil and type(on_tick) ~= "function" then
        error("HTTP server tick callback must be a function", 2)
    end
    while not (should_stop and should_stop()) do
        self:serve_once()
        if on_tick then
            on_tick()
        end
    end
    self.accepting = false
    local drain_deadline = NativeTransport.monotonic_ms()
        + self.options.request_timeout_ms
    while self.active_count > 0
        and NativeTransport.monotonic_ms() < drain_deadline do
        self:serve_once()
    end
end

function HTTPServer:close()
    if self.listener then
        self.listener:close()
        self.listener = nil
    end
    local tasks = {}
    for _, task in pairs(self.tasks) do
        tasks[#tasks + 1] = task
    end
    for _, task in ipairs(tasks) do
        close_task(self, task)
    end
    for _, rejection in pairs(self.pending_rejections) do
        pcall(function()
            rejection.channel:close()
        end)
    end
    self.pending_rejections = {}
    if self.worker_pool then
        self.worker_pool:close()
        self.worker_pool = nil
    end
end

return HTTPServer
