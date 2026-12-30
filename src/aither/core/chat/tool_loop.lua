local Content = require("aither.core.chat.content")
local Contract = require("aither.core.chat.contract")
local Chat = require("aither.core.chat")
local Hooks = require("aither.core.chat.hooks")
local JSON = require("aither.codecs.json")
local Schema = require("aither.schema")
local Validation = require("aither.utils.validation")
local Errors = require("aither.errors")
local Observability = require("aither.core.observability")
local Cancellation = require("aither.transport.cancellation")

local ToolLoop = {}
local ToolStream = {}
ToolStream.__index = ToolStream

-- Runtime failures hosts branch on carry a stable code. Raising a
-- structured error at level 0 keeps the internal Lua source path out
-- of the message that crosses the SDK boundary.
local function raise_coded(kind, message)
    error(Errors.new(kind, {
        message = message,
        retryable = false
    }), 0)
end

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

-- Observability context for one top-level operation. Callers that already
-- started a trace (an Aitheron turn, so memory retrieval, compaction, and
-- the chat itself correlate) pass it in; otherwise a fresh trace starts
-- here. Emission goes through the tracker, which never raises, so a
-- failing event consumer cannot fail the turn.
local function trace_context(runtime, context)
    context = context or {}
    if not context.trace_id then
        local trace = runtime.observability:new_trace(context.aitheron_id)
        context.trace_id = trace.trace_id
    end
    return context
end

local function outcome_for_code(code)
    if code == "deadline_exceeded" or code == "timeout"
        or code == "tool_timeout" then
        return "timeout"
    end
    if code == "cancelled" then
        return "cancelled"
    end
    return "error"
end

local function emit_provider(runtime, context, fields)
    local provider_name, model = Observability.provider_identity(
        fields.provider_instance, context.provider_name)
    runtime.observability:emit({
        type = "provider",
        operation = fields.operation,
        trace_id = context.trace_id,
        span_id = fields.span_id,
        parent_span_id = fields.parent_span_id,
        aitheron_id = context.aitheron_id,
        step = fields.step,
        provider = provider_name,
        model = fields.model or model,
        duration_ms = fields.duration_ms,
        outcome = fields.outcome,
        error_code = fields.error_code,
        finish_reason = fields.finish_reason,
        usage = fields.usage and copy_value(fields.usage) or nil,
        payload = fields.payload
    })
end

local function provider_payload(runtime, messages, response)
    if not runtime.observability.include_payloads then
        return nil
    end
    local payload = {
        messages = Observability.bounded_payload(messages)
    }
    if response and type(response.message) == "table" then
        payload.response_content = Observability.bounded_payload(
            response.message.content)
        if response.message.tool_calls then
            payload.tool_calls = Observability.bounded_payload(
                response.message.tool_calls)
        end
    end
    return payload
end

local function emit_tool(runtime, context, fields)
    local payload
    if runtime.observability.include_payloads then
        payload = {
            arguments = Observability.bounded_payload(fields.arguments),
            result = Observability.bounded_payload(fields.result)
        }
    end
    runtime.observability:emit({
        type = "tool",
        operation = "tool_call",
        id = fields.call_id,
        trace_id = context.trace_id,
        parent_span_id = fields.parent_span_id,
        aitheron_id = context.aitheron_id,
        step = fields.step,
        provider = "runtime",
        tool_name = fields.name,
        duration_ms = fields.duration_ms,
        outcome = fields.ok and "success"
            or outcome_for_code(fields.error_code),
        error_code = fields.error_code,
        attempt = fields.attempt,
        payload = payload
    })
end

-- provider_override carries the instance an Aitheron resolved from its
-- declared named provider; nil means the Runtime-level chat provider.
-- agent carries the normalized agent-loop policy (see
-- normalize_agent_options); nil keeps the plain chat tool loop, whose
-- limits and error surface are unchanged.
local function start_state(
    runtime,
    messages,
    options,
    streaming,
    allowed_tool_names,
    provider_override,
    agent,
    context
)
    context = trace_context(runtime, context)
    Contract.validate_messages(messages)
    local provider = provider_override or runtime.config.chat_provider
    if not provider then
        error("No chat provider is configured", 3)
    end

    local tools = allowed_tools(runtime, allowed_tool_names)
    if #tools > 0 and provider.supports_tools == false then
        error("Configured chat provider does not support tools", 3)
    end
    Content.validate_provider_support(provider, messages)

    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end

    -- Split provider-neutral options from provider-specific ones, then validate
    -- that the configured provider supports every neutral option requested.
    local neutral_options = Contract.normalize_chat_options(options)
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

    if not agent
        and #runtime.tool_registry:list() == 0
        and not has_hooks(runtime)
        and response_format == nil then
        return nil
    end

    -- One placement rule shared with plain chat and streaming: neutral and
    -- Runtime-owned keys at the top level, provider-declared
    -- top_level_options (think, thinking, reasoning, ...) at the top
    -- level, other provider-specific options under `options`.
    local provider_options = Contract.provider_call_options(provider, options)
    provider_options = Contract.copy_options(
        provider_options,
        runtime.config.timeout,
        runtime.config.total_timeout
    )
    -- timeout/total_timeout are Runtime configuration, not chat options:
    -- the loop deadline always comes from the Runtime config (capped by
    -- an agent run below), and scheduled executions enforce their own
    -- per-call deadline in the scheduler. A caller-supplied value in
    -- chat options must not silently shrink the loop deadline.
    provider_options.timeout = runtime.config.timeout
    provider_options.total_timeout = runtime.config.total_timeout
    Cancellation.with_predicate(provider_options)
    provider_options._aither_streaming_provider = nil
    provider_options.max_repairs = nil
    provider_options.response_format = copy_value(response_format)
    if #tools > 0 then
        provider_options.tools = tools
    else
        provider_options.tools = nil
    end
    -- Configure retry event callback so retry attempts are observable.
    -- The state table is assigned below; the closure reads the current
    -- provider span from it so retries correlate with their call.
    local state_ref = {}
    provider_options.on_retry = function(attempt, delay_ms, last_error)
        local provider_name, model = Observability.provider_identity(
            provider, context.provider_name)
        runtime.observability:emit({
            type = "retry",
            operation = streaming and "chat_stream" or "chat",
            trace_id = context.trace_id,
            parent_span_id = state_ref.state
                and state_ref.state.current_provider_span_id or nil,
            aitheron_id = context.aitheron_id,
            step = state_ref.state and state_ref.state.agent_step or nil,
            provider = provider_name,
            model = model,
            duration_ms = delay_ms,
            outcome = "error",
            error_code = Observability.error_code(
                last_error, "provider_error"),
            attempt = attempt
        })
    end
    local total_timeout = provider_options.total_timeout
    if not Validation.is_finite_positive_number(total_timeout) then
        error("total_timeout must be a finite positive number", 3)
    end
    if agent and agent.max_duration_ms then
        -- The run deadline caps the whole loop; it never extends the
        -- configured total_timeout.
        total_timeout = math.min(
            total_timeout,
            agent.max_duration_ms / 1000
        )
        provider_options.total_timeout = total_timeout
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
        streaming_provider = options._aither_streaming_provider == true,
        max_repairs = max_repairs or 0,
        repairs = 0,
        steps = 0,
        agent = agent,
        context = context,
        deadline_ms = monotonic_ms(runtime) + math.ceil(total_timeout * 1000),
        timeout = provider_options.timeout or runtime.config.timeout
    }
    state_ref.state = state
    return state
end

local function check_cancelled(state)
    Cancellation.check(
        state.provider_options,
        state.provider.provider_name or state.provider.model or "chat")
end

