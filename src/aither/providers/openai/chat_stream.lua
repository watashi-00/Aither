local JSON = require("aither.codecs.json")
local ProviderChatStream = require("aither.providers.commons.chat_stream")
local ProviderError = require("aither.providers.commons.provider_error")
local ChatResponse = require("aither.providers.openai.chat_response")

local ChatStream = {}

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
                local detail = ProviderChatStream.error_message(decoded)
                error(ProviderError.new(
                    "OpenAI",
                    "OpenAI API streaming error" .. (detail and ": " .. detail or "")
                ), 2)
            elseif event_type == "response.output_text.delta" then
                if type(decoded.delta) ~= "string" then
                    error("OpenAI API returned an invalid text delta", 2)
                end
                if decoded.delta ~= "" then
                    return { type = "delta", content = decoded.delta }
                end
            elseif event_type == "response.reasoning_summary_text.delta"
                or event_type == "response.reasoning_text.delta" then
                if type(decoded.delta) ~= "string" then
                    error("OpenAI API returned an invalid reasoning delta", 2)
                end
                if decoded.delta ~= "" then
                    return {
                        type = "reasoning_delta",
                        content = decoded.delta
                    }
                end
            elseif event_type == "response.completed" then
                if type(decoded.response) ~= "table" then
                    error("OpenAI API returned an invalid completed response", 2)
                end
                return {
                    type = "completed",
                    response = ChatResponse.normalize(decoded.response, self.model)
                }
            end
        end
    end
end

function ChatStream.new(response, model)
    return ProviderChatStream.new_sse(
        response,
        model,
        read_event,
        {},
        "OpenAI"
    )
end

return ChatStream
