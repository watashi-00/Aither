local Content = require("aither.core.chat.content")
local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")
local ProviderError = require("aither.providers.commons.provider_error")
local ChatResponse = {}

local function valid_usage(value)
    return Validation.is_non_negative_integer(value)
end

function ChatResponse.normalize(response, configured_model)
    if type(response) ~= "table" then
        error("Anthropic API returned an invalid message", 2)
    end
    if response.type == "error" then
        local detail = type(response.error) == "table" and response.error.message
            or type(response.error) == "string" and response.error
            or nil
        error(ProviderError.new(
            "Anthropic",
            "Anthropic API returned an error" .. (detail and ": " .. detail or "")
        ), 2)
    end
    if type(response.content) ~= "table" then
        error("Anthropic API returned an invalid message", 2)
    end
    if response.role ~= "assistant" then
        error("Anthropic API returned a message with an invalid role", 2)
    end

    local parts = {}
    local tool_calls = {}
    local tool_count = 0
    for _, block in ipairs(response.content) do
        if type(block) ~= "table" then
            error("Anthropic API returned an invalid content block", 2)
        end
        if block.type == "text" then
            if type(block.text) ~= "string" then
                error("Anthropic API returned an invalid text block", 2)
            end
            parts[#parts + 1] = { type = "text", text = block.text }
        elseif block.type == "thinking" then
            if type(block.thinking) ~= "string"
                or type(block.signature) ~= "string" then
                error("Anthropic API returned an invalid thinking block", 2)
            end
            parts[#parts + 1] = {
                type = "reasoning",
                text = block.thinking,
                provider = "anthropic",
                provider_state = { signature = block.signature }
            }
        elseif block.type == "redacted_thinking" then
            if type(block.data) ~= "string" then
                error(
                    "Anthropic API returned an invalid redacted "
                        .. "thinking block", 2)
            end
            parts[#parts + 1] = {
                type = "reasoning",
                provider = "anthropic",
                provider_state = { redacted_data = block.data }
            }
        elseif block.type == "tool_use" then
            if type(block.id) ~= "string"
                or block.id == ""
                or type(block.name) ~= "string"
                or block.name == ""
                or type(block.input) ~= "table" then
                error("Anthropic API returned an invalid tool call", 2)
            end
            tool_count = tool_count + 1
            tool_calls[tool_count] = {
                id = block.id,
                name = block.name,
                arguments = block.input
            }
        else
            Content.unsupported(
                "anthropic", tostring(block.type),
                "returned content block is not representable")
        end
    end

    local model = response.model or configured_model
    if not Validation.is_non_empty_string(model) then
        error("Anthropic API returned an invalid model name", 2)
    end

    local usage
    if response.usage ~= nil then
        if type(response.usage) ~= "table"
            or not valid_usage(response.usage.input_tokens or 0)
            or not valid_usage(response.usage.output_tokens or 0) then
            error("Anthropic API returned invalid token usage", 2)
        end
        local prompt_tokens = response.usage.input_tokens or 0
        local completion_tokens = response.usage.output_tokens or 0
        usage = {
            prompt_tokens = prompt_tokens,
            completion_tokens = completion_tokens,
            total_tokens = prompt_tokens + completion_tokens
        }
    end

    local finish_reason = response.stop_reason
    if finish_reason == JSON.null then
        finish_reason = nil
    end
    if tool_count > 0 or finish_reason == "tool_use" then
        finish_reason = "tool_calls"
    elseif finish_reason == "max_tokens" then
        finish_reason = "length"
    elseif finish_reason == "end_turn" or finish_reason == "stop_sequence" then
        finish_reason = "stop"
    end

    local message = {
        role = "assistant",
        content = Content.collapse(parts)
    }
    if tool_count > 0 then
        message.tool_calls = tool_calls
    end

    return {
        message = message,
        model = model,
        finish_reason = finish_reason,
        usage = usage
    }
end

return ChatResponse
