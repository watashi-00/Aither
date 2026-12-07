local Validation = require("aither.utils.validation")

local HTTPStream = {}

local DEFAULT_RECEIVE_CAPACITY = 8192

---@param channel AitherTransportChannel
---@param response AitherHttpResponse
---@param initial_body string
---@param receive_with_deadline fun(channel: AitherTransportChannel, capacity: integer): string|nil
---@param check_deadline fun()
---@param max_response_bytes integer
---@return table
function HTTPStream.new(
    channel,
    response,
    initial_body,
    receive_with_deadline,
    check_deadline,
    max_response_bytes
)
    local buffer = initial_body
    local transfer_encoding = response.headers["transfer-encoding"]
    local content_length = response.headers["content-length"]
    if transfer_encoding and content_length then
        error("HTTP response has conflicting body framing headers", 2)
    end

    local mode
    local remaining
    if transfer_encoding then
        if transfer_encoding:lower() ~= "chunked" then
            error("HTTP response uses an unsupported transfer encoding", 2)
        end
        mode = "chunked"
    elseif content_length then
        remaining = tonumber(content_length)
        if not Validation.is_non_negative_integer(remaining) then
            error("HTTP response has an invalid Content-Length", 2)
        end
        mode = "content-length"
    else
        mode = "close"
    end

    local eof = false
    local closed = false
    local body_finished = false
    local total_body_bytes = 0
    local chunk_remaining
    local line_buffer = ""

    local function receive_more()
        if eof then
            return false
        end
        local chunk = receive_with_deadline(channel, DEFAULT_RECEIVE_CAPACITY)
        if chunk == nil then
            eof = true
            return false
        end
        if type(chunk) ~= "string" or #chunk == 0 then
            error("HTTP transport returned an invalid response chunk", 2)
        end
        buffer = buffer .. chunk
        return true
    end

    local function take_exact(count, error_message)
        while #buffer < count and receive_more() do
        end
        if #buffer < count then
            error(error_message, 2)
        end
        local result = buffer:sub(1, count)
        buffer = buffer:sub(count + 1)
        return result
    end

    local function read_protocol_line()
        while true do
            local line_end = buffer:find("\r\n", 1, true)
            if line_end then
                if line_end > DEFAULT_RECEIVE_CAPACITY then
                    error("HTTP response contains an oversized framing line", 2)
                end
                local line = buffer:sub(1, line_end - 1)
                buffer = buffer:sub(line_end + 2)
                return line
            end
            if #buffer > DEFAULT_RECEIVE_CAPACITY then
                error("HTTP response contains an oversized framing line", 2)
            end
            if not receive_more() then
                error("HTTP response ended during body framing", 2)
            end
        end
    end

    local function account_body_bytes(count)
        total_body_bytes = total_body_bytes + count
        if total_body_bytes > max_response_bytes then
            error("HTTP response exceeded max_response_bytes", 2)
        end
    end

    local function read_chunk()
        if closed or body_finished then
            return nil
        end
        check_deadline()

        if mode == "content-length" then
            if remaining == 0 then
                body_finished = true
                return nil
            end
            local count = math.min(DEFAULT_RECEIVE_CAPACITY, remaining)
            local chunk = take_exact(
                count,
                "HTTP response ended before Content-Length bytes arrived"
            )
            remaining = remaining - #chunk
            account_body_bytes(#chunk)
            return chunk
        end

        if mode == "close" then
            while #buffer == 0 and receive_more() do
            end
            if #buffer == 0 then
                body_finished = true
                return nil
            end
            local count = math.min(DEFAULT_RECEIVE_CAPACITY, #buffer)
            local chunk = buffer:sub(1, count)
            buffer = buffer:sub(count + 1)
            account_body_bytes(#chunk)
            return chunk
        end

        if chunk_remaining == nil then
            local size_line = read_protocol_line()
            local size_text = size_line:match("^%s*([%x]+)")
            chunk_remaining = size_text and tonumber(size_text, 16)
            if not chunk_remaining then
                error("HTTP chunked response has an invalid chunk size", 2)
            end
            if chunk_remaining == 0 then
                local trailer_bytes = 0
                while true do
                    local trailer = read_protocol_line()
                    trailer_bytes = trailer_bytes + #trailer + 2
                    if trailer_bytes > max_response_bytes then
                        error("HTTP chunked response trailers are too large", 2)
                    end
                    if trailer == "" then
                        break
                    end
                end
                body_finished = true
                return nil
            end
        end

        local count = math.min(DEFAULT_RECEIVE_CAPACITY, chunk_remaining)
        local chunk = take_exact(
            count,
            "HTTP chunked response ended before a complete chunk arrived"
        )
        chunk_remaining = chunk_remaining - #chunk
        account_body_bytes(#chunk)
        if chunk_remaining == 0 then
            if take_exact(2, "HTTP chunked response is missing a chunk delimiter") ~= "\r\n" then
                error("HTTP chunked response is missing a chunk delimiter", 2)
            end
            chunk_remaining = nil
        end
        return chunk
    end

    local function read_line()
        while true do
            local line_end = line_buffer:find("\n", 1, true)
            if line_end then
                local line = line_buffer:sub(1, line_end - 1)
                line_buffer = line_buffer:sub(line_end + 1)
                return line:gsub("\r$", "")
            end

            local chunk = read_chunk()
            if chunk == nil then
                if line_buffer == "" then
                    return nil
                end
                local line = line_buffer
                line_buffer = ""
                return line:gsub("\r$", "")
            end
            line_buffer = line_buffer .. chunk
        end
    end

    local function read_all()
        local chunks = {}
        while true do
            local chunk = read_chunk()
            if chunk == nil then
                return table.concat(chunks)
            end
            chunks[#chunks + 1] = chunk
        end
    end

    local function close()
        if closed then
            return
        end
        closed = true
        channel:close()
    end

    response.read_chunk = read_chunk
    response.read_line = read_line
    response.read_all = read_all
    response.close = close
    return response
end

return HTTPStream
