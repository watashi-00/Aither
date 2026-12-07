local JSON = require("aither.codecs.json")
local ChatResponse = require("aither.providers.ollama.chat_response")

local ChatStream = {}
local Stream = {}
Stream.__index = Stream

local function read_event(self)
    while true do
        local line = self.response:read_line()
        if line == nil then
            error("Ollama chat stream ended before completion", 2)
        end

        if line ~= "" then
            local decoded = JSON.decode(line)
            if type(decoded) ~= "table" then
                error("Ollama API returned an invalid streaming event", 2)
            end
            if type(decoded.error) == "string" then
                error("Ollama API returned an error: " .. decoded.error, 2)
            end
            if type(decoded.message) ~= "table"
                or decoded.message.role ~= "assistant" then
                error("Ollama API returned an invalid streaming message", 2)
            end
            if decoded.message.thinking ~= nil then
                error("Ollama chat streaming does not support thinking content", 2)
            end
            if decoded.message.images ~= nil then
                error("Ollama chat streaming does not support image content", 2)
            end

            local content = decoded.message.content or ""
            if type(content) ~= "string" then
                error("Ollama API returned invalid streaming content", 2)
            end
            if type(decoded.done) ~= "boolean" then
                error("Ollama API returned an invalid streaming completion flag", 2)
            end

            if content ~= "" then
                self.content[#self.content + 1] = content
            end

            if decoded.done then
                self.completed = true
                local response = ChatResponse.normalize({
                    model = decoded.model,
                    message = {
                        role = "assistant",
                        content = table.concat(self.content),
                        tool_calls = decoded.message.tool_calls
                    },
                    done_reason = decoded.done_reason,
                    prompt_eval_count = decoded.prompt_eval_count,
                    eval_count = decoded.eval_count
                }, self.model)
                local event = { type = "completed", response = response }
                if content ~= "" then
                    self.pending = event
                    return { type = "delta", content = content }
                end
                return event
            end

            if content ~= "" then
                return { type = "delta", content = content }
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
    if self.closed then
        return nil
    end

    if self.pending then
        local event = self.pending
        self.pending = nil
        self:close()
        return event
    end
    if self.completed then
        self:close()
        return nil
    end

    local ok, event = pcall(read_event, self)
    if not ok then
        local close_ok, close_error = pcall(function()
            self:close()
        end)
        if not close_ok then
            error(
                tostring(event) .. "; failed to close Ollama stream: " .. tostring(close_error),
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

---@param response table
---@param model string
---@return AitherChatModelStream
function ChatStream.new(response, model)
    return setmetatable({
        response = response,
        model = model,
        content = {},
        pending = nil,
        completed = false,
        closed = false
    }, Stream)
end

return ChatStream
