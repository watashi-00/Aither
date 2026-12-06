local HTTPRequest = require("aither.protocols.http.request")
local HTTPResponse = require("aither.protocols.http.response")
local HTTPStream = require("aither.protocols.http.stream")

local HTTP = {}

---@class AitherHttpResponse
---@field status integer
---@field reason string
---@field headers table<string, string>
---@field body_offset integer
---@field body string

local function open_channel(transport, target)
    if target.scheme == "https" then
        if type(transport.open_tls) ~= "function" then
            error("The selected transport does not support TLS", 3)
        end
        return transport.open_tls
    end
    if type(transport.open_tcp) ~= "function" then
        error("The selected transport does not support TCP", 3)
    end
    return transport.open_tcp
end

---@param transport AitherTransport
---@param url string
---@param method string
---@param headers table
---@param body string
---@param options table
---@return AitherHttpResponse
function HTTP.request(transport, url, method, headers, body, options)
    options = options or {}
    if type(options) ~= "table" then
        error("HTTP options must be a table", 2)
    end
    if type(transport) ~= "table" then
        error("HTTP requires a transport module", 2)
    end

    local target = HTTPRequest.parse_url(url)
    local open = open_channel(transport, target)
    local timeout_ms = options.timeout_ms or 5000
    local total_timeout_ms = options.total_timeout_ms or timeout_ms
    local max_response_bytes =
        options.max_response_bytes or HTTPResponse.DEFAULT_MAX_RESPONSE_BYTES
    if type(timeout_ms) ~= "number"
        or timeout_ms % 1 ~= 0
        or timeout_ms <= 0
        or timeout_ms > 4294967295 then
        error("HTTP timeout_ms must be a positive 32-bit integer", 2)
    end
    if type(total_timeout_ms) ~= "number"
        or total_timeout_ms % 1 ~= 0
        or total_timeout_ms <= 0
        or total_timeout_ms > 4294967295 then
        error("HTTP total_timeout_ms must be a positive 32-bit integer", 2)
    end
    if type(max_response_bytes) ~= "number"
        or max_response_bytes % 1 ~= 0
        or max_response_bytes <= 0 then
        error("HTTP max_response_bytes must be a positive integer", 2)
    end

    if type(transport.monotonic_ms) ~= "function" then
        error("The selected transport must provide monotonic_ms for request deadlines", 2)
    end
    local started_at_ms = transport.monotonic_ms()
    if type(started_at_ms) ~= "number"
        or started_at_ms ~= started_at_ms
        or started_at_ms == math.huge
        or started_at_ms == -math.huge then
        error("Transport monotonic_ms returned an invalid timestamp", 2)
    end
    local deadline_ms = started_at_ms + total_timeout_ms
    local function operation_timeout_ms()
        local remaining_ms = deadline_ms - transport.monotonic_ms()
        if remaining_ms <= 0 then
            error("HTTP request exceeded total_timeout_ms", 2)
        end
        return math.max(1, math.min(timeout_ms, math.ceil(remaining_ms)))
    end
    local function receive_with_deadline(channel, capacity)
        local chunk = channel:receive(capacity, operation_timeout_ms())
        if transport.monotonic_ms() >= deadline_ms then
            error("HTTP request exceeded total_timeout_ms", 2)
        end
        return chunk
    end

    local channel = open(
        target.host,
        target.port,
        timeout_ms,
        total_timeout_ms,
        nil,
        max_response_bytes
    )
    local ok, response = pcall(function()
        operation_timeout_ms()
        channel:send(
            HTTPRequest.build(method, target.path, target.authority, headers, body),
            operation_timeout_ms()
        )
        if transport.monotonic_ms() >= deadline_ms then
            error("HTTP request exceeded total_timeout_ms", 2)
        end
        return HTTPResponse.read(
            channel,
            timeout_ms,
            max_response_bytes,
            receive_with_deadline,
            operation_timeout_ms
        )
    end)

    local close_ok, close_error = pcall(function()
        channel:close()
    end)
    if not ok then
        error(response, 0)
    end
    if not close_ok then
        error(close_error, 0)
    end

    return response
end

