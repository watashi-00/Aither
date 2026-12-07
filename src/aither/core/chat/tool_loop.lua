local Contract = require("aither.core.chat.contract")

local ToolLoop = {}

local function copy_messages(messages)
    local copied = {}
    for index, message in ipairs(messages) do
        copied[index] = {
            role = message.role,
            content = message.content
        }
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
        return true
    end
    local value_type = type(value)
    if schema.type == "string" then
        return value_type == "string"
    elseif schema.type == "number" or schema.type == "integer" then
        if value_type ~= "number" then
            return false
        end
        if schema.type == "integer" and value % 1 ~= 0 then
            return false
        end
        if schema.minimum ~= nil and value < schema.minimum then
            return false
        end
        if schema.maximum ~= nil and value > schema.maximum then
            return false
        end
    elseif schema.type == "boolean" then
        return value_type == "boolean"
    elseif schema.type == "array" then
        if value_type ~= "table" then
            return false
        end
        if schema.items then
            for index = 1, rawlen(value) do
                if not matches_schema(value[index], schema.items) then
                    return false
                end
            end
        end
    elseif schema.type == "object" then
        if value_type ~= "table" then
            return false
        end
        if type(schema.required) == "table" then
            for _, key in ipairs(schema.required) do
                if value[key] == nil then
                    return false
                end
            end
        end
        if type(schema.properties) == "table" then
            for key, child_schema in pairs(schema.properties) do
                if value[key] ~= nil and not matches_schema(value[key], child_schema) then
                    return false
                end
            end
        end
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

local function truncate(text, maximum)
    if type(text) ~= "string" then
        text = tostring(text)
    end
    if #text <= maximum then
        return text
    end
    return text:sub(1, maximum)
end

function ToolLoop.complete(runtime, messages, options)
    Contract.validate_messages(messages)
    local provider = runtime.config.chat_provider
    if not provider then
        error("No chat provider is configured", 2)
    end
    local tools = allowed_tools(runtime)
    local registry_names = runtime.tool_registry and runtime.tool_registry:list() or {}
    if #tools == 0 and #registry_names == 0 then
        options = options or {}
        return require("aither.core.chat").complete(runtime.config, messages, options)
    end
    if provider.supports_tools == false then
        error("Configured chat provider does not support tools", 2)
    end

    local working = copy_messages(messages)
    local provider_options = Contract.copy_options(options, runtime.config.timeout, runtime.config.total_timeout)
    provider_options.tools = tools
    local steps = 0

    while true do
        local response = Contract.validate_response(provider:chat(working, provider_options))
        if response.finish_reason ~= "tool_calls" or not response.tool_calls then
            return response
        end
        steps = steps + 1
        if steps > runtime.config.max_tool_steps then
            error("max_steps_exceeded", 2)
        end

        local assistant = {
            role = "assistant",
            content = response.message.content or "",
            tool_calls = response.tool_calls
        }
        working[#working + 1] = assistant

        for _, call in ipairs(response.tool_calls) do
            local started = runtime.transport_monotonic_ms
                and runtime.transport_monotonic_ms()
                or 0
            runtime.tool_call_events = runtime.tool_call_events or {}
            runtime.tool_call_events[#runtime.tool_call_events + 1] = {
                type = "tool_call_started",
                id = call.id,
                name = call.name,
                ok = nil
            }
            local tool = runtime.tool_registry.entries[call.name]
            local result
            local tool_error
            if not tool or not tool.allowed then
                tool_error = "tool_not_available"
            elseif not matches_schema(call.arguments, tool.input_schema) then
                tool_error = "invalid_arguments"
            else
                local ok, value = pcall(tool.handler, call.arguments)
                if not ok then
                    tool_error = "tool_failed"
                else
                    result = truncate(value, runtime.config.max_tool_result_bytes)
                end
            end
            local finished = runtime.transport_monotonic_ms
                and runtime.transport_monotonic_ms()
                or started
            runtime.tool_call_events[#runtime.tool_call_events + 1] = {
                type = "tool_call_finished",
                id = call.id,
                name = call.name,
                ok = tool_error == nil,
                duration_ms = math.max(0, finished - started)
            }
            working[#working + 1] = {
                role = "tool",
                content = tool_error or result,
                tool_call_id = call.id
            }
        end
    end
end

function ToolLoop.events(runtime)
    return runtime.tool_call_events or {}
end

return ToolLoop
