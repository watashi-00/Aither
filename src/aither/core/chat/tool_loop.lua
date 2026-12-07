local Contract = require("aither.core.chat.contract")
local Chat = require("aither.core.chat")
local JSON = require("aither.codecs.json")

local ToolLoop = {}
local ToolStream = {}
ToolStream.__index = ToolStream

local HOOK_INTERVAL = 1000

local function is_object(value)
    if type(value) ~= "table" or value == JSON.null or JSON.is_array(value) then
        return false
    end
    for key in pairs(value) do
        if type(key) ~= "string" then
            return false
        end
    end
    return true
end

local function is_array(value)
    if type(value) ~= "table" or value == JSON.null then
        return false
    end
    if JSON.is_array(value) then
        return true
    end
    local count = 0
    local maximum_index = 0
    for index in pairs(value) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1 then
            return false
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end
    return count > 0 and count == maximum_index
end

local function copy_value(value, copies)
    if type(value) ~= "table" or value == JSON.null then
        return value
    end
    copies = copies or {}
    if copies[value] then
        return copies[value]
    end
    local copy = {}
    copies[value] = copy
    for key, item in pairs(value) do
        copy[copy_value(key, copies)] = copy_value(item, copies)
    end
    local metatable = getmetatable(value)
    if type(metatable) == "table" then
        setmetatable(copy, metatable)
    end
    return copy
end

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

local function matches_schema(value, schema)
    if type(schema) ~= "table" then
        return false
    end

    local value_type = type(value)
    local matches
    if schema.type == "string" then
        matches = value_type == "string"
    elseif schema.type == "number" or schema.type == "integer" then
        matches = value_type == "number"
            and (schema.type ~= "integer" or value % 1 == 0)
            and (schema.minimum == nil or value >= schema.minimum)
            and (schema.maximum == nil or value <= schema.maximum)
    elseif schema.type == "boolean" then
        matches = value_type == "boolean"
    elseif schema.type == "array" then
        matches = is_array(value)
        if matches and schema.items then
            for index = 1, rawlen(value) do
                if not matches_schema(value[index], schema.items) then
                    matches = false
                    break
                end
            end
        end
    elseif schema.type == "object" then
        matches = is_object(value)
        if matches and type(schema.required) == "table" then
            for _, key in ipairs(schema.required) do
                if value[key] == nil then
                    matches = false
                    break
                end
            end
        end
        if matches and type(schema.properties) == "table" then
            for key, child_schema in pairs(schema.properties) do
                if value[key] ~= nil and not matches_schema(value[key], child_schema) then
                    matches = false
                    break
                end
            end
        end
    else
        return false
    end

    if not matches then
        return false
    end
    if type(schema.enum) == "table" then
        for _, enum_value in ipairs(schema.enum) do
            if value == enum_value then
                return true
            end
        end
        return false
    end
    return true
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

local function start_state(runtime, messages, options)
    Contract.validate_messages(messages)
    local provider = runtime.config.chat_provider
    if not provider then
        error("No chat provider is configured", 3)
    end

    local tools = allowed_tools(runtime)
    if #runtime.tool_registry:list() == 0 then
        return nil
    end
    if #tools > 0 and provider.supports_tools == false then
        error("Configured chat provider does not support tools", 3)
    end

    local provider_options = Contract.copy_options(
        options,
        runtime.config.timeout,
        runtime.config.total_timeout
    )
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
    local options = state.provider_options
    options.total_timeout = remaining
    options.timeout = math.min(state.timeout, remaining)
    return options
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
    elseif not matches_schema(call.arguments, tool.input_schema) then
        tool_error = "invalid_arguments"
    else
        local invoke_ok, ok, value = pcall(
            invoke_handler,
            state,
            tool,
            call.arguments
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
        local response = Contract.validate_response(
            state.provider:chat(state.working, provider_options(state))
        )
        if not response_has_tool_calls(response) then
            remaining_seconds(state)
            return response, state.tool_messages
        end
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
    return Chat.open_stream(
        state.runtime.config,
        state.working,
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
            self.completed = true
            return event
        end
    end
end

function ToolLoop.open_stream(runtime, messages, options)
    local state = start_state(runtime, messages, options)
    if not state then
        return Chat.open_stream(runtime.config, messages, options)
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
