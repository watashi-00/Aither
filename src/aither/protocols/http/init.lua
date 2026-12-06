local HTTPStream = require("aither.protocols.http.stream")

local HTTP = {}

---@class AitherHttpResponse
---@field status integer
---@field reason string
---@field headers table<string, string>
---@field body_offset integer
---@field body string

local DEFAULT_MAX_RESPONSE_BYTES = 16 * 1024 * 1024
local DEFAULT_RECEIVE_CAPACITY = 8192

local function parse_url(url)
    if type(url) ~= "string" or url:find("#", 1, true) then
        error("HTTP URL must be a string without a fragment", 3)
    end

    local scheme, authority, path = url:match("^(https?)://([^/?#]+)(.*)$")
    if not scheme or authority:find("@", 1, true) then
        error("HTTP URL must include a scheme and a valid host", 3)
    end

    if path == "" then
        path = "/"
    elseif path:sub(1, 1) == "?" then
        path = "/" .. path
    end
    if path:sub(1, 1) ~= "/" or path:find("[\r\n]") then
        error("HTTP URL contains an invalid request target", 3)
    end

    local host, port_text
    if authority:sub(1, 1) == "[" then
        host, port_text = authority:match("^%[([^%]]+)%]:?(%d*)$")
    else
        host, port_text = authority:match("^([^:]+):?(%d*)$")
    end
    if not host or host == "" then
        error("HTTP URL contains an invalid host", 3)
    end

    local port = port_text ~= "" and tonumber(port_text)
        or (scheme == "https" and 443 or 80)
    if not port or port % 1 ~= 0 or port < 1 or port > 65535 then
        error("HTTP URL contains an invalid port", 3)
    end

    return {
        scheme = scheme,
        authority = authority,
        host = host,
        port = port,
        path = path
    }
end

