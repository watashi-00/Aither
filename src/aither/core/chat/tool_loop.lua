local Contract = require("aither.core.chat.contract")
local Chat = require("aither.core.chat")
local Hooks = require("aither.core.chat.hooks")
local JSON = require("aither.codecs.json")
local Schema = require("aither.schema")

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

local function allowed_tools(runtime)
    local tools = {}
    for _, name in ipairs(runtime:list_tools()) do
        local tool = runtime.tool_registry:get(name)
        tools[#tools + 1] = {
            type = "function",
            ["function"] = {
                name = tool.name,
                description = tool.description or "",
                parameters = tool.input_schema
            }
        }
    end
    return tools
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

local function start_state(runtime, messages, options, streaming)
    Contract.validate_messages(messages)
    local provider = runtime.config.chat_provider
    if not provider then
        error("No chat provider is configured", 3)
    end

    local tools = allowed_tools(runtime)
    if #tools > 0 and provider.supports_tools == false then
        error("Configured chat provider does not support tools", 3)
    end

    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end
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
        if type(max_repairs) ~= "number"
            or max_repairs ~= max_repairs
            or max_repairs == math.huge
            or max_repairs == -math.huge
            or max_repairs % 1 ~= 0
            or max_repairs < 0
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

    local provider_options = Contract.copy_options(
        options,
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
    local total_timeout = provider_options.total_timeout
    if type(total_timeout) ~= "number"
        or total_timeout ~= total_timeout
        or total_timeout == math.huge
        or total_timeout == -math.huge
        or total_timeout <= 0 then
        error("total_timeout must be a finite positive number", 3)
    end

    local state = {
        runtime = runtime,
        provider = provider,
        provider_options = provider_options,
        working = copy_messages(messages),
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
    local response = Contract.validate_response(
        state.provider:chat(provider_messages(state), provider_options(state))
    )
    observe_provider_response(state, response)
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
        return value
    end
    if value == nil then
        value = JSON.null
    end
    return JSON.encode(value)
end

local function truncate_result(text, maximum)
    if #text > maximum then
        return text:sub(1, maximum)
    end
    return text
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

    local tool = runtime.tool_registry.entries[call.name]
    local result
    local tool_error
    local total_timeout = false
    if not tool or not tool.allowed then
        tool_error = "tool_not_available"
    else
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

function ToolLoop.complete_turn(runtime, messages, options)
    local state = start_state(runtime, messages, options)
    if not state then
        return Chat.complete(runtime.config, messages, options), {}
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
        state.runtime.config,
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

function ToolLoop.open_stream(runtime, messages, options)
    local state = start_state(runtime, messages, options, true)
    if not state then
        return Chat.open_stream(runtime.config, messages, options)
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
