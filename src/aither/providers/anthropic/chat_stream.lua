local JSON = require("aither.codecs.json")
local SSE = require("aither.protocols.sse")
local ProviderChatStream = require("aither.providers.commons.chat_stream")
local ChatResponse = require("aither.providers.anthropic.chat_response")
local Validation = require("aither.utils.validation")

local ChatStream = {}

local function valid_index(index)
    return Validation.is_non_negative_integer(index)
end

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
            error("Anthropic chat stream ended before message_stop", 2)
        end

        local decoded_ok, decoded = pcall(JSON.decode, event.data)
        if not decoded_ok or type(decoded) ~= "table" then
            error("Anthropic API returned an invalid streaming event", 2)
        end
        local event_type = decoded.type or event.type

        if event_type == "ping" then
        elseif event_type == "error" then
            local detail = error_message(decoded)
            error("Anthropic API streaming error" .. (detail and ": " .. detail or ""), 2)
        elseif event_type == "message_start" then
            if type(decoded.message) ~= "table"
                or type(decoded.message.usage) ~= "table" then
                error("Anthropic API returned an invalid message_start event", 2)
            end
            self.id = decoded.message.id
            self.model = decoded.message.model or self.model
            self.input_tokens = decoded.message.usage.input_tokens or 0
        elseif event_type == "content_block_start" then
            if not valid_index(decoded.index) or type(decoded.content_block) ~= "table" then
                error("Anthropic API returned an invalid content_block_start event", 2)
            end
            local index = decoded.index + 1
            if self.blocks[index] ~= nil then
                error("Anthropic API returned a duplicate content block index", 2)
            end
            self.blocks[index] = decoded.content_block
            if decoded.content_block.type == "tool_use" then
                self.partial_json[index] = ""
            end
        elseif event_type == "content_block_delta" then
            if not valid_index(decoded.index)
                or type(decoded.delta) ~= "table" then
                error("Anthropic API returned an invalid content_block_delta event", 2)
            end
            local index = decoded.index + 1
            local block = self.blocks[index]
            if type(block) ~= "table" then
                error("Anthropic API returned a delta for an unknown content block", 2)
            end
            if decoded.delta.type == "text_delta" then
                if type(decoded.delta.text) ~= "string" then
                    error("Anthropic API returned an invalid text delta", 2)
                end
                block.text = (block.text or "") .. decoded.delta.text
                if decoded.delta.text ~= "" then
                    return { type = "delta", content = decoded.delta.text }
                end
            elseif decoded.delta.type == "input_json_delta" then
                if type(decoded.delta.partial_json) ~= "string" then
                    error("Anthropic API returned an invalid tool input delta", 2)
                end
                self.partial_json[index] =
                    (self.partial_json[index] or "") .. decoded.delta.partial_json
            end
        elseif event_type == "content_block_stop" then
            if not valid_index(decoded.index) then
                error("Anthropic API returned an invalid content_block_stop event", 2)
            end
            local index = decoded.index + 1
            local block = self.blocks[index]
            if type(block) ~= "table" then
                error("Anthropic API stopped an unknown content block", 2)
            end
            if block.type == "tool_use" and self.partial_json[index] ~= "" then
                local arguments_ok, arguments = pcall(
                    JSON.decode,
                    self.partial_json[index]
                )
                if not arguments_ok or type(arguments) ~= "table" then
                    error("Anthropic API returned invalid streamed tool arguments", 2)
                end
                block.input = arguments
            end
        elseif event_type == "message_delta" then
            if type(decoded.delta) ~= "table" then
                error("Anthropic API returned an invalid message_delta event", 2)
            end
            if decoded.delta.stop_reason ~= nil
                and decoded.delta.stop_reason ~= JSON.null then
                self.stop_reason = decoded.delta.stop_reason
            end
            if type(decoded.usage) == "table" then
                self.output_tokens = decoded.usage.output_tokens or self.output_tokens
            end
        elseif event_type == "message_stop" then
            self.finished = true
            local response = ChatResponse.normalize({
                id = self.id,
                role = "assistant",
                model = self.model,
                content = self.blocks,
                stop_reason = self.stop_reason,
                usage = {
                    input_tokens = self.input_tokens,
                    output_tokens = self.output_tokens
                }
            }, self.model)
            return { type = "completed", response = response }
        end
    end
end

function ChatStream.new(response, model)
    return ProviderChatStream.new(
        response,
        model,
        read_event,
        {
            events = SSE.new(function()
                return response:read_line()
            end),
            blocks = {},
            partial_json = {},
            input_tokens = 0,
            output_tokens = 0,
            stop_reason = nil,
            finished = false
        },
        "Anthropic"
    )
end

return ChatStream
