local JSON = require("aither.codecs.json")
local SSE = require("aither.protocols.sse")
local ChatResponse = require("aither.providers.openai.chat_response")

local ChatStream = {}
local Stream = {}
Stream.__index = Stream

local function error_message(value)
    if type(value) == "table" then
        if type(value.error) == "table" then
            return value.error.message
        end
        if type(value.error) == "string" then
            return value.error
        end
        return value.message
    end
    return nil
end

local function read_event(self)
    while true do
        local event = self.events:next()
        if event == nil then
            error("OpenAI chat stream ended before completion", 2)
        end
        if event.data ~= "[DONE]" then
            local ok, decoded = pcall(JSON.decode, event.data)
            if not ok or type(decoded) ~= "table" then
                error("OpenAI API returned an invalid streaming event", 2)
            end

            local event_type = decoded.type or event.type
            if event_type == "error" or event_type == "response.failed" then
                local detail = error_message(decoded)
                error("OpenAI API streaming error" .. (detail and ": " .. detail or ""), 2)
            elseif event_type == "response.output_text.delta" then
                if type(decoded.delta) ~= "string" then
                    error("OpenAI API returned an invalid text delta", 2)
                end
                if decoded.delta ~= "" then
                    return { type = "delta", content = decoded.delta }
                end
            elseif event_type == "response.completed" then
                if type(decoded.response) ~= "table" then
                    error("OpenAI API returned an invalid completed response", 2)
                end
                self.completed = true
                return {
                    type = "completed",
                    response = ChatResponse.normalize(decoded.response, self.model)
                }
            end
        end
    end
end

function Stream:close()
    if self.closed then
        return
    end
    self.closed = true
    self.response:close()
end

function Stream:next()
    if self.closed or self.completed then
        if not self.closed then
            self:close()
        end
        return nil
    end

    local ok, event = pcall(read_event, self)
    if not ok then
        local close_ok, close_error = pcall(function()
            self:close()
        end)
        if not close_ok then
            error(
                tostring(event) .. "; failed to close OpenAI stream: "
                    .. tostring(close_error),
                0
            )
        end
        error(event, 0)
    end
    if event.type == "completed" then
        self:close()
    end
    return event
end

function ChatStream.new(response, model)
    return setmetatable({
        response = response,
        events = SSE.new(function()
            return response:read_line()
        end),
        model = model,
        completed = false,
        closed = false
    }, Stream)
end

return ChatStream
