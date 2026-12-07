local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")
local ProviderError = require("aither.providers.commons.provider_error")

local ChatResponse = {}

---@param response table
---@param configured_model string
---@return AitherChatResponse
function ChatResponse.normalize(response, configured_model)
    if type(response) == "table" and type(response.error) == "string" then
        error(ProviderError.new(
            "Ollama",
            "Ollama API returned an error: " .. response.error
        ), 2)
    end
    if type(response.message) ~= "table" then
        error("Ollama API returned no assistant message", 2)
    end
    if response.message.role ~= "assistant" then
        error("Ollama API returned a message with an invalid role", 2)
    end
    if type(response.message.content) ~= "string"
        and type(response.message.content) ~= "table" then
        error("Ollama API returned a message with invalid content", 2)
    end

    local model = response.model or configured_model
    if not Validation.is_non_empty_string(model) then
        error("Ollama API returned an invalid model name", 2)
    end

    local usage
    if response.prompt_eval_count ~= nil or response.eval_count ~= nil then
        local prompt_tokens = response.prompt_eval_count or 0
        local completion_tokens = response.eval_count or 0
        for _, count in ipairs({ prompt_tokens, completion_tokens }) do
            if not Validation.is_non_negative_integer(count) then
                error("Ollama API returned invalid token usage", 2)
            end
        end
        usage = {
            prompt_tokens = prompt_tokens,
            completion_tokens = completion_tokens,
            total_tokens = prompt_tokens + completion_tokens
        }
    end

    local finish_reason = response.done_reason
    if finish_reason == JSON.null then
        finish_reason = nil
    end

    local tool_calls = response.message.tool_calls
    if tool_calls ~= nil then
        if type(tool_calls) ~= "table" then
            error("Ollama API returned invalid tool calls", 2)
        end
        local is_dense = Validation.is_dense_array(tool_calls)
        if not is_dense then
            error("Ollama API returned invalid tool calls", 2)
        end
        local normalized = {}
        for index, call in ipairs(tool_calls) do
            if type(call) ~= "table"
                or type(call["function"]) ~= "table"
                or not Validation.is_non_empty_string(call["function"].name) then
                error("Ollama API returned invalid tool calls", 2)
            end
            normalized[index] = {
                id = type(call.id) == "string" and call.id or tostring(index),
                name = call["function"].name,
                arguments = call["function"].arguments or {}
            }
        end
        tool_calls = normalized
        finish_reason = "tool_calls"
    end

    local message = {}
    for key, value in pairs(response.message) do
        if key ~= "tool_calls" then
            message[key] = value
        end
    end
    if tool_calls ~= nil then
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
