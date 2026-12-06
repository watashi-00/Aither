local Response = {}
local HTTPStream = require("aither.protocols.http.stream")

Response.DEFAULT_MAX_RESPONSE_BYTES = 16 * 1024 * 1024
Response.DEFAULT_RECEIVE_CAPACITY = 8192
Response.DEFAULT_MAX_HEADER_BYTES = 64 * 1024

function Response.parse_headers(raw, eof)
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

function Response.read(
    channel,
    timeout_ms,
    max_response_bytes,
    receive_with_deadline,
    check_deadline
)
    local header_chunks = {}
    local received_bytes = 0
    local header_tail = ""
    while true do
        local remaining = max_response_bytes - received_bytes
        if remaining <= 0 then
            error("HTTP response exceeded max_response_bytes", 2)
        end

        local capacity = math.min(Response.DEFAULT_RECEIVE_CAPACITY, remaining)
        local chunk
        if receive_with_deadline then
            chunk = receive_with_deadline(channel, capacity)
        else
            chunk = channel:receive(capacity, timeout_ms)
        end
        if chunk == nil then
            return Response.parse_headers(table.concat(header_chunks), true)
        end
        if type(chunk) ~= "string" or #chunk == 0 then
            error("HTTP transport returned an invalid response chunk", 2)
        end
        received_bytes = received_bytes + #chunk
        if received_bytes > max_response_bytes then
            error("HTTP response exceeded max_response_bytes", 2)
        end

        header_chunks[#header_chunks + 1] = chunk
        local searchable = header_tail .. chunk
        if searchable:find("\r\n\r\n", 1, true) then
            local raw = table.concat(header_chunks)
            local response = Response.parse_headers(raw, false)
            local header_bytes = response.body_offset - 1
            if header_bytes > Response.DEFAULT_MAX_HEADER_BYTES then
                error("HTTP response headers exceeded max_header_bytes", 2)
            end
            if header_bytes > max_response_bytes then
                error("HTTP response exceeded max_response_bytes", 2)
            end
            if response.status == 204 or response.status == 304 then
                response.body = ""
                return response
            end

            local stream = HTTPStream.new(
                channel,
                response,
                raw:sub(response.body_offset),
                receive_with_deadline or function(current_channel, receive_capacity)
                    return current_channel:receive(receive_capacity, timeout_ms)
                end,
                check_deadline or function() end,
                max_response_bytes - header_bytes
            )
            response.body = stream:read_all()
            return response
        end

        if received_bytes > Response.DEFAULT_MAX_HEADER_BYTES then
            error("HTTP response headers exceeded max_header_bytes", 2)
        end
        header_tail = searchable:sub(math.max(1, #searchable - 2))
    end
end

return Response
