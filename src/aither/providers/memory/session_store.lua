local JSON = require("aither.codecs.json")

local MemorySessionStore = {}

local function is_positive_integer(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
        and value % 1 == 0
        and value > 0
end

local function validate_session_id(session_id)
    if type(session_id) ~= "string" or session_id:match("^%s*$") then
        error("SessionStore requires a non-empty session_id", 3)
    end
end

local function max_turns(options)
    if options == nil then
        return 100
    end
    if type(options) ~= "table" then
        error("SessionStore options must be a table", 3)
    end
    if options.max_turns == nil then
        return 100
    end
    if not is_positive_integer(options.max_turns) then
        error("SessionStore max_turns must be a positive integer", 3)
    end
    return options.max_turns
end

local function idempotency_key(options)
    if options == nil or options.idempotency_key == nil then
        return nil
    end
    local key = options.idempotency_key
    if type(key) ~= "string" or key:match("^%s*$") then
        error("SessionStore idempotency_key must be a non-empty string", 3)
    end
    return key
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

local function copy_message(message, include_tool_messages)
    local copy = {
        role = message.role,
        content = copy_value(message.content)
    }
    for _, key in ipairs({ "tool_calls", "tool_call_id" }) do
        if message[key] ~= nil then
            copy[key] = copy_value(message[key])
        end
    end
    if include_tool_messages
        and message.role == "assistant"
        and message._aither_tool_messages ~= nil then
        copy._aither_tool_messages = copy_value(message._aither_tool_messages)
    end
    return copy
end

local function validate_tool_messages(messages)
    if type(messages) ~= "table" then
        error("SessionStore tool messages must be an array", 3)
    end
    local count = 0
    local maximum_index = 0
    for index in pairs(messages) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1 then
            error("SessionStore tool messages must be a dense array", 3)
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end
    if count ~= maximum_index then
        error("SessionStore tool messages must be a dense array", 3)
    end
    for _, message in ipairs(messages) do
        if type(message) ~= "table"
            or (message.role ~= "assistant" and message.role ~= "tool")
            or (type(message.content) ~= "string"
                and type(message.content) ~= "table") then
            error("SessionStore received an invalid tool message", 3)
        end
    end
end

function MemorySessionStore.new(options)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("In-memory SessionStore options must be a table", 2)
    end

    local histories = {}
    local applied_turns = {}
    return {
        load = function(_, session_id, load_options)
            validate_session_id(session_id)
            local limit = max_turns(load_options) * 2
            local history = histories[session_id] or {}
            local first = math.max(1, #history - limit + 1)
            if first % 2 == 0 then
                first = first + 1
            end
            local result = {}
            for index = first, #history do
                result[#result + 1] = copy_message(history[index], true)
            end
            return result
        end,
        append_turn = function(
            _,
            session_id,
            user_message,
            assistant_message,
            append_options,
            tool_messages
        )
            validate_session_id(session_id)
            local limit = max_turns(append_options) * 2
            local key = idempotency_key(append_options)
            if type(user_message) ~= "table"
                or user_message.role ~= "user"
                or (type(user_message.content) ~= "string"
                    and type(user_message.content) ~= "table") then
                error("SessionStore append_turn requires a user message", 2)
            end
            if type(assistant_message) ~= "table"
                or assistant_message.role ~= "assistant"
                or (type(assistant_message.content) ~= "string"
                    and type(assistant_message.content) ~= "table") then
                error("SessionStore append_turn requires an assistant message", 2)
            end
            if tool_messages ~= nil then
                validate_tool_messages(tool_messages)
            end

            if key and applied_turns[session_id]
                and applied_turns[session_id][key] then
                return true
            end
            local history = histories[session_id] or {}
            history[#history + 1] = copy_message(user_message)
            local stored_assistant = copy_message(assistant_message)
            if tool_messages and #tool_messages > 0 then
                stored_assistant._aither_tool_messages = copy_value(tool_messages)
            end
            history[#history + 1] = stored_assistant
            while #history > limit do
                table.remove(history, 1)
                table.remove(history, 1)
            end
            histories[session_id] = history
            if key then
                applied_turns[session_id] = applied_turns[session_id] or {}
                applied_turns[session_id][key] = true
            end
            return true
        end,
        clear = function(_, session_id)
            validate_session_id(session_id)
            histories[session_id] = {}
        end,
        delete = function(_, session_id)
            validate_session_id(session_id)
            histories[session_id] = nil
            applied_turns[session_id] = nil
        end
    }
end

return MemorySessionStore
