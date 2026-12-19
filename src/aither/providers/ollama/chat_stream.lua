local Content = require("aither.core.chat.content")
local JSON = require("aither.codecs.json")
local ChatResponse = require("aither.providers.ollama.chat_response")
local ProviderChatStream = require("aither.providers.commons.chat_stream")
local ProviderError = require("aither.providers.commons.provider_error")

local ChatStream = {}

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
                error(ProviderError.new(
                    "Ollama",
                    "Ollama API returned an error: " .. decoded.error
                ), 2)
            end
            if type(decoded.message) ~= "table"
                or decoded.message.role ~= "assistant" then
                error("Ollama API returned an invalid streaming message", 2)
            end
            local thinking = decoded.message.thinking
            if thinking ~= nil and thinking ~= JSON.null
                and type(thinking) ~= "string" then
                error("Ollama API returned invalid thinking content", 2)
            end
            if decoded.message.images ~= nil
                and decoded.message.images ~= JSON.null then
                Content.unsupported(
                    "ollama", "image",
                    "assistant image output is not representable")
            end

            local content = decoded.message.content or ""
            if type(content) ~= "string" then
                error("Ollama API returned invalid streaming content", 2)
            end
            if type(decoded.done) ~= "boolean" then
                error("Ollama API returned an invalid streaming completion flag", 2)
            end

            if type(thinking) == "string" and thinking ~= "" then
                self.thinking[#self.thinking + 1] = thinking
            end
            if content ~= "" then
                self.content[#self.content + 1] = content
            end
            if decoded.message.tool_calls ~= nil then
                if type(decoded.message.tool_calls) ~= "table" then
                    error("Ollama API returned invalid tool calls", 2)
                end
                for _, call in ipairs(decoded.message.tool_calls) do
                    self.tool_calls[#self.tool_calls + 1] = call
                end
            end

            if decoded.done then
                self.completed = true
                local response = ChatResponse.normalize({
                    model = decoded.model,
                    message = {
                        role = "assistant",
                        content = table.concat(self.content),
                        thinking = #self.thinking > 0
                            and table.concat(self.thinking) or nil,
                        tool_calls = #self.tool_calls > 0 and self.tool_calls or nil
                    },
                    done_reason = decoded.done_reason,
                    prompt_eval_count = decoded.prompt_eval_count,
                    eval_count = decoded.eval_count
                }, self.model)
                local event = { type = "completed", response = response }
                local events = {}
                if type(thinking) == "string" and thinking ~= "" then
                    events[#events + 1] = {
                        type = "reasoning_delta",
                        content = thinking
                    }
                end
                if content ~= "" then
                    events[#events + 1] =
                        { type = "delta", content = content }
                end
                events[#events + 1] = event
                for index = 2, #events do
                    self.pending[#self.pending + 1] = events[index]
                end
                return events[1]
            end

            local events = {}
            if type(thinking) == "string" and thinking ~= "" then
                events[#events + 1] = {
                    type = "reasoning_delta",
                    content = thinking
                }
            end
            if content ~= "" then
                events[#events + 1] =
                    { type = "delta", content = content }
            end
            if #events > 0 then
                for index = 2, #events do
                    self.pending[#self.pending + 1] = events[index]
                end
                return events[1]
            end
        end
    end
end

local function next_event(self)
    if #self.pending > 0 then
        return table.remove(self.pending, 1)
    end
    if self.completed then
        return nil
    end
    return read_event(self)
end

function ChatStream.new(response, model)
    return ProviderChatStream.new(
        response,
        model,
        next_event,
        {
            content = {},
            thinking = {},
            tool_calls = {},
            pending = {},
            completed = false
        },
        "Ollama"
    )
end

return ChatStream
