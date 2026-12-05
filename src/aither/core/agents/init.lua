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

---@class AitherAgentConfig
---@field name string
---@field instructions string?

---@class AitherAgentManager
---@field max_agents integer
---@field chat_provider AitherChatProvider?
---@field timeout number
---@field total_timeout number
---@field next_id integer
---@field active_count integer
---@field agents table<integer, AitherManagedAgent>
---@field active_streams table<integer, table>
---@field create fun(self: AitherAgentManager, config: AitherAgentConfig): integer
---@field chat fun(self: AitherAgentManager, id: integer, message: AitherChatMessage, options: table?): AitherChatResponse
---@field chat_stream fun(self: AitherAgentManager, id: integer, message: AitherChatMessage, options: table?): AitherChatStream
---@field clear_history fun(self: AitherAgentManager, id: integer)
---@field destroy fun(self: AitherAgentManager, id: integer)
---@field destroy_all fun(self: AitherAgentManager)

---@class AitherManagedAgent
---@field name string
---@field instructions string
---@field history AitherChatMessage[]

---@param max_agents integer
---@param chat_provider AitherChatProvider?
---@param timeout number
---@param total_timeout number
---@return AitherAgentManager
function Agents.new(max_agents, chat_provider, timeout, total_timeout)
    return setmetatable({
        max_agents = max_agents,
        chat_provider = chat_provider,
        timeout = timeout,
        total_timeout = total_timeout,
        next_id = 0,
        active_count = 0,
        agents = {},
        active_streams = {}
    }, AgentManager)
end

---@param config AitherAgentConfig
---@return integer agent_id
function AgentManager:create(config)
    if type(config) ~= "table"
        or type(config.name) ~= "string"
        or config.name:match("^%s*$") then
        error("Agent requires a non-empty name", 2)
    end
    if config.instructions ~= nil and type(config.instructions) ~= "string" then
        error("Agent instructions must be a string", 2)
    end
    if not self.chat_provider then
        error("Cannot create an agent without a chat provider", 2)
    end
    if self.active_count >= self.max_agents then
        error("Maximum number of active agents reached", 2)
    end

    self.next_id = self.next_id + 1
    self.active_count = self.active_count + 1
    self.agents[self.next_id] = {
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
        error("Agent chat requires a user message with string or structured content", 3)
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

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatResponse
function AgentManager:chat(id, message, options)
    local agent = self.agents[id]
    if not agent then
        error("Agent is not active", 2)
    end
    if self.active_streams[id] then
        error("Agent already has an active chat stream", 2)
    end

    local messages, user_message = prepare_messages(agent, message)

    local response = Chat.complete({
        chat_provider = self.chat_provider,
        timeout = self.timeout,
        total_timeout = self.total_timeout
    }, messages, options)
    agent.history[#agent.history + 1] = user_message
    agent.history[#agent.history + 1] = copy_message(response.message)
    return response
end

---@param id integer
---@param message AitherChatMessage
---@param options table?
---@return AitherChatStream
function AgentManager:chat_stream(id, message, options)
    local agent = self.agents[id]
    if not agent then
        error("Agent is not active", 2)
    end
    if self.active_streams[id] then
        error("Agent already has an active chat stream", 2)
    end

    local messages, user_message = prepare_messages(agent, message)
    local source = Chat.open_stream({
        chat_provider = self.chat_provider,
        timeout = self.timeout,
        total_timeout = self.total_timeout
    }, messages, options)
    local stream = AgentChatStream.new(
        self,
        id,
        agent,
        user_message,
        source,
        copy_message
    )
    self.active_streams[id] = stream
    return stream
end

---@param id integer
function AgentManager:clear_history(id)
    local agent = self.agents[id]
    if not agent then
        error("Agent is not active", 2)
    end
    if self.active_streams[id] then
        error("Cannot clear Agent history while a chat stream is active", 2)
    end
    agent.history = {}
end

---@param id integer
function AgentManager:destroy(id)
    if not self.agents[id] then
        error("Agent is not active", 2)
    end
    local stream = self.active_streams[id]
    if stream then
        stream:close()
    end
    self.agents[id] = nil
    self.active_count = self.active_count - 1
end

function AgentManager:destroy_all()
    self.agents = {}
    self.active_count = 0
end

return Agents
