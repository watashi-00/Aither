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

    local tool_calls = response.message.tool_calls
    if tool_calls ~= nil then
        if type(tool_calls) ~= "table" then
            error("Ollama API returned invalid tool calls", 2)
        end
        local count = 0
        local maximum_index = 0
        for index in pairs(tool_calls) do
            if type(index) ~= "number"
                or index % 1 ~= 0
                or index < 1 then
                error("Ollama API returned invalid tool calls", 2)
            end
            count = count + 1
            maximum_index = math.max(maximum_index, index)
        end
        if count ~= maximum_index then
            error("Ollama API returned invalid tool calls", 2)
        end
        local normalized = {}
        for index, call in ipairs(tool_calls) do
            if type(call) ~= "table"
                or type(call["function"]) ~= "table"
                or type(call["function"].name) ~= "string"
                or call["function"].name:match("^%s*$") then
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
