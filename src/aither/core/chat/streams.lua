local Validation = require("aither.utils.validation")

local ChatStreams = {}

---@class AitherChatStreamRecord
---@field stream AitherChatStream
---@field agent_id integer?
---@field completed boolean
---@field closed boolean

---@class AitherChatStreams
---@field next_id integer
---@field active table<integer, AitherChatStreamRecord>
local Streams = {}
Streams.__index = Streams

---@param record AitherChatStreamRecord
local function close_record(record)
    if record.closed then
        return
    end
    record.closed = true
    record.stream:close()
end

local function aggregate_errors(errors)
    if #errors == 0 then
        return nil
    end
    return table.concat(errors, "; ")
end

---@param stream AitherChatStream
---@param agent_id integer?
---@return integer stream_id
function Streams:add(stream, agent_id)
    self.next_id = self.next_id + 1
    self.active[self.next_id] = {
        stream = stream,
        agent_id = agent_id,
        completed = false,
        closed = false
    }
    return self.next_id
end

---@param id integer
---@return AitherChatStreamEvent?
function Streams:next(id)
    if not Validation.is_positive_integer(id) then
        error("Chat stream identifier must be a positive integer", 2)
    end
    local record = self.active[id]
    if not record then
        error("Chat stream is not active", 2)
    end
    if record.completed then
        self:close(id)
        return nil
    end

    local ok, event = pcall(function()
        return record.stream:next()
    end)
    if not ok then
        self.active[id] = nil
        local close_ok, close_error = pcall(close_record, record)
        if not close_ok then
            error(
                tostring(event) .. "; failed to close chat stream: " .. tostring(close_error),
                0
            )
        end
        error(event, 0)
    end
    if event == nil then
        self:close(id)
        return nil
    end
    if event.type == "completed" or event.type == "stopped" then
        record.completed = true
        self:close(id)
    end
    return event
end

---@param id integer
---@param call_id string
---@param result table
function Streams:submit_tool_result(id, call_id, result)
    if not Validation.is_positive_integer(id) then
        error("Chat stream identifier must be a positive integer", 2)
    end
    local record = self.active[id]
    if not record then
        error("Chat stream is not active", 2)
    end
    if type(record.stream.submit_tool_result) ~= "function" then
        error("Chat stream does not have a pending host tool call", 2)
    end

    local ok, response = pcall(
        record.stream.submit_tool_result,
        record.stream,
        call_id,
        result
    )
    if not ok then
        self.active[id] = nil
        local close_ok, close_error = pcall(close_record, record)
        if not close_ok then
            error(
                tostring(response) .. "; failed to close chat stream: "
                    .. tostring(close_error),
                0
            )
        end
        error(response, 0)
    end
    return response
end

---@param id integer
---@param call_id string
---@param decision boolean|table Approval decision for a pending agent approval.
function Streams:submit_tool_approval(id, call_id, decision)
    if not Validation.is_positive_integer(id) then
        error("Chat stream identifier must be a positive integer", 2)
    end
    local record = self.active[id]
    if not record then
        error("Chat stream is not active", 2)
    end
    if type(record.stream.submit_tool_approval) ~= "function" then
        error("Chat stream does not have a pending tool approval", 2)
    end

    local ok, response = pcall(
        record.stream.submit_tool_approval,
        record.stream,
        call_id,
        decision
    )
    if not ok then
        self.active[id] = nil
        local close_ok, close_error = pcall(close_record, record)
        if not close_ok then
            error(
                tostring(response) .. "; failed to close chat stream: "
                    .. tostring(close_error),
                0
            )
        end
        error(response, 0)
    end
    return response
end

---@param id integer
function Streams:close(id)
    local record = self.active[id]
    if not record then
        return
    end
    self.active[id] = nil
    close_record(record)
end

---@param id integer
---@return AitherChatStream
function Streams:reader(id)
    local streams = self
    local closed = false
    return {
        next = function()
            if closed then
                return nil
            end
            local event = streams:next(id)
            if event == nil
                or event.type == "completed"
                or event.type == "stopped" then
                closed = true
            end
            return event
        end,
        submit_tool_result = function(_, call_id, result)
            if closed then
                error("Chat stream is closed", 2)
            end
            return streams:submit_tool_result(id, call_id, result)
        end,
        submit_tool_approval = function(_, call_id, decision)
            if closed then
                error("Chat stream is closed", 2)
            end
            return streams:submit_tool_approval(id, call_id, decision)
        end,
        close = function()
            if closed then
                return
            end
            closed = true
            streams:close(id)
        end
    }
end

---@param agent_id integer
---@return string?
function Streams:close_owner(agent_id)
    local ids = {}
    for id, record in pairs(self.active) do
        if record.agent_id == agent_id then
            ids[#ids + 1] = id
        end
    end

    local errors = {}
    for _, id in ipairs(ids) do
        local ok, err = pcall(function()
            self:close(id)
        end)
        if not ok then
            errors[#errors + 1] = tostring(err)
        end
    end
    return aggregate_errors(errors)
end

---@return string?
function Streams:close_all()
    local ids = {}
    for id in pairs(self.active) do
        ids[#ids + 1] = id
    end

    local errors = {}
    for _, id in ipairs(ids) do
        local ok, err = pcall(function()
            self:close(id)
        end)
        if not ok then
            errors[#errors + 1] = tostring(err)
        end
    end
    return aggregate_errors(errors)
end

---@return AitherChatStreams
function ChatStreams.new()
    return setmetatable({
        next_id = 0,
        active = {}
    }, Streams)
end

return ChatStreams