---@param transport AitherTransport
---@param url string
---@param method string
---@param headers table
---@param body string
---@param options table
---@return table
function HTTP.open_stream(transport, url, method, headers, body, options)
    options = options or {}
    if type(options) ~= "table" then
        error("HTTP options must be a table", 2)
    end
    if type(transport) ~= "table" then
        error("HTTP requires a transport module", 2)
    end

    local target = HTTPRequest.parse_url(url)
    local open = open_channel(transport, target)
    local timeout_ms = options.timeout_ms or 5000
    local total_timeout_ms = options.total_timeout_ms or timeout_ms
    local max_response_bytes =
        options.max_response_bytes or HTTPResponse.DEFAULT_MAX_RESPONSE_BYTES
    if type(timeout_ms) ~= "number"
        or timeout_ms % 1 ~= 0
        or timeout_ms <= 0
        or timeout_ms > 4294967295 then
        error("HTTP timeout_ms must be a positive 32-bit integer", 2)
    end
    if type(total_timeout_ms) ~= "number"
        or total_timeout_ms % 1 ~= 0
        or total_timeout_ms <= 0
        or total_timeout_ms > 4294967295 then
        error("HTTP total_timeout_ms must be a positive 32-bit integer", 2)
    end
    if type(max_response_bytes) ~= "number"
        or max_response_bytes % 1 ~= 0
        or max_response_bytes <= 0 then
        error("HTTP max_response_bytes must be a positive integer", 2)
    end
    if options.cancel_token ~= nil and transport.supports_cancellation ~= true then
        error("The selected transport does not support cancellation", 2)
    end

    if type(transport.monotonic_ms) ~= "function" then
        error("The selected transport must provide monotonic_ms for stream deadlines", 2)
    end
    local started_at_ms = transport.monotonic_ms()
    if type(started_at_ms) ~= "number"
        or started_at_ms ~= started_at_ms
        or started_at_ms == math.huge
        or started_at_ms == -math.huge then
        error("Transport monotonic_ms returned an invalid timestamp", 2)
    end
    local deadline_ms = started_at_ms + total_timeout_ms
    local function operation_timeout_ms()
        local remaining_ms = deadline_ms - transport.monotonic_ms()
        if remaining_ms <= 0 then
            error("HTTP request exceeded total_timeout_ms", 2)
        end
        return math.max(1, math.min(timeout_ms, math.ceil(remaining_ms)))
    end
    local function check_deadline()
        operation_timeout_ms()
    end
    local function receive_with_deadline(channel, capacity)
        local chunk = channel:receive(capacity, operation_timeout_ms())
        if transport.monotonic_ms() >= deadline_ms then
            error("HTTP request exceeded total_timeout_ms", 2)
        end
        return chunk
    end

    local channel = open(
        target.host,
        target.port,
        timeout_ms,
        total_timeout_ms,
        options.cancel_token,
        max_response_bytes
    )
    local success, response = pcall(function()
        channel:send(
            HTTPRequest.build(method, target.path, target.authority, headers, body),
            operation_timeout_ms()
        )
        if transport.monotonic_ms() >= deadline_ms then
            error("HTTP request exceeded total_timeout_ms", 2)
        end

        local raw = ""
        local parsed
        while not parsed do
            if raw:find("\r\n\r\n", 1, true) then
                parsed = HTTPResponse.parse_headers(raw, false)
                break
            end

            local chunk = receive_with_deadline(channel, HTTPResponse.DEFAULT_RECEIVE_CAPACITY)
            if chunk == nil then
                error("HTTP response ended before its headers were complete", 2)
            end
            if type(chunk) ~= "string" or #chunk == 0 then
                error("HTTP transport returned an invalid response chunk", 2)
            end
            raw = raw .. chunk
            if #raw > max_response_bytes then
                error("HTTP response exceeded max_response_bytes", 2)
            end
        end

        return HTTPStream.new(
            channel,
            parsed,
            raw:sub(parsed.body_offset),
            receive_with_deadline,
            check_deadline,
            max_response_bytes
        )
    end)

    if not success then
        local close_ok, close_error = pcall(function()
            channel:close()
        end)
        if not close_ok then
            error(
                tostring(response) .. "; failed to close HTTP channel: " .. tostring(close_error),
                0
            )
        end
        error(response, 0)
    end

    return response
end

return HTTP
