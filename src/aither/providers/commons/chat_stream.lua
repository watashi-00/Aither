local ChatStream = {}
local Stream = {}
Stream.__index = Stream
local SSE = require("aither.protocols.sse")

function ChatStream.error_message(value)
    if type(value) ~= "table" then
        return nil
    end
    if type(value.error) == "table" then
        return value.error.message
    end
    if type(value.error) == "string" then
        return value.error
    end
    return value.message
end

function Stream:close()
    if self.closed then
        return
    end
    self.closed = true
    self.response:close()
end

function Stream:next()
    if self.closed then
        return nil
    end

    local ok, event = pcall(function()
        local next_event = self.read_event(self)
        if next_event ~= nil
            and (type(next_event) ~= "table" or type(next_event.type) ~= "string") then
            error("Provider chat stream returned an invalid event", 2)
        end
        return next_event
    end)
    if not ok then
        local close_ok, close_error = pcall(function()
            self:close()
        end)
        if not close_ok then
            error(
                tostring(event) .. "; failed to close " .. self.provider_name
                    .. " chat stream: " .. tostring(close_error),
                0
            )
        end
        error(event, 0)
    end

    if event == nil then
        self:close()
        return nil
    end
    if event.type == "completed" then
        self:close()
    end
    return event
end

function ChatStream.new(response, model, read_event, state, provider_name)
    if type(response) ~= "table" or type(read_event) ~= "function" then
        error("Provider chat stream requires a response and event reader", 2)
    end

    local stream = state or {}
    stream.response = response
    stream.model = model
    stream.read_event = read_event
    stream.provider_name = provider_name or "provider"
    stream.closed = false
    return setmetatable(stream, Stream)
end

function ChatStream.new_sse(response, model, read_event, state, provider_name)
    state = state or {}
    state.events = SSE.new(function()
        return response:read_line()
    end)
    return ChatStream.new(response, model, read_event, state, provider_name)
end

return ChatStream
