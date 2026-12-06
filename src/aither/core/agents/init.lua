local Chat = require("aither.core.chat")
local AgentChatStream = require("aither.core.agents.chat_stream")
local JSON = require("aither.codecs.json")

local Agents = {}
local AgentManager = {}
AgentManager.__index = AgentManager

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

local function copy_message(message)
    return {
        role = message.role,
        content = copy_value(message.content)
    }
end

---@class AitheronConfig
---@field name string
---@field instructions string?

---@class AitheronManager
---@field max_resident_aitherons integer
---@field max_history_turns integer
---@field chat_provider AitherChatModel?
---@field timeout number
---@field total_timeout number
---@field next_id integer
---@field active_count integer
---@field aitherons table<integer, Aitheron>
---@field active_streams table<integer, table>
---@field create fun(self: AitheronManager, config: AitheronConfig): integer
---@field chat fun(self: AitheronManager, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse
---@field chat_stream fun(self: AitheronManager, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field chat_stream_deferred fun(self: AitheronManager, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field append_history_turn fun(self: AitheronManager, id: integer, user_message: AitherChatMessage, assistant_message: AitherChatMessage)
---@field clear_history fun(self: AitheronManager, id: integer)
---@field destroy fun(self: AitheronManager, id: integer)
---@field destroy_all fun(self: AitheronManager)

---@class Aitheron
---@field name string
---@field instructions string
---@field history AitherChatMessage[]

---@param max_resident_aitherons integer
---@param chat_provider AitherChatModel?
---@param timeout number
---@param total_timeout number
---@param max_history_turns integer
---@return AitheronManager
function Agents.new(
    max_resident_aitherons,
    chat_provider,
    timeout,
    total_timeout,
    max_history_turns
)
    return setmetatable({
        max_resident_aitherons = max_resident_aitherons,
        max_history_turns = max_history_turns,
        chat_provider = chat_provider,
        timeout = timeout,
        total_timeout = total_timeout,
        next_id = 0,
        active_count = 0,
        aitherons = {},
        active_streams = {}
    }, AgentManager)
end

---@param config AitheronConfig
---@return integer aitheron_id
function AgentManager:create(config)
    if type(config) ~= "table"
        or type(config.name) ~= "string"
        or config.name:match("^%s*$") then
        error("Aitheron requires a non-empty name", 2)
    end
    if config.instructions ~= nil and type(config.instructions) ~= "string" then
        error("Agent instructions must be a string", 2)
    end
    if not self.chat_provider then
        error("Cannot create an Aitheron without a chat provider", 2)
    end
    if self.active_count >= self.max_resident_aitherons then
        error("Maximum number of resident Aitherons reached", 2)
    end

    self.next_id = self.next_id + 1
    self.active_count = self.active_count + 1
    self.aitherons[self.next_id] = {
        name = config.name,
        instructions = config.instructions or "",
        history = {}
    }
    return self.next_id
end

local function prepare_messages(agent, message)
    if type(message) ~= "table"
        or message.role ~= "user"
        or (type(message.content) ~= "string" and type(message.content) ~= "table") then
        error("Aitheron chat requires a user message with string or structured content", 3)
    end

    local messages = {}
    if agent.instructions ~= "" then
        messages[#messages + 1] = {
            role = "system",
            content = agent.instructions
        }
    end
    for _, previous_message in ipairs(agent.history) do
        messages[#messages + 1] = copy_message(previous_message)
    end
    local user_message = copy_message(message)
    messages[#messages + 1] = copy_message(user_message)
    return messages, user_message
end

local function append_history_turn(aitheron, user_message, assistant_message, max_turns)
    aitheron.history[#aitheron.history + 1] = copy_message(user_message)
    aitheron.history[#aitheron.history + 1] = copy_message(assistant_message)
    while #aitheron.history > max_turns * 2 do
        table.remove(aitheron.history, 1)
        table.remove(aitheron.history, 1)
    end
end

function AgentManager:append_history_turn(id, user_message, assistant_message)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    append_history_turn(
        aitheron,
        user_message,
        assistant_message,
        self.max_history_turns
    )
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatResponse
function AgentManager:chat(id, message, options)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    if self.active_streams[id] then
        error("Aitheron already has an active chat stream", 2)
    end

    local messages, user_message = prepare_messages(aitheron, message)

    local response = Chat.complete({
        chat_provider = self.chat_provider,
        timeout = self.timeout,
        total_timeout = self.total_timeout
    }, messages, options)
    self:append_history_turn(id, user_message, response.message)
    return response
end

local function create_chat_stream(self, id, message, options, defer_history_commit)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    if self.active_streams[id] then
        error("Aitheron already has an active chat stream", 2)
    end

    local messages, user_message = prepare_messages(aitheron, message)
    local source = Chat.open_stream({
        chat_provider = self.chat_provider,
        timeout = self.timeout,
        total_timeout = self.total_timeout
    }, messages, options)
    local stream = AgentChatStream.new(
        self,
        id,
        user_message,
        source,
        defer_history_commit
    )
    self.active_streams[id] = stream
    return stream
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatStream
function AgentManager:chat_stream(id, message, options)
    return create_chat_stream(self, id, message, options, false)
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatStream
function AgentManager:chat_stream_deferred(id, message, options)
    return create_chat_stream(self, id, message, options, true)
end

---@param id integer
function AgentManager:clear_history(id)
    local aitheron = self.aitherons[id]
    if not aitheron then
        error("Aitheron is not active", 2)
    end
    if self.active_streams[id] then
        error("Cannot clear Aitheron history while a chat stream is active", 2)
    end
    aitheron.history = {}
end

---@param id integer
function AgentManager:destroy(id)
    if not self.aitherons[id] then
        error("Aitheron is not active", 2)
    end
    local stream = self.active_streams[id]
    if stream then
        stream:close()
    end
    self.aitherons[id] = nil
    self.active_count = self.active_count - 1
end

function AgentManager:destroy_all()
    self.aitherons = {}
    self.active_count = 0
end

return Agents
