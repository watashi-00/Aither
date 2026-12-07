local Contract = {}

local VALID_ROLES = {
    system = true,
    user = true,
    assistant = true,
    tool = true
}

function Contract.validate_messages(messages)
    if type(messages) ~= "table" then
        error("Chat messages must be a non-empty array", 3)
    end

    local count = 0
    local maximum_index = 0
    for index in pairs(messages) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1 then
            error("Chat messages must be a dense array", 3)
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end

    if count == 0 then
        error("Chat messages must be a non-empty array", 3)
    end
    if count ~= maximum_index then
        error("Chat messages must be a dense array", 3)
    end

    for index = 1, count do
        local message = messages[index]
        if type(message) ~= "table" then
            error("Chat message at index " .. index .. " must be a table", 3)
        end
        if not VALID_ROLES[message.role] then
            error("Chat message at index " .. index .. " has an invalid role", 3)
        end
        if type(message.content) ~= "string" and type(message.content) ~= "table" then
            error("Chat message at index " .. index .. " must have string or structured content", 3)
        end
    end
end

function Contract.copy_options(options, timeout, total_timeout)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end

    local provider_options = {}
    for key, value in pairs(options) do
        provider_options[key] = value
    end
    if provider_options.timeout == nil then
        provider_options.timeout = timeout
    end
    if provider_options.total_timeout == nil then
        provider_options.total_timeout = total_timeout or timeout
    end
    return provider_options
end

function Contract.validate_response(response)
    if type(response) ~= "table" or type(response.message) ~= "table" then
        error("Chat provider must return a response with an assistant message", 3)
    end
    if response.message.role ~= "assistant"
        or type(response.message.content) ~= "string" then
        error("Chat provider returned an invalid assistant message", 3)
    end
    if type(response.model) ~= "string" or response.model:match("^%s*$") then
        error("Chat provider must return a non-empty model name", 3)
    end
    if response.finish_reason ~= nil and type(response.finish_reason) ~= "string" then
        error("Chat provider returned an invalid finish reason", 3)
    end
    if response.tool_calls ~= nil then
        error("Chat provider returned tool calls outside the assistant message", 3)
    end
    local tool_calls = response.message.tool_calls
    if tool_calls ~= nil then
        if type(tool_calls) ~= "table" then
            error("Chat provider returned invalid tool calls", 3)
        end
        local count = 0
        local maximum_index = 0
        for index in pairs(tool_calls) do
            if type(index) ~= "number"
                or index % 1 ~= 0
                or index < 1 then
                error("Chat provider returned invalid tool calls", 3)
            end
            count = count + 1
            maximum_index = math.max(maximum_index, index)
        end
        if count ~= maximum_index then
            error("Chat provider returned invalid tool calls", 3)
        end
        for index, call in ipairs(tool_calls) do
            if type(call) ~= "table"
                or type(call.id) ~= "string"
                or type(call.name) ~= "string"
                or type(call.arguments) ~= "table" then
                error("Chat provider returned invalid tool call at index " .. index, 3)
            end
        end
    end

    if response.usage ~= nil then
        if type(response.usage) ~= "table" then
            error("Chat provider returned invalid token usage", 3)
        end
        for _, name in ipairs({ "prompt_tokens", "completion_tokens", "total_tokens" }) do
            local value = response.usage[name]
            if value ~= nil and (type(value) ~= "number"
                or value % 1 ~= 0
                or value < 0
                or value == math.huge
                or value ~= value) then
                error("Chat provider returned invalid " .. name, 3)
            end
        end
    end

    return response
end

return Contract
