local JSON = require("aither.codecs.json")
local NativeTransport = require("aither.transport.native")

local HTTPServer = {}
HTTPServer.__index = HTTPServer

local DEFAULT_OPTIONS = {
    host = "127.0.0.1",
    port = 8080,
    backlog = 128,
    accept_wait_ms = 200,
    request_timeout_ms = 30000,
    max_request_bytes = 1024 * 1024,
    max_header_bytes = 16 * 1024
}

local STATUS_REASONS = {
    [200] = "OK",
    [400] = "Bad Request",
    [404] = "Not Found",
    [405] = "Method Not Allowed",
    [408] = "Request Timeout",
    [413] = "Payload Too Large",
    [415] = "Unsupported Media Type",
    [431] = "Request Header Fields Too Large",
    [500] = "Internal Server Error",
    [503] = "Service Unavailable"
}

local function is_integer(value, minimum, maximum)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
        and value % 1 == 0
        and value >= minimum
        and value <= maximum
end

local function error_body(code, message)
    return {
        error = {
            code = code,
            message = message
        }
    }
end

local function bad_request(status, code, message)
    return nil, status, error_body(code, message)
end

local function receive_chunk(channel, timeout_ms)
    local ok, chunk = pcall(
        channel.receive,
        channel,
        8192,
        timeout_ms
    )
    if not ok then
        local message = tostring(chunk)
        local normalized_message = message:lower()
        if normalized_message:find("timeout", 1, true)
            or normalized_message:find("timed out", 1, true) then
            return nil, 408, "request_timeout", "Request timed out"
        end
        error(message, 0)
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

local function parse_request_line(line)
    local method, path, version = line:match("^(%u+) ([^ ]+) HTTP/(1%.[01])$")
    if not method or path:sub(1, 1) ~= "/" then
        return nil
    end
    return {
        method = method,
        path = path,
        version = version
    }
end

local function parse_headers(header_block)
    local line_end = header_block:find("\r\n", 1, true)
    if not line_end then
        return nil, "Request line is incomplete"
    end

    local request = parse_request_line(header_block:sub(1, line_end - 1))
    if not request then
        return nil, "Request line is invalid"
    end
    request.headers = {}

    local position = line_end + 2
    while position <= #header_block do
        local next_line_end = header_block:find("\r\n", position, true)
        if not next_line_end then
            next_line_end = #header_block + 1
        end
        local line = header_block:sub(position, next_line_end - 1)
        if line == "" then
            break
        end

        local name, value = line:match("^([^:]+):[ \t]*(.-)[ \t]*$")
        if not name or not name:match("^[%w%-]+$") then
            return nil, "Request header is invalid"
        end
        name = name:lower()
        if request.headers[name] ~= nil then
            return nil, "Duplicate request headers are not supported"
        end
        request.headers[name] = value
        position = next_line_end + 2
    end

    return request
end

local function parse_content_length(value)
    if value == nil then
        return 0
    end
    if not value:match("^%d+$") then
        return nil
    end
    local length = tonumber(value)
    if not length or length % 1 ~= 0 then
        return nil
    end
    return length
end