local function remaining_seconds(state)
    check_cancelled(state)
    local remaining_ms = state.deadline_ms - monotonic_ms(state.runtime)
    if remaining_ms <= 0 then
        raise_coded("deadline_exceeded", "total_timeout exceeded")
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
        raise_coded("hook_failed", "hook_failed: before_provider")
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
    local ok, parsed = pcall(
        JSON.decode, Content.text_of(response.message.content))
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
    local span_id = runtime.observability:new_span_id()
    state.current_provider_span_id = span_id
    local started = monotonic_ms(runtime)
    local messages
    local ok, response_or_err = pcall(function()
        messages = provider_messages(state)
        check_cancelled(state)
        local response = state.provider:chat(
            messages, provider_options(state))
        -- A custom provider ignoring its options stops here: a result
        -- produced after cancellation or the loop deadline is
        -- discarded with an explicit error instead of driving tools
        -- or completing the turn.
        remaining_seconds(state)
        return Contract.validate_response(response)
    end)
    local duration_ms = math.max(0, monotonic_ms(runtime) - started)
    state.current_provider_span_id = nil
    if not ok then
        local code = Observability.error_code(
            response_or_err, "provider_error")
        emit_provider(runtime, state.context, {
            operation = "chat",
            span_id = span_id,
            parent_span_id = state.step_span_id
                or state.context.parent_span_id,
            step = state.agent_step,
            provider_instance = state.provider,
            duration_ms = duration_ms,
            outcome = outcome_for_code(code),
            error_code = code,
            payload = provider_payload(runtime, messages)
        })
        error(response_or_err, 0)
    end
    local response = response_or_err
    state.last_provider_span_id = span_id
    observe_provider_response(state, response)
    emit_provider(runtime, state.context, {
        operation = "chat",
        span_id = span_id,
        parent_span_id = state.step_span_id
            or state.context.parent_span_id,
        step = state.agent_step,
        provider_instance = state.provider,
        model = response.model,
        duration_ms = duration_ms,
        outcome = "success",
        finish_reason = response.finish_reason,
        usage = response.usage,
        payload = provider_payload(runtime, messages, response)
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
        raise_coded("deadline_exceeded", "total_timeout exceeded")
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
        if Cancellation.is_cancelled(state.provider_options) then
            expiration = "cancelled"
            error(Cancellation.error(tool.name), 0)
        end
        if instructions > runtime.config.limits.max_instructions_per_call then
            expiration = "instructions"
            error("limit_exceeded: instructions", 0)
        end
        local now = monotonic_ms(runtime)
        if now >= state.deadline_ms then
            expiration = "total_timeout"
            raise_coded("deadline_exceeded", "total_timeout exceeded")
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

    if expiration == "cancelled" then
        error(Cancellation.error(tool.name), 0)
    end
    if expiration == "total_timeout" then
        raise_coded("deadline_exceeded", "total_timeout exceeded")
    end
    if not ok or coroutine.status(thread) ~= "dead" then
        check_cancelled(state)
        return false, nil
    end
    check_cancelled(state)
    if monotonic_ms(runtime) >= state.deadline_ms then
        raise_coded("deadline_exceeded", "total_timeout exceeded")
    end
    if expiration == "tool_timeout" or monotonic_ms(runtime) >= tool_deadline then
        return false, nil
    end
    return true, result
end

-- Runtime-level tool event inspection log. Each turn also keeps its own
-- list on its state; the Runtime log appends every recorded event in
-- recording order so interleaved streams cannot clobber each other's
-- events by merely opening. The log is bounded: once it holds this many
-- events, recording a new one drops the oldest.
local TOOL_EVENT_LOG_LIMIT = 1024

local function record_event(state, event)
    state.tool_events[#state.tool_events + 1] = event
    local runtime = state.runtime
    local log = runtime.tool_call_events
    if not log then
        log = {}
        runtime.tool_call_events = log
    end
    log[#log + 1] = event
    if #log > TOOL_EVENT_LOG_LIMIT then
        table.remove(log, 1)
    end
end

local function reserve_tool_step(state)
    if state.steps >= state.runtime.config.max_tool_steps then
        raise_coded("max_steps_exceeded",
            "max_steps_exceeded: chat reached max_tool_steps = "
                .. state.runtime.config.max_tool_steps)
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
    local tool_arguments = call.arguments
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
            raise_coded("hook_failed", "hook_failed: before_tool")
        end
        tool_arguments = arguments
        local arguments_valid = Schema.matches(arguments, tool.input_schema)
        if not arguments_valid then
            tool_error = "invalid_arguments"
        else
            check_cancelled(state)
            local invoke_ok, ok, value = pcall(
                invoke_handler,
                state,
                tool,
                arguments
            )
            if not invoke_ok and Errors.is(ok, "cancelled") then
                error(ok, 0)
            end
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
    emit_tool(runtime, state.context, {
        call_id = call.id,
        name = call.name,
        parent_span_id = state.step_span_id
            or state.last_provider_span_id
            or state.context.parent_span_id,
        step = state.agent_step,
        duration_ms = math.max(0, finished - started),
        ok = tool_error == nil,
        error_code = tool_error,
        arguments = tool_arguments,
        result = result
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
    check_cancelled(state)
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
        raise_coded("hook_failed", "hook_failed: before_tool")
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
        emit_tool(state.runtime, state.context, {
            call_id = call.id,
            name = call.name,
            parent_span_id = state.step_span_id
                or state.last_provider_span_id
                or state.context.parent_span_id,
            step = state.agent_step,
            duration_ms = math.max(0, finished - started),
            ok = false,
            error_code = "invalid_arguments",
            arguments = arguments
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
        raise_coded("deadline_exceeded", "total_timeout exceeded")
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
    emit_tool(self.state.runtime, self.state.context, {
        call_id = pending.call.id,
        name = pending.tool.name,
        parent_span_id = self.state.step_span_id
            or self.state.last_provider_span_id
            or self.state.context.parent_span_id,
        step = self.state.agent_step,
        duration_ms = math.max(0, finished - pending.started),
        ok = ok,
        error_code = tool_error,
        arguments = pending.arguments,
        result = ok and result or nil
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
                raise_coded("invalid_structured_output",
                    "invalid_structured_output: " .. validation_error)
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
                    raise_coded("deadline_exceeded", "total_timeout exceeded")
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


-- Plain chat (no tools, hooks, or structured output) bypasses the tool
-- loop state, but it is still a provider call: wrap it so usage and
-- duration are observed exactly like a tool-loop call.
local function plain_chat_options(runtime, context, provider, options, operation)
    local copied = Cancellation.with_predicate(
        Contract.provider_call_options(provider, options))
    local host_on_retry = copied.on_retry
    copied.on_retry = function(attempt, delay_ms, last_error)
        local provider_name, model = Observability.provider_identity(
            provider, context.provider_name)
        runtime.observability:emit({
            type = "retry",
            operation = operation or "chat",
            trace_id = context.trace_id,
            parent_span_id = context.current_provider_span_id,
            aitheron_id = context.aitheron_id,
            provider = provider_name,
            model = model,
            duration_ms = delay_ms,
            outcome = "error",
            error_code = Observability.error_code(
                last_error, "provider_error"),
            attempt = attempt
        })
        if type(host_on_retry) == "function" then
            pcall(host_on_retry, attempt, delay_ms, last_error)
        end
    end
    return copied
end

local function complete_plain(runtime, messages, options, provider, context)
    context = trace_context(runtime, context)
    local effective_provider = provider or runtime.config.chat_provider
    local span_id = runtime.observability:new_span_id()
    context.current_provider_span_id = span_id
    local started = runtime.observability:now_ms()
    local ok, response_or_err = pcall(
        Chat.complete,
        chat_config(runtime, provider),
        messages,
        plain_chat_options(runtime, context, effective_provider, options, "chat"),
        true
    )
    local duration_ms = math.max(0, runtime.observability:now_ms() - started)
    context.current_provider_span_id = nil
    if not ok then
        local code = Observability.error_code(
            response_or_err, "provider_error")
        emit_provider(runtime, context, {
            operation = "chat",
            span_id = span_id,
            parent_span_id = context.parent_span_id,
            provider_instance = effective_provider,
            duration_ms = duration_ms,
            outcome = outcome_for_code(code),
            error_code = code,
            payload = provider_payload(runtime, messages)
        })
        error(response_or_err, 0)
    end
    local response = response_or_err
    emit_provider(runtime, context, {
        operation = "chat",
        span_id = span_id,
        parent_span_id = context.parent_span_id,
        provider_instance = effective_provider,
        model = response.model,
        duration_ms = duration_ms,
        outcome = "success",
        finish_reason = response.finish_reason,
        usage = response.usage,
        payload = provider_payload(runtime, messages, response)
    })
    return response
end

local ObservedStream = {}
ObservedStream.__index = ObservedStream

function ObservedStream:_emit(outcome, error_code, response)
    if self.emitted then
        return
    end
    self.emitted = true
    emit_provider(self.runtime, self.context, {
        operation = "chat_stream",
        span_id = self.span_id,
        parent_span_id = self.context.parent_span_id,
        provider_instance = self.provider,
        model = response and response.model or nil,
        duration_ms = math.max(
            0, self.runtime.observability:now_ms() - self.started_ms),
        outcome = outcome,
        error_code = error_code,
        finish_reason = response and response.finish_reason or nil,
        usage = response and response.usage or nil,
        payload = provider_payload(self.runtime, self.messages, response)
    })
end

function ObservedStream:next()
    if self.closed then
        return nil
    end
    local ok, event = pcall(function()
        return self.source:next()
    end)
    if not ok then
        local code = Observability.error_code(event, "provider_error")
        self:_emit(outcome_for_code(code), code)
        error(event, 0)
    end
    if event == nil then
        self:_emit("error", "stream_ended")
        return nil
    end
    if event.type == "completed" then
        self:_emit("success", nil, event.response)
    end
    return event
end

function ObservedStream:close()
    if self.closed then
        return
    end
    self.closed = true
    self:_emit("cancelled", "cancelled")
    self.source:close()
end

function ObservedStream:submit_tool_result(call_id, result)
    if type(self.source.submit_tool_result) ~= "function" then
        error("Chat stream does not have a pending host tool call", 2)
    end
    return self.source:submit_tool_result(call_id, result)
end

function ObservedStream:submit_tool_approval(call_id, decision)
    if type(self.source.submit_tool_approval) ~= "function" then
        error("Chat stream does not have a pending tool approval", 2)
    end
    return self.source:submit_tool_approval(call_id, decision)
end

function ObservedStream:tool_messages()
    if type(self.source.tool_messages) == "function" then
        return self.source:tool_messages()
    end
    return {}
end

local function open_plain_stream(runtime, messages, options, provider, context)
    context = trace_context(runtime, context)
    local effective_provider = provider or runtime.config.chat_provider
    local span_id = runtime.observability:new_span_id()
    context.current_provider_span_id = span_id
    local started = runtime.observability:now_ms()
    local ok, source_or_err = pcall(
        Chat.open_stream,
        chat_config(runtime, provider),
        messages,
        plain_chat_options(
            runtime, context, effective_provider, options, "chat_stream"),
        true
    )
    context.current_provider_span_id = nil
    if not ok then
        local code = Observability.error_code(
            source_or_err, "provider_error")
        emit_provider(runtime, context, {
            operation = "chat_stream",
            span_id = span_id,
            parent_span_id = context.parent_span_id,
            provider_instance = effective_provider,
            duration_ms = math.max(0, runtime.observability:now_ms() - started),
            outcome = outcome_for_code(code),
            error_code = code,
            payload = provider_payload(runtime, messages)
        })
        error(source_or_err, 0)
    end
    return setmetatable({
        runtime = runtime,
        context = context,
        provider = effective_provider,
        source = source_or_err,
        messages = messages,
        span_id = span_id,
        started_ms = started,
        emitted = false,
        closed = false
    }, ObservedStream)
end

function ToolLoop.complete_turn(
    runtime,
    messages,
    options,
    allowed_tool_names,
    provider,
    context
)
    context = trace_context(runtime, context)
    local state = start_state(
        runtime, messages, options, false, allowed_tool_names, provider,
        nil, context)
    if not state then
        return complete_plain(runtime, messages, options, provider, context),
            {}
    end
    return complete_with_state(state)
end

function ToolLoop.complete(
    runtime, messages, options, context, allowed_tool_names)
    local response = ToolLoop.complete_turn(
        runtime, messages, options, allowed_tool_names, nil, context)
    return response
end

local function open_provider_stream(state)
    local messages = provider_messages(state)
    state.stream_span_id = state.runtime.observability:new_span_id()
    state.current_provider_span_id = state.stream_span_id
    state.stream_started_ms = monotonic_ms(state.runtime)
    state.stream_messages = messages
    state.stream_emitted = false
    local ok, stream_or_err = pcall(
        Chat.open_stream,
        chat_config(state.runtime, state.provider),
        messages,
        provider_options(state)
    )
    if not ok then
        state.stream_emitted = true
        state.current_provider_span_id = nil
        local code = Observability.error_code(
            stream_or_err, "provider_error")
        emit_provider(state.runtime, state.context, {
            operation = "chat_stream",
            span_id = state.stream_span_id,
            parent_span_id = state.step_span_id
                or state.context.parent_span_id,
            step = state.agent_step,
            provider_instance = state.provider,
            duration_ms = math.max(
                0, monotonic_ms(state.runtime) - state.stream_started_ms),
            outcome = outcome_for_code(code),
            error_code = code,
            payload = provider_payload(state.runtime, messages)
        })
        error(stream_or_err, 0)
    end
    return stream_or_err
end

local function emit_stream_segment(state, outcome, error_code, response)
    if state.stream_emitted or not state.stream_span_id then
        return
    end
    state.stream_emitted = true
    state.current_provider_span_id = nil
    state.last_provider_span_id = state.stream_span_id
    emit_provider(state.runtime, state.context, {
        operation = "chat_stream",
        span_id = state.stream_span_id,
        parent_span_id = state.step_span_id
            or state.context.parent_span_id,
        step = state.agent_step,
        provider_instance = state.provider,
        model = response and response.model or nil,
        duration_ms = math.max(
            0, monotonic_ms(state.runtime) - (state.stream_started_ms or 0)),
        outcome = outcome,
        error_code = error_code,
        finish_reason = response and response.finish_reason or nil,
        usage = response and response.usage or nil,
        payload = provider_payload(
            state.runtime, state.stream_messages, response)
    })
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
    emit_stream_segment(self.state, "cancelled", "cancelled")
    provider_stream:close()
end

function ToolStream:close()
    if self.closed then
        return
    end
    self.closed = true
    if self.pending_host_call then
        local pending = self.pending_host_call
        self.pending_host_call = nil
        emit_tool(self.state.runtime, self.state.context, {
            call_id = pending.call.id,
            name = pending.tool.name,
            parent_span_id = self.state.step_span_id
                or self.state.last_provider_span_id
                or self.state.context.parent_span_id,
            step = self.state.agent_step,
            duration_ms = math.max(
                0, monotonic_ms(self.state.runtime) - pending.started),
            ok = false,
            error_code = "cancelled",
            arguments = pending.arguments
        })
    end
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

        local stream_ok, event = pcall(function()
            return self.provider_stream:next()
        end)
        if not stream_ok then
            local code = Observability.error_code(event, "provider_error")
            emit_stream_segment(
                self.state, outcome_for_code(code), code)
            error(event, 0)
        end
        if not event then
            emit_stream_segment(self.state, "error", "stream_ended")
            error("Chat provider stream ended before completion", 2)
        end
        if event.type == "delta" or event.type == "reasoning_delta" then
            if type(event.content) ~= "string" then
                emit_stream_segment(self.state, "error", "provider_error")
                error("Chat provider returned an invalid stream event", 2)
            end
            return event
        end

        if event.type ~= "completed" then
            emit_stream_segment(self.state, "error", "provider_error")
            error("Chat provider returned an invalid stream event", 2)
        end
        local valid_response, response = pcall(
            Contract.validate_response, event.response)
        if not valid_response then
            emit_stream_segment(self.state, "error", "provider_error")
            error(response, 0)
        end
        emit_stream_segment(self.state, "success", nil, response)
        close_provider_stream(self)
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
                raise_coded("invalid_structured_output",
                    "invalid_structured_output: " .. validation_error)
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
    provider,
    context
)
    context = trace_context(runtime, context)
    local state = start_state(
        runtime, messages, options, true, allowed_tool_names, provider,
        nil, context)
    if not state then
        return open_plain_stream(
            runtime, messages, options, provider, context)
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

--- Tool events recorded on this Runtime, oldest first, across every
--- turn and stream. Returns a copy of the bounded log so caller
--- mutation cannot corrupt later reads.
function ToolLoop.events(runtime)
    local log = runtime.tool_call_events
    if not log then
        return {}
    end
    local events = {}
    for index, event in ipairs(log) do
        events[index] = event
    end
    return events
end

-- First-class agent loop.
--
-- The plain chat tool loop above answers one chat turn and raises on
-- limit exhaustion. The agent loop is the bounded orchestration surface
-- for hosts that run a model through several tool steps: the Runtime
-- owns step, tool, token, and deadline budgets, approval gating,
-- per-tool retry budgets, and deterministic batch result ordering, and
-- every run ends in an explicit stop reason instead of an exception.
-- Programming errors (invalid options, an approval policy naming a tool
-- that is not allowed) still raise before the first provider call.
--
-- One step is one provider call. All tool calls in one assistant
-- message form one batch: approval is decided for the whole batch
-- before anything executes, host tools in the batch are dispatched
-- together so the host SDK can run them in parallel, Lua tools run
-- sequentially on the owner thread, and tool result messages are
-- appended in the original call order regardless of completion order.
-- A batch that does not fit the remaining tool budget, or that contains
-- a denied approval, executes nothing.

local AgentStream = {}
AgentStream.__index = AgentStream

local AGENT_OPTION_KEYS = {
    max_steps = true,
    max_tool_calls = true,
    max_total_tokens = true,
    max_duration_ms = true,
    approval = true,
    tool_retries = true,
    on_event = true
}

local DEFAULT_AGENT_MAX_STEPS = 8
local DEFAULT_APPROVAL_TIMEOUT_MS = 30000
local MAX_AGENT_LIMIT = 65536
local MAX_TOOL_RETRIES = 10

local function agent_option_error(message)
    error("invalid_agent_options: " .. message, 3)
end

local function require_allowed_agent_tool(
    runtime,
    allowed_tool_names,
    name,
    option
)
    local tool = runtime.tool_registry:find(name)
    if not tool
        or not tool.allowed
        or (allowed_tool_names and not allowed_tool_names[name]) then
        agent_option_error(
            option .. " names tool '" .. name
                .. "', which is not an allowed tool for this run"
        )
    end
end

-- Split agent-loop policy from chat options and validate it. Returns
-- the normalized policy and the remaining chat options, so agent keys
-- never reach the provider.
local function normalize_agent_options(runtime, options, allowed_tool_names)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end

    local chat_options = {}
    for key, value in pairs(options) do
        if not AGENT_OPTION_KEYS[key] then
            chat_options[key] = value
        end
    end

    local agent = {
        max_steps = DEFAULT_AGENT_MAX_STEPS,
        max_tool_calls = runtime.config.max_tool_steps,
        approval_tools = {},
        approval_timeout_ms = DEFAULT_APPROVAL_TIMEOUT_MS,
        tool_retries = {}
    }

    if options.max_steps ~= nil then
        if not Validation.is_positive_integer(options.max_steps)
            or options.max_steps > MAX_AGENT_LIMIT then
            agent_option_error(
                "max_steps must be a positive integer no greater than "
                    .. MAX_AGENT_LIMIT
            )
        end
        agent.max_steps = options.max_steps
    end
    if options.max_tool_calls ~= nil then
        if not Validation.is_non_negative_integer(options.max_tool_calls)
            or options.max_tool_calls > MAX_AGENT_LIMIT then
            agent_option_error(
                "max_tool_calls must be a non-negative integer no greater than "
                    .. MAX_AGENT_LIMIT
            )
        end
        agent.max_tool_calls = options.max_tool_calls
    end
    if options.max_total_tokens ~= nil then
        if not Validation.is_positive_integer(options.max_total_tokens)
            or options.max_total_tokens > 9007199254740991 then
            agent_option_error(
                "max_total_tokens must be a positive safe integer"
            )
        end
        agent.max_total_tokens = options.max_total_tokens
    end
    if options.max_duration_ms ~= nil then
        if not Validation.is_positive_integer(options.max_duration_ms)
            or options.max_duration_ms > 4294967295 then
            agent_option_error(
                "max_duration_ms must be a positive 32-bit integer"
            )
        end
        agent.max_duration_ms = options.max_duration_ms
    end
    if options.on_event ~= nil then
        if type(options.on_event) ~= "function" then
            agent_option_error("on_event must be a function")
        end
        agent.on_event = options.on_event
    end

    if options.approval ~= nil then
        local approval = options.approval
        if type(approval) ~= "table" then
            agent_option_error("approval must be a table")
        end
        for key in pairs(approval) do
            if key ~= "tools" and key ~= "timeout_ms" and key ~= "handler" then
                agent_option_error(
                    "approval contains an unsupported option: "
                        .. tostring(key)
                )
            end
        end
        if approval.tools ~= nil then
            local is_dense, count = Validation.is_dense_array(approval.tools)
            if not is_dense then
                agent_option_error("approval.tools must be an array of tool names")
            end
            for index = 1, count do
                local name = approval.tools[index]
                if not Validation.is_non_empty_string(name) then
                    agent_option_error(
                        "approval.tools must contain only non-empty strings"
                    )
                end
                if agent.approval_tools[name] then
                    agent_option_error(
                        "approval.tools contains duplicate name '" .. name .. "'"
                    )
                end
                require_allowed_agent_tool(
                    runtime, allowed_tool_names, name, "approval.tools"
                )
                agent.approval_tools[name] = true
            end
        end
        if approval.timeout_ms ~= nil then
            if not Validation.is_positive_integer(approval.timeout_ms)
                or approval.timeout_ms > 4294967295 then
                agent_option_error(
                    "approval.timeout_ms must be a positive 32-bit integer"
                )
            end
            agent.approval_timeout_ms = approval.timeout_ms
        end
        if approval.handler ~= nil then
            if type(approval.handler) ~= "function" then
                agent_option_error("approval.handler must be a function")
            end
            agent.approval_handler = approval.handler
        end
    end

    if options.tool_retries ~= nil then
        if type(options.tool_retries) ~= "table" then
            agent_option_error(
                "tool_retries must be a table mapping tool names to retry counts"
            )
        end
        for name, retries in pairs(options.tool_retries) do
            if not Validation.is_non_empty_string(name) then
                agent_option_error("tool_retries keys must be tool names")
            end
            if not Validation.is_non_negative_integer(retries)
                or retries > MAX_TOOL_RETRIES then
                agent_option_error(
                    "tool_retries." .. name
                        .. " must be a non-negative integer no greater than "
                        .. MAX_TOOL_RETRIES
                )
            end
            require_allowed_agent_tool(
                runtime, allowed_tool_names, name, "tool_retries"
            )
            agent.tool_retries[name] = retries
        end
    end

    return agent, chat_options
end

local function classify_agent_error(err)
    if Errors.is(err) then
        return err.kind or "provider_error",
            err.message or tostring(err)
    end
    local message = tostring(err)
    -- Lua prefixes raised errors with a source location; the structured
    -- result carries the message itself.
    message = message:match("^.-:%d+: (.*)$") or message
    if message == "total_timeout exceeded" then
        return "deadline_exceeded", message
    end
    local code = message:match("^([%w_]+):")
    return code or "provider_error", message
end

function AgentStream:_queue(event)
    self.queue[#self.queue + 1] = event
end

function AgentStream:_end_step(outcome, error_code, tool_calls, finish_reason)
    if not self.step_span_id or self.step_emitted then
        return
    end
    self.step_emitted = true
    local runtime = self.state.runtime
    runtime.observability:emit({
        type = "agent_step",
        operation = "step",
        trace_id = self.state.context.trace_id,
        span_id = self.step_span_id,
        parent_span_id = self.run_span_id,
        aitheron_id = self.state.context.aitheron_id,
        step = self.steps,
        provider = "runtime",
        duration_ms = math.max(
            0, monotonic_ms(runtime) - (self.step_started_ms or 0)),
        outcome = outcome,
        error_code = error_code,
        finish_reason = finish_reason,
        tool_calls = tool_calls,
        usage = self.step_usage and copy_value(self.step_usage) or nil
    })
    self.state.step_span_id = nil
    self.state.agent_step = nil
end

function AgentStream:_emit_run(stop_reason, error_code)
    if self.run_emitted or self.suppress_run_event then
        return
    end
    self.run_emitted = true
    local runtime = self.state.runtime
    runtime.observability:emit({
        type = "agent_run",
        operation = "run",
        trace_id = self.state.context.trace_id,
        span_id = self.run_span_id,
        parent_span_id = self.state.context.parent_span_id,
        aitheron_id = self.state.context.aitheron_id,
        provider = "runtime",
        duration_ms = math.max(
            0, monotonic_ms(runtime) - (self.run_started_ms or 0)),
        outcome = stop_reason == "completed" and "success"
            or outcome_for_code(error_code or stop_reason),
        error_code = error_code,
        stop_reason = stop_reason,
        steps = self.steps,
        tool_calls = self.tool_executions,
        usage = self.usage and copy_value(self.usage) or nil
    })
end

function AgentStream:_finish(stop_reason, error_value, response)
    if self.completed then
        return
    end
    self.completed = true
    self.phase = "done"
    self.pending_approvals = nil
    self.pending_host = nil
    local result = {
        stop_reason = stop_reason,
        steps = self.steps,
        tool_calls = self.tool_executions,
        tool_messages = copy_messages(self.state.tool_messages),
        messages = copy_messages(self.state.working),
        usage = self.usage and copy_value(self.usage) or nil,
        -- The final response is handed to the caller as-is, matching
        -- chat; last_response shares it when the run completed on that
        -- response instead of copying the same table again.
        last_response = self.last_response == response
            and response
            or (self.last_response and copy_value(self.last_response) or nil),
        response = response,
        error = error_value
    }
    self.result = result
    self:_end_step(
        stop_reason == "completed" and "success"
            or outcome_for_code(
                error_value and error_value.code or stop_reason),
        error_value and error_value.code or nil,
        self.batch and #self.batch or 0,
        self.last_response and self.last_response.finish_reason or nil
    )
    self:_emit_run(
        stop_reason, error_value and error_value.code or nil)
    if stop_reason == "completed" then
        self:_queue({
            type = "completed",
            step = self.steps,
            response = response,
            result = result
        })
    else
        self:_queue({
            type = "stopped",
            step = self.steps,
            result = result
        })
    end
end

function AgentStream:_finish_error(err)
    local code, message = classify_agent_error(err)
    if code == "cancelled" then
        self:_finish("cancelled", {
            code = code,
            message = message
        })
    elseif code == "deadline_exceeded" then
        self:_finish("deadline_exceeded", {
            code = code,
            message = "Agent run exceeded its deadline"
        })
    else
        self:_finish("provider_error", { code = code, message = message })
    end
end

function AgentStream:tool_messages()
    return copy_messages(self.state.tool_messages)
end

function AgentStream:close()
    if self.closed then
        return
    end
    self.closed = true
    if not self.completed then
        if self.pending_host then
            for _, entry in pairs(self.pending_host) do
                emit_tool(self.state.runtime, self.state.context, {
                    call_id = entry.call.id,
                    name = entry.tool.name,
                    parent_span_id = self.step_span_id,
                    step = self.steps,
                    duration_ms = math.max(0, monotonic_ms(
                        self.state.runtime) - (entry.started_ms or 0)),
                    ok = false,
                    error_code = "cancelled",
                    attempt = entry.attempt,
                    arguments = entry.arguments
                })
            end
        end
        self:_end_step("cancelled", "cancelled", 0, nil)
        self:_emit_run("cancelled", "cancelled")
    end
    self.pending_approvals = nil
    self.pending_host = nil
    if self.provider_stream then
        local provider_stream = self.provider_stream
        self.provider_stream = nil
        pcall(function()
            provider_stream:close()
        end)
    end
end

local function agent_entry_outcome(entry, ok, content, error_code, retryable)
    entry.ok = ok
    entry.content = content
    entry.error_code = error_code
    entry.retryable = retryable == true
end

function AgentStream:_build_batch(calls)
    local state = self.state
    local entries = {}
    for index, call in ipairs(calls) do
        local entry = {
            call = call,
            index = index,
            attempt = 1,
            tool = state.runtime.tool_registry:find(call.name)
        }
        entries[index] = entry
        if not tool_permitted(state, entry.tool) then
            agent_entry_outcome(entry, false, "tool_not_available",
                "tool_not_available", false)
        else
            local hook_ok, arguments = pcall(
                Hooks.before_tool, state.runtime, call.arguments, entry.tool.name
            )
            if not hook_ok then
                return nil, arguments
            end
            if type(arguments) ~= "table" then
                return nil, "hook_failed: before_tool"
            end
            entry.arguments = arguments
            if not Schema.matches(arguments, entry.tool.input_schema) then
                agent_entry_outcome(entry, false, "invalid_arguments",
                    "invalid_arguments", false)
            end
        end
        entry.executable = entry.ok == nil
    end
    return entries
end

function AgentStream:_cancelled_failure()
    if Cancellation.is_cancelled(self.state.provider_options) then
        return Cancellation.error(
            self.state.provider.provider_name
                or self.state.provider.model or "chat")
    end
    return nil
end

-- Begin one step and queue step_started without calling the provider.
-- next() returns the queued event before the provider phase runs, so
-- consumers observe the step start before the provider call it names,
-- not after the response already came back.
function AgentStream:_begin_step()
    local state = self.state
    local agent = state.agent
    local cancelled = self:_cancelled_failure()
    if cancelled then
        self:_finish_error(cancelled)
        return
    end
    if self.steps >= agent.max_steps then
        self:_finish("max_steps", {
            code = "max_steps_exceeded",
            message = "Agent run reached max_steps = " .. agent.max_steps
        })
        return
    end
    if monotonic_ms(state.runtime) >= state.deadline_ms then
        self:_finish("deadline_exceeded", {
            code = "deadline_exceeded",
            message = "Agent run exceeded its deadline"
        })
        return
    end

    self.steps = self.steps + 1
    self.step_span_id = state.runtime.observability:new_span_id()
    self.step_started_ms = monotonic_ms(state.runtime)
    self.step_emitted = false
    self.step_usage = nil
    state.step_span_id = self.step_span_id
    state.agent_step = self.steps
    self:_queue({ type = "step_started", step = self.steps })
    self.phase = "provider"
end

-- Provider step over the streaming transport, for hosts whose event
-- loop must not block on a synchronous provider call (the standalone
-- HTTP service). Semantics match request_chat: one provider call, the
-- same deadline and cancellation boundaries, and the completed
-- response drives tools or structured-output repair. Deltas are
-- queued as agent events; reasoning deltas are dropped here because
-- they are not user-visible text.
local function request_chat_stream(agent_stream, state)
    local stream = open_provider_stream(state)
    agent_stream.provider_stream = stream
    local function close_stream()
        if agent_stream.provider_stream == stream then
            agent_stream.provider_stream = nil
        end
        pcall(function()
            stream:close()
        end)
    end
    while true do
        local stream_ok, event = pcall(function()
            return stream:next()
        end)
        if not stream_ok then
            local code = Observability.error_code(event, "provider_error")
            emit_stream_segment(state, outcome_for_code(code), code)
            close_stream()
            error(event, 0)
        end
        if not event then
            emit_stream_segment(state, "error", "stream_ended")
            close_stream()
            error("Chat provider stream ended before completion", 2)
        end
        if event.type == "delta" then
            if type(event.content) ~= "string" then
                emit_stream_segment(state, "error", "provider_error")
                close_stream()
                error("Chat provider returned an invalid stream event", 2)
            end
            agent_stream:_queue({
                type = "delta",
                step = agent_stream.steps,
                content = event.content
            })
        elseif event.type == "reasoning_delta" then
            -- Not user-visible; see the header comment.
        elseif event.type == "completed" then
            local valid_response, response = pcall(
                Contract.validate_response, event.response)
            if not valid_response then
                emit_stream_segment(state, "error", "provider_error")
                close_stream()
                error(response, 0)
            end
            emit_stream_segment(state, "success", nil, response)
            close_stream()
            observe_provider_response(state, response)
            remaining_seconds(state)
            return response
        else
            emit_stream_segment(state, "error", "provider_error")
            close_stream()
            error("Chat provider returned an invalid stream event", 2)
        end
    end
end

function AgentStream:_provider_step()
    local state = self.state
    local agent = state.agent
    local cancelled = self:_cancelled_failure()
    if cancelled then
        self:_finish_error(cancelled)
        return
    end
    if monotonic_ms(state.runtime) >= state.deadline_ms then
        self:_finish("deadline_exceeded", {
            code = "deadline_exceeded",
            message = "Agent run exceeded its deadline"
        })
        return
    end
    local ok, response
    if state.streaming_provider then
        ok, response = pcall(request_chat_stream, self, state)
    else
        ok, response = pcall(request_chat, state)
    end
    if not ok then
        self:_finish_error(response)
        return
    end
    self.last_response = response
    self.step_usage = response.usage

    if response.usage then
        self.usage = self.usage or {
            prompt_tokens = 0,
            completion_tokens = 0,
            total_tokens = 0
        }
        for _, field in ipairs({
            "prompt_tokens", "completion_tokens", "total_tokens"
        }) do
            if response.usage[field] then
                self.usage[field] = self.usage[field] + response.usage[field]
            end
        end
    end
    if agent.max_total_tokens then
        local step_total
        if response.usage then
            step_total = response.usage.total_tokens
            if step_total == nil
                and response.usage.prompt_tokens
                and response.usage.completion_tokens then
                step_total = response.usage.prompt_tokens
                    + response.usage.completion_tokens
            end
        end
        if step_total == nil then
            self:_finish("provider_error", {
                code = "usage_unavailable",
                message = "Provider did not report token usage, which "
                    .. "max_total_tokens requires"
            })
            return
        end
        self.usage_total = self.usage_total + step_total
        if self.usage_total > agent.max_total_tokens then
            self:_finish("token_budget_exhausted", {
                code = "token_budget_exhausted",
                message = "Agent run used " .. self.usage_total
                    .. " tokens, exceeding max_total_tokens = "
                    .. agent.max_total_tokens
            })
            return
        end
    end
    if monotonic_ms(state.runtime) >= state.deadline_ms then
        self:_finish("deadline_exceeded", {
            code = "deadline_exceeded",
            message = "Agent run exceeded its deadline"
        })
        return
    end

    if not response_has_tool_calls(response) then
        local valid, validation_error =
            parse_structured_response(state, response)
        if valid then
            self:_end_step(
                "success", nil, 0, response.finish_reason)
            self:_queue({
                type = "step_completed",
                step = self.steps,
                tool_calls = 0,
                finish_reason = response.finish_reason
            })
            self:_finish("completed", nil, response)
            return
        end
        if state.repairs >= state.max_repairs then
            self:_finish("provider_error", {
                code = "invalid_structured_output",
                message = "invalid_structured_output: " .. validation_error
            })
            return
        end
        state.repairs = state.repairs + 1
        append_repair_message(state, validation_error)
        self:_end_step("success", nil, 0, response.finish_reason)
        self:_queue({
            type = "step_completed",
            step = self.steps,
            tool_calls = 0,
            finish_reason = response.finish_reason
        })
        self.phase = "step"
        return
    end

    if type(response.message.tool_calls) ~= "table"
        or #response.message.tool_calls == 0 then
        self:_finish("provider_error", {
            code = "provider_error",
            message = "Chat provider returned tool_calls without any calls"
        })
        return
    end

    local calls = prepare_calls(state, response)
    local entries, build_error = self:_build_batch(calls)
    if not entries then
        self:_finish_error(build_error)
        return
    end
    self.batch = entries

    if self.tool_executions + #entries > agent.max_tool_calls then
        self:_finish("tool_budget_exhausted", {
            code = "tool_budget_exhausted",
            message = "Agent run tool budget of " .. agent.max_tool_calls
                .. " cannot cover a batch of " .. #entries .. " tool call(s)"
        })
        return
    end

    local approvals = {}
    for _, entry in ipairs(entries) do
        if entry.executable and agent.approval_tools[entry.call.name] then
            approvals[#approvals + 1] = entry
        end
    end
    if #approvals > 0 then
        local now = monotonic_ms(state.runtime)
        local remaining_ms = state.deadline_ms - now
        local timeout_ms = math.max(
            1,
            math.min(agent.approval_timeout_ms, remaining_ms)
        )
        self.pending_approvals = {}
        local requested = {}
        for _, entry in ipairs(approvals) do
            entry.approval_deadline_ms = now + timeout_ms
            entry.approval_decision = nil
            self.pending_approvals[entry.call.id] = entry
            requested[#requested + 1] = {
                id = entry.call.id,
                name = entry.call.name,
                arguments = copy_value(entry.arguments),
                timeout_ms = math.floor(timeout_ms)
            }
        end
        self.phase = "approval"
        self:_queue({
            type = "approval_requested",
            step = self.steps,
            approvals = requested
        })
        return
    end

    self.round = entries
    self.phase = "execute"
end

function AgentStream:submit_tool_approval(call_id, decision)
    if self.closed or self.completed then
        error("Agent stream is not active", 2)
    end
    local pending = self.pending_approvals
    if not pending then
        error("No tool approval is pending for this agent stream", 2)
    end
    local entry = pending[call_id]
    if not entry then
        error(
            "tool_approval_call_id_mismatch: decision does not match "
                .. "a pending approval",
            2
        )
    end
    local cancelled = self:_cancelled_failure()
    if cancelled then
        self.pending_approvals = nil
        self:_finish_error(cancelled)
        return true
    end
    local approved
    local reason
    local code
    if type(decision) == "boolean" then
        approved = decision
    elseif type(decision) == "table" and type(decision.approved) == "boolean" then
        for key in pairs(decision) do
            if key ~= "approved" and key ~= "reason" and key ~= "code" then
                error(
                    "invalid_tool_approval: unsupported field '"
                        .. tostring(key) .. "'",
                    2
                )
            end
        end
        if decision.reason ~= nil and type(decision.reason) ~= "string" then
            error("invalid_tool_approval: reason must be a string", 2)
        end
        if decision.code ~= nil
            and not Validation.is_non_empty_string(decision.code) then
            error("invalid_tool_approval: code must be a non-empty string", 2)
        end
        approved = decision.approved
        reason = decision.reason
        code = decision.code
    else
        error(
            "invalid_tool_approval: expected a boolean or an object "
                .. "with boolean approved",
            2
        )
    end

    if monotonic_ms(self.state.runtime) >= entry.approval_deadline_ms then
        -- A decision that arrives after the approval deadline is a
        -- denial, matching the host tool deadline rule: the tool never
        -- runs on a late approval.
        approved = false
        code = "approval_timeout"
        reason = "Approval for tool " .. entry.call.name .. " timed out"
    end
    entry.approval_decision = {
        approved = approved,
        reason = reason,
        code = code
    }
    pending[call_id] = nil
    if next(pending) ~= nil then
        return true
    end
    self.pending_approvals = nil

    for _, batch_entry in ipairs(self.batch) do
        local entry_decision = batch_entry.approval_decision
        if entry_decision and not entry_decision.approved then
            self:_finish("approval_denied", {
                code = entry_decision.code or "approval_denied",
                message = entry_decision.reason
                    or ("Approval denied for tool " .. batch_entry.call.name),
                tool = batch_entry.call.name,
                call_id = batch_entry.call.id
            })
            return true
        end
    end
    self.round = self.batch
    self.phase = "execute"
    return true
end

local function agent_host_outcome(state, entry, envelope)
    local ok, value = validate_host_tool_result(envelope)
    if ok then
        local encoded_ok, encoded = pcall(encode_result, value)
        if not encoded_ok then
            error("invalid_host_tool_result: result is not JSON serializable", 3)
        end
        return true,
            truncate_result(encoded, state.runtime.config.max_tool_result_bytes),
            nil,
            false
    end
    local encoded_ok, encoded = pcall(JSON.encode, {
        error = { code = value.code, message = value.message }
    })
    if not encoded_ok then
        error("invalid_host_tool_result: error is not JSON serializable", 3)
    end
    return false,
        truncate_result(encoded, state.runtime.config.max_tool_result_bytes),
        value.code,
        value.code ~= "tool_not_available"
end

function AgentStream:submit_tool_result(call_id, envelope)
    if self.closed or self.completed then
        error("Agent stream is not active", 2)
    end
    local pending = self.pending_host
    if not pending then
        error("No host tool result is pending for this agent stream", 2)
    end
    local entry = pending[call_id]
    if not entry then
        error(
            "host_tool_call_id_mismatch: result does not match "
                .. "a pending call",
            2
        )
    end
    local cancelled = self:_cancelled_failure()
    if cancelled then
        self.pending_host = nil
        self:_finish_error(cancelled)
        return true
    end
    local now = monotonic_ms(self.state.runtime)
    if now >= entry.deadline_ms then
        envelope = {
            ok = false,
            error = {
                code = "tool_timeout",
                message = "Host tool " .. entry.tool.name
                    .. " exceeded its timeout"
            }
        }
    end
    local ok, content, error_code, retryable =
        agent_host_outcome(self.state, entry, envelope)
    entry.duration_ms = math.max(0, now - entry.started_ms)
    agent_entry_outcome(entry, ok, content, error_code, retryable)
    Hooks.after(self.state.runtime, "after_tool", {
        name = entry.tool.name,
        arguments = entry.arguments,
        result = ok and content or nil,
        error = error_code,
        ok = ok
    })
    pending[call_id] = nil
    if next(pending) == nil then
        self.pending_host = nil
        self.phase = "execute_lua"
    end
    return true
end

function AgentStream:_run_lua_entry(entry)
    local state = self.state
    local started = monotonic_ms(state.runtime)
    entry.started_ms = started
    if started >= state.deadline_ms then
        entry.duration_ms = 0
        agent_entry_outcome(entry, false, "deadline_exceeded",
            "deadline_exceeded", false)
        return
    end
    local invoke_ok, ok, value = pcall(
        invoke_handler, state, entry.tool, entry.arguments
    )
    entry.duration_ms = math.max(0, monotonic_ms(state.runtime) - started)
    if not invoke_ok and Errors.is(ok, "cancelled") then
        agent_entry_outcome(entry, false, "cancelled", "cancelled", false)
        Hooks.after(state.runtime, "after_tool", {
            name = entry.tool.name,
            arguments = entry.arguments,
            result = nil,
            error = "cancelled",
            ok = false
        })
        self.cancelled_failure = ok
        return
    end
    local result
    local tool_error
    if not invoke_ok then
        if tostring(ok):find("total_timeout exceeded", 1, true) then
            agent_entry_outcome(entry, false, "deadline_exceeded",
                "deadline_exceeded", false)
            Hooks.after(state.runtime, "after_tool", {
                name = entry.tool.name,
                arguments = entry.arguments,
                result = nil,
                error = "deadline_exceeded",
                ok = false
            })
            return
        end
        tool_error = "tool_failed"
    elseif not ok then
        tool_error = "tool_failed"
    else
        local encoded_ok, encoded = pcall(encode_result, value)
        if not encoded_ok then
            tool_error = "tool_failed"
        else
            result = truncate_result(
                encoded,
                state.runtime.config.max_tool_result_bytes
            )
        end
    end
    Hooks.after(state.runtime, "after_tool", {
        name = entry.tool.name,
        arguments = entry.arguments,
        result = result,
        error = tool_error,
        ok = tool_error == nil
    })
    if tool_error then
        agent_entry_outcome(entry, false, tool_error, tool_error, true)
    else
        agent_entry_outcome(entry, true, result, nil, false)
    end
end

function AgentStream:_execute_round()
    local state = self.state
    local cancelled = self:_cancelled_failure()
    if cancelled then
        self:_finish_error(cancelled)
        return
    end
    if monotonic_ms(state.runtime) >= state.deadline_ms then
        self:_finish("deadline_exceeded", {
            code = "deadline_exceeded",
            message = "Agent run exceeded its deadline"
        })
        return
    end
    self.tool_executions = self.tool_executions + #self.round
    for _, entry in ipairs(self.round) do
        if entry.executable then
            entry.ok = nil
            entry.content = nil
            entry.error_code = nil
            entry.retryable = false
        end
        entry.duration_ms = 0
        record_event(state, {
            type = "tool_call_started",
            id = entry.call.id,
            name = entry.call.name
        })
        self:_queue({
            type = "tool_call_started",
            step = self.steps,
            id = entry.call.id,
            name = entry.call.name,
            attempt = entry.attempt
        })
    end

    local host_entries = {}
    for _, entry in ipairs(self.round) do
        if entry.executable and entry.tool.host then
            host_entries[#host_entries + 1] = entry
        end
    end
    if #host_entries > 0 then
        local now = monotonic_ms(state.runtime)
        local remaining_ms = state.deadline_ms - now
        self.pending_host = {}
        local calls = {}
        for _, entry in ipairs(host_entries) do
            local timeout_ms = math.min(entry.tool.timeout, remaining_ms)
            entry.started_ms = now
            entry.deadline_ms = now + timeout_ms
            self.pending_host[entry.call.id] = entry
            calls[#calls + 1] = {
                id = entry.call.id,
                name = entry.call.name,
                arguments = copy_value(entry.arguments),
                timeout_ms = math.max(1, math.floor(timeout_ms)),
                attempt = entry.attempt
            }
        end
        self.phase = "host"
        self:_queue({
            type = "tool_calls_requested",
            step = self.steps,
            calls = calls
        })
        return
    end
    self.phase = "execute_lua"
end

function AgentStream:_execute_lua_round()
    for _, entry in ipairs(self.round) do
        if self.cancelled_failure then
            break
        end
        if entry.executable and entry.ok == nil and not entry.tool.host then
            self:_run_lua_entry(entry)
        end
    end
    if self.cancelled_failure then
        for _, entry in ipairs(self.round) do
            if entry.executable and entry.ok == nil then
                agent_entry_outcome(
                    entry, false, "cancelled", "cancelled", false)
            end
        end
    end
    for _, entry in ipairs(self.round) do
        record_event(self.state, {
            type = "tool_call_finished",
            id = entry.call.id,
            name = entry.call.name,
            ok = entry.ok,
            duration_ms = entry.duration_ms or 0
        })
        self:_queue({
            type = "tool_call_finished",
            step = self.steps,
            id = entry.call.id,
            name = entry.call.name,
            attempt = entry.attempt,
            ok = entry.ok,
            duration_ms = entry.duration_ms or 0,
            error_code = entry.error_code
        })
        emit_tool(self.state.runtime, self.state.context, {
            call_id = entry.call.id,
            name = entry.call.name,
            parent_span_id = self.step_span_id,
            step = self.steps,
            duration_ms = entry.duration_ms or 0,
            ok = entry.ok == true,
            error_code = entry.error_code,
            attempt = entry.attempt,
            arguments = entry.arguments or entry.call.arguments,
            result = entry.ok and entry.content or nil
        })
    end
    if self.cancelled_failure then
        local failure = self.cancelled_failure
        self.cancelled_failure = nil
        self:_finish_error(failure)
        return
    end
    self.phase = "after_round"
end

function AgentStream:_after_round()
    local cancelled = self:_cancelled_failure()
    if cancelled then
        self:_finish_error(cancelled)
        return
    end
    local agent = self.state.agent
    local retries = {}
    for _, entry in ipairs(self.batch) do
        local allowed_retries = agent.tool_retries[entry.call.name] or 0
        if entry.ok == false
            and entry.retryable
            and entry.attempt <= allowed_retries then
            retries[#retries + 1] = entry
        end
    end
    if #retries > 0 then
        if self.tool_executions + #retries > agent.max_tool_calls then
            self:_finish("tool_budget_exhausted", {
                code = "tool_budget_exhausted",
                message = "Agent run tool budget of " .. agent.max_tool_calls
                    .. " cannot cover " .. #retries .. " tool retry(ies)"
            })
            return
        end
        for _, entry in ipairs(retries) do
            entry.attempt = entry.attempt + 1
        end
        self.round = retries
        self.phase = "execute"
        return
    end

    for _, entry in ipairs(self.batch) do
        append_tool_message(self.state, {
            role = "tool",
            content = entry.content,
            tool_call_id = entry.call.id
        })
    end
    self:_end_step(
        "success", nil, #self.batch,
        self.last_response and self.last_response.finish_reason or nil)
    self:_queue({
        type = "step_completed",
        step = self.steps,
        tool_calls = #self.batch,
        finish_reason = self.last_response
            and self.last_response.finish_reason or nil
    })
    self.batch = nil
    self.round = nil
    if monotonic_ms(self.state.runtime) >= self.state.deadline_ms then
        self:_finish("deadline_exceeded", {
            code = "deadline_exceeded",
            message = "Agent run exceeded its deadline"
        })
        return
    end
    self.phase = "step"
end

function AgentStream:next()
    if self.closed then
        return nil
    end
    while self.queue_head > #self.queue and not self.completed do
        if self.phase == "step" then
            self:_begin_step()
        elseif self.phase == "provider" then
            self:_provider_step()
        elseif self.phase == "execute" then
            self:_execute_round()
        elseif self.phase == "execute_lua" then
            self:_execute_lua_round()
        elseif self.phase == "after_round" then
            self:_after_round()
        elseif self.phase == "approval" then
            error(
                "tool_approval_required: submit every pending approval "
                    .. "decision before reading again",
                2
            )
        elseif self.phase == "host" then
            error(
                "host_tool_result_required: submit every pending tool "
                    .. "result before reading again",
                2
            )
        else
            break
        end
    end
    if self.queue_head > #self.queue then
        return nil
    end
    local event = self.queue[self.queue_head]
    self.queue[self.queue_head] = nil
    self.queue_head = self.queue_head + 1
    if self.queue_head > #self.queue then
        self.queue = {}
        self.queue_head = 1
    end
    return event
end

local function open_agent_stream(
    runtime,
    messages,
    options,
    allowed_tool_names,
    provider,
    context
)
    context = trace_context(runtime, context)
    local agent, chat_options =
        normalize_agent_options(runtime, options, allowed_tool_names)
    local state = start_state(
        runtime, messages, chat_options, false, allowed_tool_names,
        provider, agent, context
    )
    return setmetatable({
        state = state,
        queue = {},
        queue_head = 1,
        phase = "step",
        steps = 0,
        tool_executions = 0,
        usage_total = 0,
        run_span_id = runtime.observability:new_span_id(),
        run_started_ms = monotonic_ms(runtime),
        completed = false,
        closed = false
    }, AgentStream), agent
end

--- Open an agent run as a pull-based stream of step events. Host tool
--- batches arrive as one tool_calls_requested event and approval
--- batches as one approval_requested event; submit every result or
--- decision before reading again. The terminal event is completed
--- (with response and result) or stopped (with result).
function ToolLoop.open_agent_stream(
    runtime,
    messages,
    options,
    allowed_tool_names,
    provider,
    context
)
    local stream, agent = open_agent_stream(
        runtime, messages, options, allowed_tool_names, provider, context
    )
    if agent.approval_handler then
        stream.suppress_run_event = true
        stream:close()
        error(
            "invalid_agent_options: approval.handler is only supported "
                .. "by run_agent; submit decisions to the agent stream",
            2
        )
    end
    if agent.on_event then
        stream.suppress_run_event = true
        stream:close()
        error(
            "invalid_agent_options: on_event is only supported by "
                .. "run_agent; consume the agent stream events",
            2
        )
    end
    return stream
end

-- on_event is an observer, matching observability listeners: a
-- throwing observer never fails the run or destroys a terminal result
-- that already exists.
local function notify_agent_event(agent, event)
    if agent.on_event then
        pcall(agent.on_event, copy_value(event))
    end
end

local APPROVAL_HANDLER_TIMEOUT = {}

-- Call the synchronous approval handler under the approval deadline.
-- The handler runs in a coroutine with the same instruction hook model
-- as Lua tool handlers, so a handler that busy-waits past the deadline
-- is interrupted and denied instead of holding the run past its wall
-- bound. A handler blocked inside a C call cannot be preempted and
-- stops at the next Lua instruction, matching tool handlers.
-- Returns the handler decision, or nil plus a denial table.
local function call_approval_handler(state, handler, request, deadline_ms)
    local runtime = state.runtime
    if monotonic_ms(runtime) >= deadline_ms then
        return nil, {
            approved = false,
            code = "approval_timeout",
            reason = "Approval for tool " .. request.name .. " timed out"
        }
    end
    if type(debug) ~= "table" or type(debug.sethook) ~= "function" then
        error("Approval handlers require debug.sethook for deadlines", 3)
    end
    local timed_out = false
    local cancelled = false
    local thread = coroutine.create(function()
        return handler(request)
    end)
    local hook = function()
        if Cancellation.is_cancelled(state.provider_options) then
            cancelled = true
            error(Cancellation.error(request.name), 0)
        end
        if monotonic_ms(runtime) >= deadline_ms then
            timed_out = true
            error(APPROVAL_HANDLER_TIMEOUT, 0)
        end
    end
    debug.sethook(thread, hook, "", HOOK_INTERVAL)
    local ok, decision = coroutine.resume(thread)
    debug.sethook(thread)
    if cancelled then
        -- submit_tool_approval observes the cancellation and finishes
        -- the run as cancelled; the denial itself never executes.
        return nil, {
            approved = false,
            code = "cancelled",
            reason = "Approval for tool " .. request.name
                .. " was cancelled"
        }
    end
    if timed_out or decision == APPROVAL_HANDLER_TIMEOUT then
        return nil, {
            approved = false,
            code = "approval_timeout",
            reason = "Approval for tool " .. request.name .. " timed out"
        }
    end
    if not ok then
        return nil, {
            approved = false,
            code = "approval_handler_error",
            reason = "Approval handler failed for tool "
                .. request.name .. ": " .. tostring(decision)
        }
    end
    if coroutine.status(thread) ~= "dead" then
        return nil, {
            approved = false,
            code = "approval_handler_error",
            reason = "Approval handler for tool " .. request.name
                .. " yielded instead of returning a decision"
        }
    end
    return decision
end

--- Run an agent loop to its stop reason with Lua tools. Host tools
--- require the stream form, matching chat: the host SDK drives
--- open_agent_stream and dispatches handlers itself.
function ToolLoop.run_agent(
    runtime,
    messages,
    options,
    allowed_tool_names,
    provider,
    context
)
    local stream, agent = open_agent_stream(
        runtime, messages, options, allowed_tool_names, provider, context
    )
    if next(agent.approval_tools) ~= nil and not agent.approval_handler then
        stream.suppress_run_event = true
        stream:close()
        error(
            "invalid_agent_options: approval.tools requires "
                .. "approval.handler in run_agent",
            2
        )
    end
    local ok, result = pcall(function()
        while true do
            local event = stream:next()
            if event == nil then
                error("Agent stream ended before completion", 2)
            end
            if event.type == "approval_requested" then
                notify_agent_event(agent, event)
                -- One deadline covers the whole batch: each handler
                -- gets only the wall time left in it, so sequential
                -- handlers cannot stretch the batch past its timeout.
                local batch_deadline_ms = monotonic_ms(runtime)
                    + event.approvals[1].timeout_ms
                for _, approval in ipairs(event.approvals) do
                    local decision, denial = call_approval_handler(
                        stream.state,
                        agent.approval_handler,
                        {
                            id = approval.id,
                            name = approval.name,
                            arguments = copy_value(approval.arguments),
                            step = event.step,
                            timeout_ms = approval.timeout_ms
                        },
                        batch_deadline_ms
                    )
                    stream:submit_tool_approval(
                        approval.id, denial or decision)
                end
            elseif event.type == "tool_calls_requested" then
                error(
                    "host_tool_requires_stream: use open_agent_stream "
                        .. "and submit_tool_result",
                    2
                )
            else
                notify_agent_event(agent, event)
                if event.type == "completed" or event.type == "stopped" then
                    return event.result
                end
            end
        end
    end)
    stream:close()
    if not ok then
        error(result, 0)
    end
    return result
end


return ToolLoop
