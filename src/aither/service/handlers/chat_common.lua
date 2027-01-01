local Content = require("aither.core.chat.content")
local JSON = require("aither.codecs.json")
local Errors = require("aither.errors")
local Schema = require("aither.schema")
local Utils = require("aither.service.utils")
local Validation = require("aither.utils.validation")

local ChatCommon = {}

local MAX_MESSAGES = 128
local MAX_TEXT_BYTES = 256 * 1024
local MAX_MEDIA_BYTES = 768 * 1024
local MAX_TOOLS = 32
local MAX_TOOL_CALLS_PER_MESSAGE = 32
local MAX_REPAIRS = 8
local ALLOWED_ROLES = {
    system = true,
    user = true,
    assistant = true,
    tool = true
}
local CHAT_FIELDS = {
    messages = true,
    options = true,
    tools = true,
    response_format = true,
    max_repairs = true
}
local AGENT_FIELDS = {
    messages = true,
    options = true,
    tools = true,
    response_format = true,
    max_repairs = true,
    max_steps = true,
    max_tool_calls = true,
    max_total_tokens = true,
    max_duration_ms = true,
    tool_retries = true
}
-- Agent policy the HTTP surface deliberately does not expose. Naming
-- one is an explicit error, never a silently ignored option: approval
-- needs an interactive decision channel, host tools need a dispatch
-- channel back to the caller, and on_event is a Lua callback.
local UNSUPPORTED_AGENT_FIELDS = {
    approval = true,
    on_event = true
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
            or name == "tools"
            or allowlist[name] ~= true then
            return nil, "options contains an unsupported key; "
                .. "response_format, max_repairs, and tools are "
                .. "top-level request fields"
        end
        normalized[name] = value
    end
    return normalized
end

local function serialized_bytes(value, seen)
    if type(value) == "string" then
        return #value
    end
    if type(value) ~= "table" or value == JSON.null then
        return 8
    end
    seen = seen or {}
    if seen[value] then
        return 0
    end
    seen[value] = true
    local total = 0
    for key, item in pairs(value) do
        if type(key) == "string" then
            total = total + #key
        end
        total = total + serialized_bytes(item, seen)
    end
    return total
end

local function validate_tool_calls(message, index)
    local calls = message.tool_calls
    if calls == nil then
        return true
    end
    if message.role ~= "assistant" then
        return nil, "invalid_request",
            "tool_calls are only allowed on assistant messages"
    end
    if not JSON.is_array(calls) or #calls == 0
        or #calls > MAX_TOOL_CALLS_PER_MESSAGE then
        return nil, "invalid_request",
            "message at index " .. index
                .. " tool_calls must be a non-empty array of at most "
                .. MAX_TOOL_CALLS_PER_MESSAGE .. " calls"
    end
    local seen = {}
    for call_index, call in ipairs(calls) do
        if not Utils.is_object(call) then
            return nil, "invalid_request",
                "tool call at index " .. call_index
                    .. " must be a JSON object"
        end
        for name in pairs(call) do
            if name ~= "id" and name ~= "name" and name ~= "arguments" then
                return nil, "invalid_request",
                    "tool call contains an unsupported field"
            end
        end
        if not Validation.is_non_empty_string(call.id)
            or not Validation.is_non_empty_string(call.name)
            or not Utils.is_object(call.arguments) then
            return nil, "invalid_request",
                "tool call at index " .. call_index
                    .. " requires non-empty id and name and an "
                    .. "arguments object"
        end
        if seen[call.id] then
            return nil, "invalid_request",
                "duplicate tool call id in message at index " .. index
        end
        seen[call.id] = true
    end
    return true
end

local function validate_messages(messages)
    if not JSON.is_array(messages) or #messages == 0 then
        return nil, "invalid_request",
            "messages must be a non-empty JSON array"
    end
    if #messages > MAX_MESSAGES then
        return nil, "invalid_request",
            "messages exceeds the maximum count of " .. MAX_MESSAGES
    end

    local text_bytes = 0
    local media_bytes = 0
    for index, message in ipairs(messages) do
        if not Utils.is_object(message) then
            return nil, "invalid_request",
                "message at index " .. index .. " must be a JSON object"
        end
        for name in pairs(message) do
            if name ~= "role" and name ~= "content"
                and name ~= "tool_calls" and name ~= "tool_call_id" then
                return nil, "invalid_request",
                    "message contains an unsupported field"
            end
        end
        if not ALLOWED_ROLES[message.role] then
            return nil, "invalid_request",
                "message at index " .. index .. " has an unsupported role"
        end
        if message.tool_call_id ~= nil and message.role ~= "tool" then
            return nil, "invalid_request",
                "tool_call_id is only allowed on tool messages"
        end
        if message.role == "tool"
            and not Validation.is_non_empty_string(message.tool_call_id) then
            return nil, "invalid_request",
                "tool message at index " .. index
                    .. " requires a non-empty tool_call_id"
        end
        local calls_ok, calls_code, calls_error =
            validate_tool_calls(message, index)
        if not calls_ok then
            return nil, calls_code, calls_error
        end
        if message.content == nil then
            return nil, "invalid_request",
                "message at index " .. index .. " requires content"
        end
        -- Reasoning parts carry provider state issued by one provider.
        -- The service neither replays them nor returns them, so they
        -- are refused explicitly instead of being dropped silently.
        if type(message.content) == "table"
            and JSON.is_array(message.content) then
            for _, part in ipairs(message.content) do
                if type(part) == "table" and part.type == "reasoning" then
                    return nil, "unsupported_content",
                        "reasoning content parts are not accepted by "
                            .. "the standalone service"
                end
            end
        end
        local content_ok, content_error = pcall(
            Content.validate,
            message.content,
            message.role,
            "message at index " .. index .. " content"
        )
        if not content_ok then
            local code = Errors.is(content_error)
                and content_error.kind or "invalid_content"
            return nil, code, tostring(content_error)
        end
        if type(message.content) == "string" then
            text_bytes = text_bytes + #message.content
        elseif JSON.is_array(message.content) then
            for _, part in ipairs(message.content) do
                if part.type == "text" then
                    text_bytes = text_bytes + #part.text
                elseif part.type == "image" or part.type == "audio" then
                    media_bytes = media_bytes
                        + #(part.data or part.url or "")
                end
            end
        else
            -- Structured tool-result JSON.
            text_bytes = text_bytes + serialized_bytes(message.content)
        end
        if message.tool_calls then
            text_bytes = text_bytes
                + serialized_bytes(message.tool_calls)
        end
        if text_bytes > MAX_TEXT_BYTES then
            return nil, "content_too_large",
                "messages exceed the maximum aggregate text size"
        end
        if media_bytes > MAX_MEDIA_BYTES then
            return nil, "content_too_large",
                "messages exceed the maximum aggregate media size"
        end
    end
    return true
end

local function validate_tools(runtime, tools)
    if tools == nil then
        return {}, {}
    end
    if not JSON.is_array(tools) or #tools > MAX_TOOLS then
        return nil, "invalid_request",
            "tools must be an array of at most " .. MAX_TOOLS
                .. " registered tool names"
    end
    local allowed = {}
    for _, name in ipairs(runtime:list_tools()) do
        allowed[name] = true
    end
    local names = {}
    local selected = {}
    for _, tool in ipairs(tools) do
        if type(tool) ~= "string" then
            return nil, "tool_definitions_unsupported",
                "tools must name tools the service operator registered "
                    .. "and allowlisted; client-defined tool definitions "
                    .. "are not executed by the standalone service"
        end
        if not Validation.is_non_empty_string(tool) then
            return nil, "invalid_request",
                "tools must contain only non-empty tool names"
        end
        if selected[tool] then
            return nil, "invalid_request",
                "tools contains duplicate name '" .. tool .. "'"
        end
        if not allowed[tool] then
            return nil, "tool_not_available",
                "tool '" .. tool .. "' is not registered and "
                    .. "allowlisted by the service operator"
        end
        local registered = runtime.tool_registry
            and runtime.tool_registry:get(tool)
        if registered and registered.host then
            return nil, "host_tool_unsupported",
                "tool '" .. tool .. "' is a host tool; the standalone "
                    .. "service has no host dispatch channel"
        end
        selected[tool] = true
        names[#names + 1] = tool
    end
    return names, selected
end

local function validate_response_format(provider, payload, mode)
    local response_format = payload.response_format
    local max_repairs = payload.max_repairs
    if response_format == nil then
        if max_repairs ~= nil then
            return nil, nil, "invalid_request",
                "max_repairs requires response_format"
        end
        return nil, nil
    end
    if not Utils.is_object(response_format)
        or response_format.type ~= "json_schema"
        or not Utils.is_object(response_format.schema) then
        return nil, nil, "invalid_response_format",
            "response_format must contain type 'json_schema' and a "
                .. "schema object"
    end
    for name in pairs(response_format) do
        if name ~= "type" and name ~= "schema" then
            return nil, nil, "invalid_response_format",
                "response_format contains an unsupported field"
        end
    end
    local schema_valid, schema_error = Schema.validate(
        response_format.schema)
    if not schema_valid then
        return nil, nil, "invalid_response_format",
            "invalid response_format schema: " .. tostring(schema_error)
    end
    if provider.supports_structured_output ~= true then
        return nil, nil, "structured_output_unsupported",
            "the configured chat provider does not support "
                .. "structured output"
    end
    if max_repairs == nil then
        max_repairs = mode == "stream" and 0 or 1
    end
    if not Validation.is_integer_in_range(max_repairs, 0, MAX_REPAIRS) then
        return nil, nil, "invalid_request",
            "max_repairs must be an integer between 0 and " .. MAX_REPAIRS
    end
    if mode == "stream" and max_repairs ~= 0 then
        return nil, nil, "invalid_request",
            "streaming structured output does not support repairs; "
                .. "set max_repairs to 0"
    end
    return response_format, max_repairs
end

local function validate_agent_policy(payload, selected_tools)
    local policy = {}
    if payload.max_steps ~= nil then
        if not Validation.is_integer_in_range(payload.max_steps, 1, 32) then
            return nil, "invalid_request",
                "max_steps must be an integer between 1 and 32"
        end
        policy.max_steps = payload.max_steps
    end
    if payload.max_tool_calls ~= nil then
        if not Validation.is_integer_in_range(
            payload.max_tool_calls, 0, 64) then
            return nil, "invalid_request",
                "max_tool_calls must be an integer between 0 and 64"
        end
        policy.max_tool_calls = payload.max_tool_calls
    end
    if payload.max_total_tokens ~= nil then
        if not Validation.is_positive_integer(payload.max_total_tokens)
            or payload.max_total_tokens > 9007199254740991 then
            return nil, "invalid_request",
                "max_total_tokens must be a positive safe integer"
        end
        policy.max_total_tokens = payload.max_total_tokens
    end
    if payload.max_duration_ms ~= nil then
        if not Validation.is_integer_in_range(
            payload.max_duration_ms, 1, 300000) then
            return nil, "invalid_request",
                "max_duration_ms must be an integer between 1 and 300000"
        end
        policy.max_duration_ms = payload.max_duration_ms
    end
    if payload.tool_retries ~= nil then
        if not Utils.is_object(payload.tool_retries) then
            return nil, "invalid_request",
                "tool_retries must be an object mapping tool names to "
                    .. "retry counts"
        end
        for name, retries in pairs(payload.tool_retries) do
            if not selected_tools[name] then
                return nil, "invalid_request",
                    "tool_retries names tool '" .. tostring(name)
                        .. "', which is not in the request tools"
            end
            if not Validation.is_integer_in_range(retries, 0, 10) then
                return nil, "invalid_request",
                    "tool_retries values must be integers between 0 and 10"
            end
        end
        policy.tool_retries = payload.tool_retries
    end
    return policy
end

--- Validate one chat, chat-stream, or agent-run request against the
--- configured provider and the operator-allowlisted tool registry.
--- Returns a spec table, or nil plus a stable error code and message.
function ChatCommon.validate_request(request, provider, runtime, mode)
    local payload, decode_error = Utils.decode_object(request)
    if not payload then
        return nil, "invalid_request", decode_error
    end
    if has_reserved_key(payload) then
        return nil, "invalid_request",
            "Request must not contain reserved _aither_* keys"
    end
    local allowed_fields = mode == "agent" and AGENT_FIELDS or CHAT_FIELDS
    for name in pairs(payload) do
        if UNSUPPORTED_AGENT_FIELDS[name] then
            return nil, "unsupported_agent_option",
                name .. " is not exposed by the standalone service; "
                    .. "agent runs here execute only operator-allowlisted "
                    .. "Lua tools without an approval or host dispatch "
                    .. "channel"
        end
        if not allowed_fields[name] then
            return nil, "invalid_request",
                "Request contains an unsupported field"
        end
    end

    local messages_ok, messages_code, messages_error =
        validate_messages(payload.messages)
    if not messages_ok then
        return nil, messages_code, messages_error
    end
    local support_ok, support_error = pcall(
        Content.validate_provider_support, provider, payload.messages)
    if not support_ok then
        local code = Errors.is(support_error)
            and support_error.kind or "unsupported_content"
        return nil, code, tostring(support_error)
    end

    local options, options_error = validate_options(
        payload.options,
        provider.service_option_allowlist or {}
    )
    if not options then
        return nil, "invalid_request", options_error
    end

    local tool_names, allowed_tools, tools_error =
        validate_tools(runtime, payload.tools)
    if not tool_names then
        return nil, allowed_tools, tools_error
    end
    if #tool_names > 0 and provider.supports_tools == false then
        return nil, "tools_unsupported",
            "the configured chat provider does not support tools"
    end

    local response_format, max_repairs, format_code, format_error =
        validate_response_format(provider, payload, mode)
    if format_code then
        return nil, format_code, format_error
    end

    local spec = {
        messages = payload.messages,
        options = options,
        tools = tool_names,
        allowed_tools = allowed_tools,
        response_format = response_format,
        max_repairs = max_repairs
    }
    if mode == "agent" then
        local policy, policy_code, policy_error =
            validate_agent_policy(payload, allowed_tools)
        if not policy then
            return nil, policy_code, policy_error
        end
        spec.policy = policy
    end
    return spec
end

--- Executing operator tools is a separate scope from plain data
--- access. Direct in-process route calls carry no auth_scopes and are
--- trusted; the HTTP server always sets the field.
function ChatCommon.tools_scope_error(request, spec)
    if #spec.tools == 0 then
        return nil
    end
    local scopes = request.auth_scopes
    if scopes == nil or scopes.tools == true then
        return nil
    end
    return Utils.error_response(
        403,
        "insufficient_scope",
        "Executing tools requires a bearer token with the tools scope",
        { ["WWW-Authenticate"] =
            'Bearer error="insufficient_scope", scope="tools"' }
    )
end

--- Reasoning parts and provider state never leave through the service.
--- Text, image, and audio parts and tool calls are preserved.
function ChatCommon.public_response(response)
    if type(response) ~= "table" or type(response.message) ~= "table"
        or not Content.has_non_text(response.message.content) then
        return response
    end
    local parts = Content.parts(response.message.content)
    if not parts then
        return response
    end
    local kept = {}
    local only_text = true
    for _, part in ipairs(parts) do
        if part.type ~= "reasoning" then
            kept[#kept + 1] = part
            if part.type ~= "text" then
                only_text = false
            end
        end
    end
    if #kept == #parts then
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
    if only_text then
        message.content = Content.text_of(kept)
    else
        message.content = kept
    end
    copy.message = message
    return copy
end

function ChatCommon.open_stream(runtime, spec, transport, messages)
    local config = runtime.config
    return runtime:chat_stream(messages or spec.messages, {
        options = spec.options,
        response_format = spec.response_format,
        max_repairs = spec.response_format and 0 or nil,
        timeout = config.timeout,
        total_timeout = config.total_timeout or config.timeout,
        _aither_allowed_tools = spec.allowed_tools,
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
    if Errors.is(message, "invalid_structured_output") then
        code = "invalid_structured_output"
        public_message =
            "Chat provider response did not match the required schema"
    elseif result == "timed_out" then
        code = "request_timeout"
        public_message = "Chat provider operation timed out"
    elseif result == "busy" then
        code = "service_busy"
        public_message = "The service is at its request capacity"
    elseif Errors.is(message, "provider_auth_failed") then
        code = "provider_auth_failed"
        public_message =
            "Chat provider rejected the configured credentials"
    elseif Errors.is(message, "rate_limited") then
        code = "rate_limited"
        public_message = "Chat provider rate limited the request"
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
                if event.type == "reasoning_delta" then
                    -- Reasoning never leaves through the service.
                elseif event.type == "tool_call_started"
                    or event.type == "tool_call_finished" then
                    -- Tool lifecycle only: arguments and results stay
                    -- inside the service.
                    local payload = {
                        id = event.id,
                        name = event.name
                    }
                    if event.type == "tool_call_finished" then
                        payload.ok = event.ok
                        payload.error_code = event.error_code
                    end
                    return "event: " .. event.type .. "\ndata: "
                        .. JSON.encode(payload) .. "\n\n"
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
