local Content = require("aither.core.chat.content")
local JSON = require("aither.codecs.json")
local Errors = require("aither.errors")
local Utils = require("aither.service.utils")

local ChatCommon = {}

local MAX_MESSAGES = 128
local MAX_MESSAGE_BYTES = 256 * 1024
local ALLOWED_ROLES = {
    system = true,
    user = true,
    assistant = true
}
local ALLOWED_REQUEST_FIELDS = {
    messages = true,
    options = true
}

local function has_reserved_key(value, seen)
    if type(value) ~= "table" or value == JSON.null then
        return false
    end
    seen = seen or {}
    if seen[value] then
        return false
    end
    seen[value] = true
    for key, item in pairs(value) do
        if type(key) == "string" and key:match("^_aither_") then
            return true
        end
        if has_reserved_key(item, seen) then
            return true
        end
    end
    return false
end

local function validate_options(options, allowlist)
    if options == nil then
        return {}
    end
    if not Utils.is_object(options) then
        return nil, "options must be a JSON object"
    end
    if has_reserved_key(options) then
        return nil, "options must not contain reserved _aither_* keys"
    end

    local normalized = {}
    for name, value in pairs(options) do
        if type(name) ~= "string"
            or name == "response_format"
            or name == "max_repairs"
            or allowlist[name] ~= true then
            return nil, "options contains an unsupported key"
        end
        normalized[name] = value
    end
    return normalized
end

function ChatCommon.validate_request(request, allowlist)
    local payload, decode_error = Utils.decode_object(request)
    if not payload then
        return nil, nil, decode_error
    end
    if has_reserved_key(payload) then
        return nil, nil, "Request must not contain reserved _aither_* keys"
    end
    for name in pairs(payload) do
        if not ALLOWED_REQUEST_FIELDS[name] then
            return nil, nil, "Request contains an unsupported field"
        end
    end

    local messages = payload.messages
    if not JSON.is_array(messages) or #messages == 0 then
        return nil, nil, "messages must be a non-empty JSON array"
    end
    if #messages > MAX_MESSAGES then
        return nil, nil, "messages exceeds the maximum count of " .. MAX_MESSAGES
    end

    local message_bytes = 0
    for index, message in ipairs(messages) do
        if not Utils.is_object(message) then
            return nil, nil, "message at index " .. index .. " must be a JSON object"
        end
        for name in pairs(message) do
            if name ~= "role" and name ~= "content" then
                return nil, nil, "message contains an unsupported field"
            end
        end
        if not ALLOWED_ROLES[message.role] then
            return nil, nil, "message at index " .. index .. " has an unsupported role"
        end
        if type(message.content) ~= "string" then
            return nil, nil, "message content must be plain text"
        end
        message_bytes = message_bytes + #message.content
        if message_bytes > MAX_MESSAGE_BYTES then
            return nil, nil, "messages exceed the maximum aggregate content size"
        end
    end

    local options, options_error = validate_options(
        payload.options,
        allowlist or {}
    )
    if not options then
        return nil, nil, options_error
    end
    return messages, options
end

--- The standalone service is a text-only surface: reasoning parts and
--- provider state never leave through it, even when the configured
--- provider produced them.
function ChatCommon.public_response(response)
    if type(response) ~= "table" or type(response.message) ~= "table"
        or not Content.has_non_text(response.message.content) then
        return response
    end
    local copy = {}
    for key, value in pairs(response) do
        copy[key] = value
    end
    local message = {}
    for key, value in pairs(response.message) do
        message[key] = value
    end
    message.content = Content.text_of(response.message.content)
    message.tool_calls = nil
    copy.message = message
    return copy
end

function ChatCommon.open_stream(runtime, messages, options, transport)
    local config = runtime.config
    return runtime:chat_stream(messages, {
        options = options,
        timeout = config.timeout,
        total_timeout = config.total_timeout or config.timeout,
        _aither_transport = transport,
        _aither_is_cancelled = type(transport) == "table"
            and transport.is_cancelled or nil
    })
end

function ChatCommon.traceback_error(failure)
    if Errors.is(failure) then
        return failure
    end
    return debug.traceback(tostring(failure), 2)
end

function ChatCommon.classify_failure(failure)
    if Errors.is(failure, "cancelled") then
        return "cancelled"
    end
    if Errors.is(failure, "timeout") then
        return "timed_out"
    end
    if Errors.is(failure, "busy") then
        return "busy"
    end
    if Errors.is(failure) then
        return "error"
    end
    return "error"
end

function ChatCommon.record_operation(metrics, route, result)
    if metrics and type(metrics.record_chat_operation) == "function" then
        metrics:record_chat_operation(route, result)
    end
end

local function error_event(message)
    local result = ChatCommon.classify_failure(message)
    local code = "upstream_error"
    local public_message = "Chat provider returned an error"
    if result == "timed_out" then
        code = "request_timeout"
        public_message = "Chat provider operation timed out"
    elseif result == "busy" then
        code = "service_busy"
        public_message = "The service is at its request capacity"
    elseif Errors.is(message, "transport")
        or (Errors.is(message, "upstream_http")
            and type(message.status) == "number"
            and message.status >= 500) then
        code = "provider_unavailable"
        public_message = "Chat provider is unavailable"
    end
    return result, {
        error = {
            code = code,
            message = public_message
        }
    }
end

function ChatCommon.sse_stream(stream, metrics, route)
    local closed = false
    local terminal = false
    local recorded = false

    local function record(result)
        if not recorded then
            recorded = true
            ChatCommon.record_operation(metrics, route, result)
        end
    end

    local function close_source()
        local ok = pcall(function()
            stream:close()
        end)
        if not ok then
            io.stderr:write("Aither chat stream cleanup failed\n")
            io.stderr:flush()
        end
    end

    return {
        next = function()
            if closed or terminal then
                return nil
            end

            while true do
                local ok, event = pcall(function()
                    return stream:next()
                end)
                if not ok then
                    local result, body = error_event(event)
                    record(result)
                    terminal = true
                    close_source()
                    return "event: error\ndata: " .. JSON.encode(body) .. "\n\n"
                end
                if event == nil then
                    record("error")
                    terminal = true
                    close_source()
                    return "event: error\ndata: "
                        .. JSON.encode({
                            error = {
                                code = "upstream_error",
                                message = "Chat provider stream ended unexpectedly"
                            }
                        })
                        .. "\n\n"
                end
                if event.type == "tool_call_started"
                    or event.type == "tool_call_finished"
                    or event.type == "reasoning_delta" then
                    -- The stateless service keeps its documented delta/completed SSE format.
                elseif event.type == "delta" then
                    return "event: delta\ndata: "
                        .. JSON.encode({ content = event.content })
                        .. "\n\n"
                elseif event.type == "completed" then
                    record("success")
                    terminal = true
                    return "event: completed\ndata: "
                        .. JSON.encode(
                            ChatCommon.public_response(event.response))
                        .. "\n\n"
                else
                    record("error")
                    terminal = true
                    close_source()
                    return "event: error\ndata: "
                        .. JSON.encode({
                            error = {
                                code = "upstream_error",
                                message = "Chat provider returned an invalid stream event"
                            }
                        })
                        .. "\n\n"
                end
            end
        end,
        close = function()
            if closed then
                return
            end
            closed = true
            if not terminal then
                record("cancelled")
            end
            close_source()
        end
    }
end

return ChatCommon
