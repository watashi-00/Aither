local Validation = require("aither.utils.validation")

--- HTTP/1.1 request-head parser for the standalone service.
---
--- The parser is intentionally small and strict: uppercase method token,
--- origin-form target, HTTP/1.0 or 1.1, unique `name: value` headers, loopback
--- Host matching the service port, and Content-Length body framing. The
--- target query string is split into `request.query` so routing, auth, and
--- metrics always compare against the bare `request.path`.
--- Transfer-Encoding is rejected by the caller-visible error below.
--- Header bytes, header count, and body bytes are bounded by options so the
--- same entry point can be fuzzed with explicit resource limits.
local HTTPParser = {}

HTTPParser.DEFAULT_MAX_HEADER_BYTES = 16 * 1024
HTTPParser.DEFAULT_MAX_REQUEST_BYTES = 1024 * 1024
HTTPParser.DEFAULT_MAX_HEADERS = 100

local function has_control_bytes(value, allow_tab)
    for index = 1, #value do
        local byte = value:byte(index)
        if byte == 127 or (byte < 32 and not (allow_tab and byte == 9)) then
            return true
        end
    end
    return false
end

---@param line string
---@return table? request
function HTTPParser.parse_request_line(line)
    if type(line) ~= "string" or has_control_bytes(line, false) then
        return nil
    end
    local method, target, version = line:match("^(%u+) ([^ ]+) HTTP/(1%.[01])$")
    if not method or #method > 32 or has_control_bytes(target, false) then
        return nil
    end
    local path, query = target:match("^([^?]*)%?(.*)$")
    if not path then
        path = target
    end
    if path:sub(1, 1) ~= "/" then
        return nil
    end
    return {
        method = method,
        path = path,
        query = query,
        version = version
    }
end

---@param header_block string Request line and headers without the final CRLFCRLF.
---@param max_headers integer?
---@return table? request
---@return string? error
---@return integer? status
function HTTPParser.parse_headers(header_block, max_headers)
    max_headers = max_headers or HTTPParser.DEFAULT_MAX_HEADERS
    local line_end = header_block:find("\r\n", 1, true)
    local request = HTTPParser.parse_request_line(
        line_end and header_block:sub(1, line_end - 1) or header_block
    )
    if not request then
        return nil, "Request line is invalid", 400
    end
    request.headers = {}

    local header_count = 0
    local position = line_end and line_end + 2 or #header_block + 1
    while position <= #header_block do
        local next_line_end = header_block:find("\r\n", position, true)
        if not next_line_end then
            next_line_end = #header_block + 1
        end
        local line = header_block:sub(position, next_line_end - 1)
        if line == "" then
            break
        end
        header_count = header_count + 1
        if header_count > max_headers then
            return nil, "Request has too many headers", 431
        end
        if has_control_bytes(line, true) then
            return nil, "Request header is invalid", 400
        end

        local name, value = line:match("^([^:]+):[ \t]*(.-)[ \t]*$")
        if not name or not name:match("^[%w%-]+$") then
            return nil, "Request header is invalid", 400
        end
        name = name:lower()
        if request.headers[name] ~= nil then
            return nil, "Duplicate request headers are not supported", 400
        end
        request.headers[name] = value
        position = next_line_end + 2
    end

    return request
end

---@param value string?
---@return integer? length
function HTTPParser.parse_content_length(value)
    if value == nil then
        return 0
    end
    if not value:match("^%d+$") then
        return nil
    end
    local length = tonumber(value)
    if not Validation.is_integer(length) then
        return nil
    end
    return length
end

---@param value string?
---@param expected_port integer
---@return boolean
function HTTPParser.valid_host_header(value, expected_port)
    if type(value) ~= "string" or has_control_bytes(value, false) then
        return false
    end

    local host
    local port_text
    if value:sub(1, 1) == "[" then
        host, port_text = value:match("^%[([^%]]+)%]:(%d+)$")
    else
        host, port_text = value:match("^([^:]+):(%d+)$")
    end
    if not host or not port_text then
        return false
    end
    host = host:lower()
    if host ~= "localhost" and host ~= "127.0.0.1" and host ~= "::1" then
        return false
    end
    local port = tonumber(port_text)
    return port ~= nil and port == expected_port
end

local function limits(options)
    options = options or {}
    return {
        max_header_bytes = options.max_header_bytes
            or HTTPParser.DEFAULT_MAX_HEADER_BYTES,
        max_request_bytes = options.max_request_bytes
            or HTTPParser.DEFAULT_MAX_REQUEST_BYTES,
        max_headers = options.max_headers
            or HTTPParser.DEFAULT_MAX_HEADERS
    }
end

--- Parse a complete request head from a buffer that may also contain body
--- bytes. Returns the request plus the buffered body prefix, or
--- `nil, "incomplete"` when more header bytes could still complete it.
---@param buffer string
---@param expected_port integer
---@param options table?
---@return table? request
---@return string|integer? body_buffer_or_status
---@return string? code
---@return string? message
function HTTPParser.parse_head(buffer, expected_port, options)
    local configured = limits(options)
    local header_end = buffer:find("\r\n\r\n", 1, true)
    if not header_end then
        if #buffer > configured.max_header_bytes then
            return nil, 431, "headers_too_large",
                "Request headers exceed the configured limit"
        end
        return nil, "incomplete"
    end
    if header_end - 1 > configured.max_header_bytes then
        return nil, 431, "headers_too_large",
            "Request headers exceed the configured limit"
    end

    local request, header_error, header_status = HTTPParser.parse_headers(
        buffer:sub(1, header_end - 1),
        configured.max_headers
    )
    if not request then
        return nil, header_status or 400, "invalid_request", header_error
    end
    if request.headers["transfer-encoding"] ~= nil then
        return nil, 400, "invalid_request",
            "Transfer-Encoding is not supported"
    end
    if not HTTPParser.valid_host_header(request.headers.host, expected_port) then
        return nil, 400, "invalid_host",
            "Host must be a loopback address and match the service port"
    end

    local content_length = HTTPParser.parse_content_length(
        request.headers["content-length"]
    )
    if content_length == nil then
        return nil, 400, "invalid_request",
            "Content-Length must be a non-negative integer"
    end
    if content_length > configured.max_request_bytes then
        return nil, 413, "request_too_large",
            "Request body exceeds the configured limit"
    end

    request.content_length = content_length
    return request, buffer:sub(header_end + 4)
end

--- Parse one complete request. Extra bytes after the Content-Length body
--- are ignored, matching the service's connection-close behavior.
---@param input string
---@param expected_port integer
---@param options table?
---@return table? request
---@return integer? status
---@return string? code
---@return string? message
function HTTPParser.parse_request(input, expected_port, options)
    if type(input) ~= "string" then
        return nil, 400, "invalid_request", "Request must be a string"
    end
    local request, body_or_status, code, message =
        HTTPParser.parse_head(input, expected_port, options)
    if not request then
        if body_or_status == "incomplete" then
            return nil, 400, "invalid_request",
                "Request ended before its headers were complete"
        end
        return nil, body_or_status, code, message
    end
    local body = body_or_status
    if #body < request.content_length then
        return nil, 400, "invalid_request",
            "Request body ended before Content-Length bytes arrived"
    end
    request.body = body:sub(1, request.content_length)
    return request
end

return HTTPParser
