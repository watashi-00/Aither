local Response = {}

Response.DEFAULT_MAX_RESPONSE_BYTES = 16 * 1024 * 1024
Response.DEFAULT_RECEIVE_CAPACITY = 8192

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
    local response = Response.parse_headers(raw, eof)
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

function Response.read(channel, timeout_ms, max_response_bytes)
    local chunks = {}
    local total = 0
    while true do
        local remaining = max_response_bytes - total
        if remaining <= 0 then
            error("HTTP response exceeded max_response_bytes", 2)
        end

        local chunk = channel:receive(
            math.min(Response.DEFAULT_RECEIVE_CAPACITY, remaining),
            timeout_ms
        )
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

return Response
