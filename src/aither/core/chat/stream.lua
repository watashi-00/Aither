local Contract = require("aither.core.chat.contract")
local Cancellation = require("aither.transport.cancellation")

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
        Cancellation.check(self.options, self.provider_name)
        local next_event = self.source:next()
        -- A provider that ignores cancellation or its total timeout
        -- stops at this boundary: the event it produced after the
        -- cancel or deadline is discarded, never delivered.
        Cancellation.check_boundary(
            self.options, self.provider_name, self.started_ms)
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
---@param options table? Call options carrying cancellation and timeout.
---@param provider_name string?
---@param started_ms integer? Deadline origin from Cancellation.now_ms.
---@return AitherChatStream
function ChatStream.new(source, options, provider_name, started_ms)
    if type(source) ~= "table"
        or type(source.next) ~= "function"
        or type(source.close) ~= "function" then
        error("Chat provider must return a stream with next and close methods", 2)
    end
    return setmetatable({
        source = source,
        options = options,
        provider_name = provider_name or "chat",
        started_ms = started_ms,
        completed = false,
        closed = false
    }, Stream)
end

return ChatStream
