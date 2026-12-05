local JSON = require("aither.codecs.json")

local ChatResponse = {}

---@param response table
---@param configured_model string
---@return AitherChatResponse
function ChatResponse.normalize(response, configured_model)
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
    if type(model) ~= "string" or model:match("^%s*$") then
        error("Ollama API returned an invalid model name", 2)
    end

    local usage
    if response.prompt_eval_count ~= nil or response.eval_count ~= nil then
        local prompt_tokens = response.prompt_eval_count or 0
        local completion_tokens = response.eval_count or 0
        for _, count in ipairs({ prompt_tokens, completion_tokens }) do
            if type(count) ~= "number"
                or count % 1 ~= 0
                or count < 0
                or count == math.huge
                or count ~= count then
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

    return {
        message = response.message,
        model = model,
        finish_reason = finish_reason,
        usage = usage
    }
end

return ChatResponse
