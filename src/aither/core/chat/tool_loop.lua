local Contract = require("aither.core.chat.contract")
local Chat = require("aither.core.chat")
local Hooks = require("aither.core.chat.hooks")
local JSON = require("aither.codecs.json")
local Schema = require("aither.schema")
local Validation = require("aither.utils.validation")
local Errors = require("aither.errors")

local ToolLoop = {}
local ToolStream = {}
ToolStream.__index = ToolStream

local HOOK_INTERVAL = 1000
local copy_value = Hooks.copy

local function copy_messages(messages)
    local copied = {}
    for index, message in ipairs(messages) do
        copied[index] = copy_value(message)
    end
    return copied
end

local function allowed_tools(runtime, allowed_tool_names)
    local tools = {}
    for _, name in ipairs(runtime:list_tools()) do
        if allowed_tool_names and not allowed_tool_names[name] then
            goto continue
        end
        local tool = runtime.tool_registry:get(name)
        tools[#tools + 1] = {
            type = "function",
            ["function"] = {
                name = tool.name,
                description = tool.description or "",
                parameters = tool.input_schema
            }
        }
        ::continue::
    end
    return tools
end

-- The per-Aitheron allowlist filters which tools are offered to the
-- provider, but offering is not authorization: a provider can still
-- request a tool it was not offered, so execution checks the same
-- allowlist again before any handler runs.
local function tool_permitted(state, tool)
    if not tool or not tool.allowed then
        return false
    end
    if state.allowed_tool_names
        and not state.allowed_tool_names[tool.name] then
        return false
    end
    return true
end

local function has_hooks(runtime)
    for _, hooks in pairs(runtime.hooks) do
        if #hooks > 0 then
            return true
        end
    end
    return false
end

local function monotonic_ms(runtime)
    if runtime.transport_monotonic_ms then
        return runtime.transport_monotonic_ms()
    end
    if runtime.scheduler then
        return runtime.scheduler.clock()
    end
    return require("aither.transport.native").monotonic_ms()
end