local function read_request(channel, options, deadline_ms)
    local buffer = ""
    local header_end
    while not header_end do
        local timeout_ms = remaining_request_timeout(deadline_ms)
        if timeout_ms == nil then
            return bad_request(408, "request_timeout", "Request timed out")
        end
        local chunk, status, code, message = receive_chunk(
            channel,
            math.min(timeout_ms, options.request_timeout_ms)
        )
        if status then
            return bad_request(status, code, message)
        end
        if chunk == nil then
            return bad_request(400, "invalid_request", "Request ended before its headers were complete")
        end
        buffer = buffer .. chunk
        header_end = buffer:find("\r\n\r\n", 1, true)
        if not header_end and #buffer > options.max_header_bytes then
            return bad_request(431, "headers_too_large", "Request headers exceed the configured limit")
        end
    end

    if header_end - 1 > options.max_header_bytes then
        return bad_request(431, "headers_too_large", "Request headers exceed the configured limit")
    end

    local request, header_error = parse_headers(buffer:sub(1, header_end - 1))
    if not request then
        return bad_request(400, "invalid_request", header_error)
    end
    if request.headers["transfer-encoding"] ~= nil then
        return bad_request(400, "invalid_request", "Transfer-Encoding is not supported")
    end

    local content_length = parse_content_length(request.headers["content-length"])
    if content_length == nil then
        return bad_request(400, "invalid_request", "Content-Length must be a non-negative integer")
    end
    if content_length > options.max_request_bytes then
        return bad_request(413, "request_too_large", "Request body exceeds the configured limit")
    end

    local body_start = header_end + 4
    local body = buffer:sub(body_start)
    while #body < content_length do
        local timeout_ms = remaining_request_timeout(deadline_ms)
        if timeout_ms == nil then
            return bad_request(408, "request_timeout", "Request timed out")
        end
        local chunk, status, code, message = receive_chunk(
            channel,
            math.min(timeout_ms, options.request_timeout_ms)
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
    return request
end

local function write_response(channel, status, body, headers, timeout_ms)
    local encoded = JSON.encode(body)
    local response_headers = {
        "HTTP/1.1 " .. status .. " " .. (STATUS_REASONS[status] or "Unknown"),
        "Content-Type: application/json; charset=utf-8",
        "Content-Length: " .. #encoded,
        "Connection: close",
        "X-Content-Type-Options: nosniff"
    }
    for name, value in pairs(headers or {}) do
        response_headers[#response_headers + 1] = name .. ": " .. value
    end
    channel:send(table.concat(response_headers, "\r\n") .. "\r\n\r\n" .. encoded, timeout_ms)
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
    if type(normalized.host) ~= "string" or normalized.host:match("^%s*$") then
        error("HTTP server host must be a non-empty string", 2)
    end
    if not is_integer(normalized.port, 0, 65535) then
        error("HTTP server port must be an integer between 0 and 65535", 2)
    end
    if not is_integer(normalized.backlog, 1, 1024) then
        error("HTTP server backlog must be an integer between 1 and 1024", 2)
    end
    if not is_integer(normalized.accept_wait_ms, 1, 60000) then
        error("HTTP server accept_wait_ms must be between 1 and 60000", 2)
    end
    if not is_integer(normalized.request_timeout_ms, 1, 4294967295) then
        error("HTTP server request_timeout_ms must be a positive 32-bit integer", 2)
    end
    if not is_integer(normalized.max_request_bytes, 1, 16 * 1024 * 1024) then
        error("HTTP server max_request_bytes must be between 1 and 16 MiB", 2)
    end
    if not is_integer(normalized.max_header_bytes, 1, 1024 * 1024) then
        error("HTTP server max_header_bytes must be between 1 byte and 1 MiB", 2)
    end

    local self = setmetatable({
        handler = handler,
        options = normalized,
        listener = NativeTransport.listen_tcp(
            normalized.host,
            normalized.port,
            normalized.backlog
        )
    }, HTTPServer)
    return self
end

function HTTPServer:port()
    if not self.listener then
        error("HTTP server is closed", 2)
    end
    return self.listener:port()
end

function HTTPServer:serve_once()
    if not self.listener then
        error("HTTP server is closed", 2)
    end

    local channel = self.listener:accept(
        self.options.accept_wait_ms,
        self.options.request_timeout_ms
    )
    if channel == nil then
        return false
    end

    local request_deadline_ms = NativeTransport.monotonic_ms()
        + self.options.request_timeout_ms
    local ok, failure = xpcall(function()
        local request, status, body = read_request(
            channel,
            self.options,
            request_deadline_ms
        )
        if not request then
            write_response(channel, status, body, nil, self.options.request_timeout_ms)
            return
        end

        local content_type = request.headers["content-type"]
        if request.method == "POST" then
            local media_type = content_type and content_type:match("^%s*([^;]+)")
            if not media_type or media_type:lower() ~= "application/json" then
                write_response(
                    channel,
                    415,
                    error_body("unsupported_media_type", "Content-Type must be application/json"),
                    nil,
                    self.options.request_timeout_ms
                )
                return
            end
        end

        local handler_ok, response_status, response_body, response_headers =
            pcall(self.handler, request)
        if not handler_ok then
            local handler_error = tostring(response_status)
            io.stderr:write("Aither HTTP handler failed: ", handler_error, "\n")
            response_status = 500
            response_body = error_body("runtime_error", handler_error)
            response_headers = nil
        end
        if not is_integer(response_status, 200, 599) or type(response_body) ~= "table" then
            io.stderr:write("Aither HTTP handler returned an invalid response\n")
            response_status = 500
            response_body = error_body("internal_error", "HTTP handler returned an invalid response")
            response_headers = nil
        end
        write_response(
            channel,
            response_status,
            response_body,
            response_headers,
            self.options.request_timeout_ms
        )
    end, debug.traceback)

    local close_ok, close_error = pcall(function()
        channel:close()
    end)
    if not ok then
        io.stderr:write("Aither HTTP connection failed: ", tostring(failure), "\n")
    end
    if not close_ok then
        io.stderr:write("Aither HTTP channel close failed: ", tostring(close_error), "\n")
    end
    return true
end

function HTTPServer:run(should_stop)
    if should_stop ~= nil and type(should_stop) ~= "function" then
        error("HTTP server stop predicate must be a function", 2)
    end
    while not (should_stop and should_stop()) do
        self:serve_once()
    end
end

function HTTPServer:close()
    if self.listener then
        self.listener:close()
        self.listener = nil
    end
end

return HTTPServer