local function build_request(method, path, authority, headers, body)
    if type(method) ~= "string" or not method:match("^[A-Z]+$") then
        error("HTTP method must contain uppercase letters only", 3)
    end
    if type(body) ~= "string" then
        error("HTTP request body must be a string", 3)
    end
    if type(headers) ~= "table" then
        error("HTTP headers must be a table", 3)
    end

    local normalized_headers = {
        ["connection"] = "close",
        ["content-length"] = tostring(#body),
        ["host"] = authority
    }
    local header_names = {}
    for name, value in pairs(headers) do
        if type(name) ~= "string"
            or not name:match("^[%w%-]+$")
            or type(value) ~= "string"
            or value:find("[\r\n]") then
            error("HTTP header names and values must be valid strings", 3)
        end

        local normalized_name = name:lower()
        if normalized_name == "host"
            or normalized_name == "connection"
            or normalized_name == "content-length"
            or normalized_name == "transfer-encoding" then
            error("HTTP framing headers are managed by the protocol module", 3)
        end
        normalized_headers[normalized_name] = value
        header_names[normalized_name] = name
    end

    for name in pairs(normalized_headers) do
        if not header_names[name] then
            header_names[name] = name:gsub("^%l", string.upper)
        end
    end
    local names = {}
    for name in pairs(normalized_headers) do
        names[#names + 1] = name
    end
    table.sort(names)

    local lines = { method .. " " .. path .. " HTTP/1.1" }
    for _, name in ipairs(names) do
        lines[#lines + 1] = header_names[name] .. ": " .. normalized_headers[name]
    end
    return table.concat(lines, "\r\n") .. "\r\n\r\n" .. body
end

local function parse_headers(raw, eof)
    local header_end = raw:find("\r\n\r\n", 1, true)
    if not header_end then
        if eof then
            error("HTTP response ended before its headers were complete", 3)
        end
        return nil
    end

    local header_block = raw:sub(1, header_end - 1)
    local first_line_end = header_block:find("\r\n", 1, true)
    local status_line
    local remaining_headers
    if first_line_end then
        status_line = header_block:sub(1, first_line_end - 1)
        remaining_headers = header_block:sub(first_line_end + 2)
    else
        status_line = header_block
        remaining_headers = ""
    end

    local status_text, reason = status_line:match("^HTTP/1%.[01] (%d%d%d) ?(.*)$")
    local status = tonumber(status_text)
    if not status then
        error("HTTP response has an invalid status line", 3)
    end

    local headers = {}
    for line in (remaining_headers .. "\r\n"):gmatch("(.-)\r\n") do
        if line == "" then
            break
        end
        local name, value = line:match("^([^:]+):%s*(.*)$")
        if not name then
            error("HTTP response contains an invalid header", 3)
        end
        name = name:lower()
        value = value:gsub("%s+$", "")
        if headers[name] then
            headers[name] = headers[name] .. ", " .. value
        else
            headers[name] = value
        end
    end

    return {
        status = status,
        reason = reason,
        headers = headers,
        body_offset = header_end + 4
    }
end

local function decode_chunked(body)
    local position = 1
    local chunks = {}
    while true do
        local line_end = body:find("\r\n", position, true)
        if not line_end then
            return nil
        end

        local size_text = body:sub(position, line_end - 1):match("^%s*([%x]+)")
        local size = size_text and tonumber(size_text, 16)
        if not size then
            error("HTTP chunked response has an invalid chunk size", 3)
        end
        position = line_end + 2

        if size == 0 then
            if body:sub(position, position + 1) == "\r\n" then
                return table.concat(chunks)
            end
            local trailer_end = body:find("\r\n\r\n", position, true)
            if not trailer_end then
                return nil
            end
            return table.concat(chunks)
        end

        local chunk_end = position + size - 1
        if #body < chunk_end + 2 then
            return nil
        end
        if body:sub(chunk_end + 1, chunk_end + 2) ~= "\r\n" then
            error("HTTP chunked response is missing a chunk delimiter", 3)
        end
        chunks[#chunks + 1] = body:sub(position, chunk_end)
        position = chunk_end + 3
    end
end

local function inspect_response(raw, eof)
    local response = parse_headers(raw, eof)
    if not response then
        return nil
    end

    local body = raw:sub(response.body_offset)
    if response.status == 204 or response.status == 304 then
        response.body = ""
        return response
    end

    local transfer_encoding = response.headers["transfer-encoding"]
    local content_length = response.headers["content-length"]
    if transfer_encoding and content_length then
        error("HTTP response has conflicting body framing headers", 3)
    end

    if transfer_encoding and transfer_encoding:lower():find("chunked", 1, true) then
        local decoded = decode_chunked(body)
        if decoded then
            response.body = decoded
            return response
        end
        if eof then
            error("HTTP chunked response ended before the final chunk", 3)
        end
        return nil
    elseif content_length then
        local expected = tonumber(content_length)
        if not expected or expected % 1 ~= 0 or expected < 0 then
            error("HTTP response has an invalid Content-Length", 3)
        end
        if #body >= expected then
            response.body = body:sub(1, expected)
            return response
        end
        if eof then
            error("HTTP response ended before Content-Length bytes arrived", 3)
        end
        return nil
    elseif eof then
        response.body = body
        return response
    end

    return nil
end

local function read_response(channel, timeout_ms, max_response_bytes)
    local chunks = {}
    local total = 0
    while true do
        local remaining = max_response_bytes - total
        if remaining <= 0 then
            error("HTTP response exceeded max_response_bytes", 2)
        end

        local chunk = channel:receive(math.min(DEFAULT_RECEIVE_CAPACITY, remaining), timeout_ms)
        if chunk == nil then
            local response = inspect_response(table.concat(chunks), true)
            if not response then
                error("HTTP response was incomplete", 2)
            end
            return response
        end

        total = total + #chunk
        if total > max_response_bytes then
            error("HTTP response exceeded max_response_bytes", 2)
        end
        chunks[#chunks + 1] = chunk

        local response = inspect_response(table.concat(chunks), false)
        if response then
            return response
        end
    end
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

    local target = parse_url(url)
    local open_channel
    if target.scheme == "https" then
        open_channel = transport.open_tls
        if type(open_channel) ~= "function" then
            error("The selected transport does not support TLS", 2)
        end
    else
        open_channel = transport.open_tcp
        if type(open_channel) ~= "function" then
            error("The selected transport does not support TCP", 2)
        end
    end

    local timeout_ms = options.timeout_ms or 5000
    local max_response_bytes = options.max_response_bytes or DEFAULT_MAX_RESPONSE_BYTES
    if type(timeout_ms) ~= "number"
        or timeout_ms % 1 ~= 0
        or timeout_ms <= 0
        or timeout_ms > 4294967295 then
        error("HTTP timeout_ms must be a positive 32-bit integer", 2)
    end
    if type(max_response_bytes) ~= "number"
        or max_response_bytes % 1 ~= 0
        or max_response_bytes <= 0 then
        error("HTTP max_response_bytes must be a positive integer", 2)
    end

    local channel = open_channel(target.host, target.port, timeout_ms)
    local ok, response = pcall(function()
        channel:send(build_request(method, target.path, target.authority, headers, body), nil)
        return read_response(channel, timeout_ms, max_response_bytes)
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

    local target = parse_url(url)
    local open_channel
    if target.scheme == "https" then
        open_channel = transport.open_tls
        if type(open_channel) ~= "function" then
            error("The selected transport does not support TLS", 2)
        end
    else
        open_channel = transport.open_tcp
        if type(open_channel) ~= "function" then
            error("The selected transport does not support TCP", 2)
        end
    end

    local timeout_ms = options.timeout_ms or 5000
    local total_timeout_ms = options.total_timeout_ms or timeout_ms
    local max_response_bytes = options.max_response_bytes or DEFAULT_MAX_RESPONSE_BYTES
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

    local channel = open_channel(
        target.host,
        target.port,
        timeout_ms,
        total_timeout_ms,
        options.cancel_token,
        max_response_bytes
    )
    local success, response = pcall(function()
        channel:send(
            build_request(method, target.path, target.authority, headers, body),
            operation_timeout_ms()
        )
        if transport.monotonic_ms() >= deadline_ms then
            error("HTTP request exceeded total_timeout_ms", 2)
        end

        local raw = ""
        local parsed
        while not parsed do
            if raw:find("\r\n\r\n", 1, true) then
                parsed = parse_headers(raw, false)
                break
            end

            local chunk = receive_with_deadline(channel, DEFAULT_RECEIVE_CAPACITY)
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
