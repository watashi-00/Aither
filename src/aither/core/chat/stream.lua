local Contract = require("aither.core.chat.contract")

local ChatStream = {}
local Stream = {}
Stream.__index = Stream

local function close_after_error(self, original_error)
    local close_ok, close_error = pcall(function()
        self:close()
    end)
    if not close_ok then
        error(
            tostring(original_error) .. "; failed to close chat stream: " .. tostring(close_error),
            0
        )
    end
    error(original_error, 0)
end

function Stream:next()
    if self.closed then
        return nil
    end
    if self.completed then
        self:close()
        return nil
    end

    local ok, event = pcall(function()
        local next_event = self.source:next()
        if next_event == nil then
            error("Chat provider stream ended before completion", 2)
        end
        if type(next_event) ~= "table" then
            error("Chat provider returned an invalid stream event", 2)
        end
        if next_event.type == "delta"
            or next_event.type == "reasoning_delta" then
            -- Reasoning streams as its own event type so hosts never
            -- render it as user-visible assistant text.
            if type(next_event.content) ~= "string" or next_event.content == "" then
                error("Chat provider returned an invalid content delta", 2)
            end
            return {
                type = next_event.type,
                content = next_event.content
            }
        end
        if next_event.type == "completed" then
            self.completed = true
            local completed_event = {
                type = "completed",
                response = Contract.validate_response(next_event.response)
            }
            self:close()
            return completed_event
        end
        error("Chat provider returned an unsupported stream event", 2)
    end)
    if not ok then
        close_after_error(self, event)
    end
    return event
end

function Stream:close()
    if self.closed then
        return
    end
    self.closed = true
    self.source:close()
end

---@param source AitherChatModelStream
---@return AitherChatStream
function ChatStream.new(source)
    if type(source) ~= "table"
        or type(source.next) ~= "function"
        or type(source.close) ~= "function" then
        error("Chat provider must return a stream with next and close methods", 2)
    end
    return setmetatable({
        source = source,
        completed = false,
        closed = false
    }, Stream)
end

return ChatStream