-- provider_override carries the instance an Aitheron resolved from its
-- declared named provider; nil means the Runtime-level chat provider.
local function start_state(
    runtime,
    messages,
    options,
    streaming,
    allowed_tool_names,
    provider_override
)
    Contract.validate_messages(messages)
    local provider = provider_override or runtime.config.chat_provider
    if not provider then
        error("No chat provider is configured", 3)
    end

    local tools = allowed_tools(runtime, allowed_tool_names)
    if #tools > 0 and provider.supports_tools == false then
        error("Configured chat provider does not support tools", 3)
    end

    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end

    -- Split provider-neutral options from provider-specific ones, then validate
    -- that the configured provider supports every neutral option requested.
    local neutral_options, provider_options_raw = Contract.normalize_chat_options(options)
    Contract.validate_chat_option_support(provider, neutral_options)

    local response_format = options.response_format
    local max_repairs = options.max_repairs
    if response_format ~= nil then
        if type(response_format) ~= "table"
            or response_format.type ~= "json_schema"
            or type(response_format.schema) ~= "table" then
            error("response_format must contain type = 'json_schema' and a schema", 3)
        end
        local schema_valid, schema_error = Schema.validate(response_format.schema)
        if not schema_valid then
            error("Invalid response_format schema: " .. schema_error, 3)
        end
        if provider.supports_structured_output ~= true then
            error("Configured chat provider does not support structured output", 3)
        end
        if max_repairs == nil then
            max_repairs = streaming and 0 or 1
        end
        if not Validation.is_non_negative_integer(max_repairs)
            or max_repairs > 65536 then
            error("max_repairs must be a non-negative integer no greater than 65536", 3)
        end
    elseif max_repairs ~= nil then
        error("max_repairs requires response_format", 3)
    end

    if #runtime.tool_registry:list() == 0
        and not has_hooks(runtime)
        and response_format == nil then
        return nil
    end

    local provider_options = {}
    -- Provider-neutral options go at the top level.
    for key, value in pairs(neutral_options) do
        provider_options[key] = value
    end
    -- Provider-specific options go under the `options` sub-table, as each
    -- provider already expects (see each provider's GENERATION_OPTIONS).
    -- Internal _aither_* keys (e.g. _aither_transport) must stay at the top
    -- level of provider_options; response_format, max_repairs, tools, and
    -- on_retry are handled at the top level too.
    local provider_specific = {}
    for key, value in pairs(provider_options_raw) do
        if key ~= "response_format"
            and key ~= "max_repairs"
            and key ~= "tools"
            and key ~= "on_retry"
            and key:sub(1, 8) ~= "_aither_" then
            provider_specific[key] = value
        else
            provider_options[key] = value
        end
    end
    if next(provider_specific) ~= nil then
        provider_options.options = provider_specific
    end
    provider_options = Contract.copy_options(
        provider_options,
        runtime.config.timeout,
        runtime.config.total_timeout
    )
    provider_options.max_repairs = nil
    provider_options.response_format = copy_value(response_format)
    if #tools > 0 then
        provider_options.tools = tools
    else
        provider_options.tools = nil
    end
    -- Configure retry event callback so retry attempts are observable.
    provider_options.on_retry = function(attempt, delay_ms, last_error)
        local err_kind = "unknown"
        if Errors.is(last_error) then
            err_kind = last_error.kind or "unknown"
        end
        runtime.events:push({
            type = "retry",
            operation = "chat",
            provider = provider.model or "unknown",
            model = provider.model or "unknown",
            duration_ms = delay_ms,
            outcome = "error",
            error_code = err_kind,
            attempt = attempt,
        })
    end
    local total_timeout = provider_options.total_timeout
    if not Validation.is_finite_positive_number(total_timeout) then
        error("total_timeout must be a finite positive number", 3)
    end

    local state = {
        runtime = runtime,
        provider = provider,
        provider_options = provider_options,
        working = copy_messages(messages),
        allowed_tool_names = allowed_tool_names,
        tool_messages = {},
        tool_events = {},
        response_format = copy_value(response_format),
        max_repairs = max_repairs or 0,
        repairs = 0,
        steps = 0,
        deadline_ms = monotonic_ms(runtime) + math.ceil(total_timeout * 1000),
        timeout = provider_options.timeout or runtime.config.timeout
    }
    runtime.tool_call_events = state.tool_events
    return state
end

local function remaining_seconds(state)
    local remaining_ms = state.deadline_ms - monotonic_ms(state.runtime)
    if remaining_ms <= 0 then
        error("total_timeout exceeded", 3)
    end
    return remaining_ms / 1000
end

local function provider_options(state)
    local remaining = remaining_seconds(state)
    local options = Contract.copy_options(state.provider_options)
    options.response_format = copy_value(state.response_format)
    options.tools = copy_value(state.provider_options.tools)
    options.total_timeout = remaining
    options.timeout = math.min(state.timeout, remaining)
    return options
end

local function provider_messages(state)
    local messages = Hooks.before(
        state.runtime,
        "before_provider",
        state.working
    )
    local valid = pcall(Contract.validate_messages, messages)
    if not valid then
        error("hook_failed: before_provider", 3)
    end
    return messages
end

local function observe_provider_response(state, response)
    Hooks.after(state.runtime, "after_provider", response)
end

local function parse_structured_response(state, response)
    if not state.response_format then
        return true
    end
    local ok, parsed = pcall(JSON.decode, response.message.content)
    if not ok then
        return false, "invalid JSON"
    end
    local matches, validation_error = Schema.matches(
        parsed,
        state.response_format.schema
    )
    if not matches then
        return false, validation_error
    end
    response.parsed = parsed
    return true
end

local function request_chat(state)
    local runtime = state.runtime
    local id = state.provider and tostring(state.provider.model) or "unknown"
    local started = monotonic_ms(runtime)
    local ok, response_or_err = pcall(function()
        return Contract.validate_response(
            state.provider:chat(provider_messages(state), provider_options(state))
        )
    end)
    local duration_ms = math.max(0, monotonic_ms(runtime) - started)
    if not ok then
        runtime.events:push({
            type = "provider",
            id = id,
            operation = "chat",
            provider = state.provider.model or "unknown",
            model = state.provider.model or "unknown",
            duration_ms = duration_ms,
            outcome = "error",
            error_code = Errors.is(response_or_err) and response_or_err.kind or "unknown",
            attempt = nil,
            timestamp = nil,
        })
        error(response_or_err, 0)
    end
    local response = response_or_err
    observe_provider_response(state, response)
    runtime.events:push({
        type = "provider",
        id = id,
        operation = "chat",
        provider = state.provider.model or "unknown",
        model = state.provider.model or "unknown",
        duration_ms = duration_ms,
        outcome = "success",
        attempt = nil,
        timestamp = nil,
    })
    return response
end

local function append_repair_message(state, reason)
    state.working[#state.working + 1] = {
        role = "user",
        content = "The previous response was not valid JSON matching the required schema: "
            .. reason .. ". Return only valid JSON."
    }
end

local function append_tool_message(state, message)
    local copied = copy_value(message)
    state.working[#state.working + 1] = copied
    state.tool_messages[#state.tool_messages + 1] = copy_value(copied)
end

local function encode_result(value)
    if type(value) == "string" then
        if not utf8.len(value) then
            error("tool result must be valid UTF-8", 0)
        end
        return value
    end
    if value == nil then
        value = JSON.null
    end
    return JSON.encode(value)
end

local function truncate_result(text, maximum)
    if #text <= maximum then
        return text
    end
    -- Do not split a UTF-8 sequence, which has at most three continuation bytes.
    local last = maximum
    while last > 0 and maximum - last < 3 do
        local following = text:byte(last + 1)
        if following < 0x80 or following > 0xbf then
            break
        end
        last = last - 1
    end
    return text:sub(1, last)
end

local function invoke_handler(state, tool, arguments)
    local runtime = state.runtime
    local started = monotonic_ms(runtime)
    local remaining_ms = state.deadline_ms - started
    if remaining_ms <= 0 then
        error("total_timeout exceeded", 3)
    end
    local handler_timeout_ms = math.min(tool.timeout, remaining_ms)
    local tool_deadline = started + handler_timeout_ms
    local instructions = 0
    local expiration
    local thread = coroutine.create(function()
        return tool.handler(copy_value(arguments), {
            timeout = handler_timeout_ms / 1000,
            deadline_ms = tool_deadline
        })
    end)

    local hook = function()
        instructions = instructions + HOOK_INTERVAL
        if instructions > runtime.config.limits.max_instructions_per_call then
            expiration = "instructions"
            error("limit_exceeded: instructions", 0)
        end
        local now = monotonic_ms(runtime)
        if now >= state.deadline_ms then
            expiration = "total_timeout"
            error("total_timeout exceeded", 0)
        end
        if now >= tool_deadline then
            expiration = "tool_timeout"
            error("tool_timeout", 0)
        end
    end

    if type(debug) ~= "table" or type(debug.sethook) ~= "function" then
        error("Tool handlers require debug.sethook for instruction limits", 3)
    end
    debug.sethook(thread, hook, "", HOOK_INTERVAL)
    local ok, result = coroutine.resume(thread)
    debug.sethook(thread)

    if expiration == "total_timeout" then
        error("total_timeout exceeded", 3)
    end
    if not ok or coroutine.status(thread) ~= "dead" then
        return false, nil
    end
    if monotonic_ms(runtime) >= state.deadline_ms then
        error("total_timeout exceeded", 3)
    end
    if expiration == "tool_timeout" or monotonic_ms(runtime) >= tool_deadline then
        return false, nil
    end
    return true, result
end

local function record_event(state, event)
    state.tool_events[#state.tool_events + 1] = event
end

local function reserve_tool_step(state)
    if state.steps >= state.runtime.config.max_tool_steps then
        error("max_steps_exceeded", 3)
    end
    state.steps = state.steps + 1
end

local function execute_tool(
    state,
    call,
    started,
    start_event_emitted,
    step_reserved
)
    if not step_reserved then
        reserve_tool_step(state)
    end
    local runtime = state.runtime
    started = started or monotonic_ms(runtime)
    if not start_event_emitted then
        record_event(state, {
            type = "tool_call_started",
            id = call.id,
            name = call.name
        })
    end

    local tool = runtime.tool_registry:find(call.name)
    local result
    local tool_error
    local total_timeout = false
    if not tool_permitted(state, tool) then
        tool_error = "tool_not_available"
    else
        if tool.host then
            error(
                "host_tool_requires_stream: use open_chat_stream and submit_tool_result",
                3
            )
        end
        local arguments = Hooks.before_tool(
            runtime,
            call.arguments,
            tool.name
        )
        if type(arguments) ~= "table" then
            error("hook_failed: before_tool", 3)
        end
        local arguments_valid = Schema.matches(arguments, tool.input_schema)
        if not arguments_valid then
            tool_error = "invalid_arguments"
        else
            local invoke_ok, ok, value = pcall(
                invoke_handler,
                state,
                tool,
                arguments
            )
            if not invoke_ok then
                tool_error = "tool_failed"
                total_timeout = tostring(ok):find("total_timeout exceeded", 1, true) ~= nil
            elseif not ok then
                tool_error = "tool_failed"
            else
                local encoded_ok, encoded = pcall(encode_result, value)
                if not encoded_ok then
                    tool_error = "tool_failed"
                else
                    result = truncate_result(
                        encoded,
                        runtime.config.max_tool_result_bytes
                    )
                end
            end
            Hooks.after(runtime, "after_tool", {
                name = tool.name,
                arguments = arguments,
                result = result,
                error = tool_error,
                ok = tool_error == nil
            })
        end
    end

    local finished = monotonic_ms(runtime)
    record_event(state, {
        type = "tool_call_finished",
        id = call.id,
        name = call.name,
        ok = tool_error == nil,
        duration_ms = math.max(0, finished - started)
    })
    append_tool_message(state, {
        role = "tool",
        content = tool_error or result,
        tool_call_id = call.id
    })
    return tool_error == nil, total_timeout
end

local function host_tool_request(self, call)
    local state = self.state
    local tool = state.runtime.tool_registry:find(call.name)
    if not tool_permitted(state, tool) or not tool.host then
        return nil
    end

    reserve_tool_step(state)
    local started = monotonic_ms(state.runtime)
    record_event(state, {
        type = "tool_call_started",
        id = call.id,
        name = call.name
    })

    local arguments = Hooks.before_tool(state.runtime, call.arguments, tool.name)
    if type(arguments) ~= "table" then
        error("hook_failed: before_tool", 3)
    end
    local arguments_valid = Schema.matches(arguments, tool.input_schema)
    if not arguments_valid then
        local finished = monotonic_ms(state.runtime)
        record_event(state, {
            type = "tool_call_finished",
            id = call.id,
            name = call.name,
            ok = false,
            duration_ms = math.max(0, finished - started)
        })
        append_tool_message(state, {
            role = "tool",
            content = "invalid_arguments",
            tool_call_id = call.id
        })
        return {
            type = "tool_call_finished",
            id = call.id,
            name = call.name,
            ok = false,
            duration_ms = math.max(0, finished - started)
        }
    end

    local remaining_ms = state.deadline_ms - started
    if remaining_ms <= 0 then
        error("total_timeout exceeded", 3)
    end
    local timeout_ms = math.min(tool.timeout, remaining_ms)
    self.pending_host_call = {
        call = copy_value(call),
        tool = tool,
        arguments = copy_value(arguments),
        started = started,
        deadline_ms = started + timeout_ms
    }
    return {
        type = "tool_call_requested",
        id = call.id,
        name = call.name,
        arguments = copy_value(arguments),
        timeout_ms = math.max(1, math.floor(timeout_ms))
    }
end

local function validate_host_tool_result(envelope)
    if type(envelope) ~= "table" or type(envelope.ok) ~= "boolean" then
        error("invalid_host_tool_result: expected an object with boolean ok", 3)
    end
    for key in pairs(envelope) do
        if key ~= "ok" and key ~= "result" and key ~= "error" then
            error("invalid_host_tool_result: unsupported field '" .. tostring(key) .. "'", 3)
        end
    end

    if envelope.ok then
        if envelope.error ~= nil then
            error("invalid_host_tool_result: successful result cannot include error", 3)
        end
        return true, envelope.result
    end

    if envelope.result ~= nil
        or type(envelope.error) ~= "table"
        or not Validation.is_non_empty_string(envelope.error.code)
        or type(envelope.error.message) ~= "string" then
        error(
            "invalid_host_tool_result: failure requires an error code and message",
            3
        )
    end
    return false, envelope.error
end

function ToolStream:submit_tool_result(call_id, envelope)
    if self.closed or self.completed then
        error("Chat stream is not active", 2)
    end
    local pending = self.pending_host_call
    if not pending then
        error("No host tool result is pending for this chat stream", 2)
    end
    if call_id ~= pending.call.id then
        error("host_tool_call_id_mismatch: result does not match the pending call", 2)
    end
    remaining_seconds(self.state)
    if monotonic_ms(self.state.runtime) >= pending.deadline_ms then
        -- A host handler that overruns its deadline becomes a structured
        -- tool failure the model can recover from, matching in-runtime
        -- handler timeouts, instead of aborting the whole chat.
        envelope = {
            ok = false,
            error = {
                code = "tool_timeout",
                message = "Host tool " .. pending.tool.name
                    .. " exceeded its timeout"
            }
        }
    end

    local ok, value = validate_host_tool_result(envelope)
    local result
    local tool_error
    if ok then
        local encoded_ok, encoded = pcall(encode_result, value)
        if not encoded_ok then
            error("invalid_host_tool_result: result is not JSON serializable", 2)
        end
        result = truncate_result(
            encoded,
            self.state.runtime.config.max_tool_result_bytes
        )
    else
        tool_error = value.code
        local encoded_ok, encoded = pcall(JSON.encode, {
            error = {
                code = value.code,
                message = value.message
            }
        })
        if not encoded_ok then
            error("invalid_host_tool_result: error is not JSON serializable", 2)
        end
        result = truncate_result(
            encoded,
            self.state.runtime.config.max_tool_result_bytes
        )
    end

    local finished = monotonic_ms(self.state.runtime)
    Hooks.after(self.state.runtime, "after_tool", {
        name = pending.tool.name,
        arguments = pending.arguments,
        result = ok and result or nil,
        error = tool_error,
        ok = ok
    })
    record_event(self.state, {
        type = "tool_call_finished",
        id = pending.call.id,
        name = pending.tool.name,
        ok = ok,
        duration_ms = math.max(0, finished - pending.started)
    })
    append_tool_message(self.state, {
        role = "tool",
        content = result,
        tool_call_id = pending.call.id
    })
    self.pending_host_call = nil
    return true
end

local function prepare_calls(state, response)
    local assistant = copy_value(response.message)
    append_tool_message(state, assistant)
    return assistant.tool_calls
end

local function response_has_tool_calls(response)
    return response.finish_reason == "tool_calls"
        or response.message.tool_calls ~= nil
end

local function complete_with_state(state)
    while true do
        local response = request_chat(state)
        if not response_has_tool_calls(response) then
            remaining_seconds(state)
            local valid, validation_error = parse_structured_response(state, response)
            if valid then
                return response, state.tool_messages
            end
            if state.repairs >= state.max_repairs then
                error("invalid_structured_output: " .. validation_error, 3)
            end
            state.repairs = state.repairs + 1
            append_repair_message(state, validation_error)
        else
            if type(response.message.tool_calls) ~= "table"
                or #response.message.tool_calls == 0 then
                error("Chat provider returned tool_calls without any calls", 3)
            end

            local calls = prepare_calls(state, response)
            for _, call in ipairs(calls) do
                remaining_seconds(state)
                local _, total_timeout = execute_tool(state, call)
                if total_timeout then
                    error("total_timeout exceeded", 3)
                end
                remaining_seconds(state)
            end
        end
    end
end

local function chat_config(runtime, provider)
    if not provider or provider == runtime.config.chat_provider then
        return runtime.config
    end
    return {
        chat_provider = provider,
        timeout = runtime.config.timeout,
        total_timeout = runtime.config.total_timeout
    }
end

function ToolLoop.complete_turn(
    runtime,
    messages,
    options,
    allowed_tool_names,
    provider
)
    local state = start_state(
        runtime, messages, options, false, allowed_tool_names, provider)
    if not state then
        return Chat.complete(chat_config(runtime, provider), messages, options), {}
    end
    return complete_with_state(state)
end

function ToolLoop.complete(runtime, messages, options)
    local response = ToolLoop.complete_turn(runtime, messages, options)
    return response
end

local function open_provider_stream(state)
    local messages = provider_messages(state)
    return Chat.open_stream(
        chat_config(state.runtime, state.provider),
        messages,
        provider_options(state)
    )
end

function ToolStream:tool_messages()
    return copy_messages(self.state.tool_messages)
end

local function close_provider_stream(self)
    if not self.provider_stream then
        return
    end
    local provider_stream = self.provider_stream
    self.provider_stream = nil
    provider_stream:close()
end

function ToolStream:close()
    if self.closed then
        return
    end
    self.closed = true
    close_provider_stream(self)
end

function ToolStream:next()
    if self.closed or self.completed then
        return nil
    end
    if self.pending_host_call then
        error("host_tool_result_required: submit the pending tool result before reading again", 2)
    end
    if self.pending_failure then
        local failure = self.pending_failure
        self.pending_failure = nil
        error(failure, 2)
    end

    while true do
        if self.active_call then
            local call = self.active_call
            self.active_call = nil
            local _, total_timeout = execute_tool(
                self.state,
                call,
                monotonic_ms(self.state.runtime),
                true,
                true
            )
            if total_timeout then
                self.pending_failure = "total_timeout exceeded"
            else
                remaining_seconds(self.state)
            end
            return copy_value(self.state.tool_events[#self.state.tool_events])
        end

        if self.calls then
            if self.call_index <= #self.calls then
                local call = self.calls[self.call_index]
                self.call_index = self.call_index + 1
                local host_event = host_tool_request(self, call)
                if host_event then
                    return host_event
                end
                reserve_tool_step(self.state)
                self.active_call = call
                record_event(self.state, {
                    type = "tool_call_started",
                    id = call.id,
                    name = call.name
                })
                return {
                    type = "tool_call_started",
                    id = call.id,
                    name = call.name
                }
            end
            self.calls = nil
            close_provider_stream(self)
            self.provider_stream = open_provider_stream(self.state)
        end

        local event = self.provider_stream:next()
        if not event then
            error("Chat provider stream ended before completion", 2)
        end
        if event.type == "delta" then
            if type(event.content) ~= "string" then
                error("Chat provider returned an invalid stream event", 2)
            end
            return event
        end

        if event.type ~= "completed" then
            error("Chat provider returned an invalid stream event", 2)
        end
        close_provider_stream(self)
        local response = Contract.validate_response(event.response)
        observe_provider_response(self.state, response)
        event.response = response
        if response_has_tool_calls(response) then
            if type(response.message.tool_calls) ~= "table"
                or #response.message.tool_calls == 0 then
                error("Chat provider returned tool_calls without any calls", 2)
            end
            self.calls = prepare_calls(self.state, response)
            self.call_index = 1
        else
            remaining_seconds(self.state)
            local valid, validation_error = parse_structured_response(
                self.state,
                response
            )
            if not valid then
                error("invalid_structured_output: " .. validation_error, 2)
            end
            event.response = response
            self.completed = true
            return event
        end
    end
end

function ToolLoop.open_stream(
    runtime,
    messages,
    options,
    allowed_tool_names,
    provider
)
    local state = start_state(
        runtime, messages, options, true, allowed_tool_names, provider)
    if not state then
        return Chat.open_stream(chat_config(runtime, provider), messages, options)
    end
    if state.response_format and state.max_repairs ~= 0 then
        error("Streaming structured output does not support repairs; set max_repairs = 0", 2)
    end

    local stream = setmetatable({
        state = state,
        provider_stream = open_provider_stream(state),
        calls = nil,
        call_index = 1,
        active_call = nil,
        completed = false,
        closed = false
    }, ToolStream)
    return stream
end

function ToolLoop.events(runtime)
    return runtime.tool_call_events or {}
end

return ToolLoop
