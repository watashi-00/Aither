local Content = require("aither.core.chat.content")
local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")
local ProviderError = require("aither.providers.commons.provider_error")

local ChatResponse = {}

local PROVIDER = "OpenAI-compatible"

local function error_detail(error_value)
    if type(error_value) == "table" then
        return error_value.message
    end
    if type(error_value) == "string" then
        return error_value
    end
    return nil
end

function ChatResponse.raise_if_error(response)
    if type(response) == "table" and response.error ~= nil then
        local detail = error_detail(response.error)
        error(ProviderError.new(
            PROVIDER,
            PROVIDER .. " API returned an error"
                .. (detail and ": " .. detail or "")
        ), 2)
    end
end

local function normalize_tool_calls(raw_calls)
    if raw_calls == nil then
        return nil, 0
    end
    if type(raw_calls) ~= "table" then
        error(PROVIDER .. " API returned invalid tool calls", 2)
    end
    local tool_calls = {}
    local count = 0
    for _, call in ipairs(raw_calls) do
        local fn = type(call) == "table" and call["function"] or nil
        if type(call) ~= "table"
            or not Validation.is_non_empty_string(call.id)
            or (call.type ~= nil and call.type ~= "function")
            or type(fn) ~= "table"
            or not Validation.is_non_empty_string(fn.name)
            or type(fn.arguments) ~= "string" then
            error(PROVIDER .. " API returned an invalid tool call", 2)
        end
        local arguments = {}
        if fn.arguments ~= "" then
            local ok, decoded = pcall(JSON.decode, fn.arguments)
            if not ok or type(decoded) ~= "table" then
                error(PROVIDER .. " API returned invalid tool call arguments", 2)
            end
            arguments = decoded
        end
        count = count + 1
        tool_calls[count] = {
            id = call.id,
            name = fn.name,
            arguments = arguments
        }
    end
    if count == 0 then
        return nil, 0
    end
    return tool_calls, count
end

local function normalize_usage(raw_usage)
    if raw_usage == nil then
        return nil
    end
    if type(raw_usage) ~= "table" then
        error(PROVIDER .. " API returned invalid token usage", 2)
    end
    local prompt = raw_usage.prompt_tokens or 0
    local completion = raw_usage.completion_tokens or 0
    local total = raw_usage.total_tokens or (prompt + completion)
    if not Validation.is_non_negative_integer(prompt)
        or not Validation.is_non_negative_integer(completion)
        or not Validation.is_non_negative_integer(total) then
        error(PROVIDER .. " API returned invalid token usage", 2)
    end
    return {
        prompt_tokens = prompt,
        completion_tokens = completion,
        total_tokens = total
    }
end

-- Build the normalized response from already-assembled parts. The
-- streaming reader accumulates deltas and finishes through here so both
-- paths share one normalization contract.
function ChatResponse.from_parts(parts, configured_model)
    local model = parts.model or configured_model
    if not Validation.is_non_empty_string(model) then
        error(PROVIDER .. " API returned an invalid model name", 2)
    end
    local content = parts.content or ""
    if parts.reasoning ~= nil and parts.reasoning ~= "" then
        content = Content.collapse({
            {
                type = "reasoning",
                text = parts.reasoning,
                provider = "openai_compatible"
            },
            { type = "text", text = content }
        })
    end
    local message = {
        role = "assistant",
        content = content
    }
    if parts.tool_calls ~= nil then
        message.tool_calls = parts.tool_calls
    end
    local finish_reason = parts.finish_reason
    if finish_reason == nil then
        finish_reason = parts.tool_calls ~= nil and "tool_calls" or "stop"
    elseif type(finish_reason) ~= "string" then
        error(PROVIDER .. " API returned an invalid finish reason", 2)
    end
    return {
        message = message,
        model = model,
        finish_reason = finish_reason,
        usage = normalize_usage(parts.usage)
    }
end

function ChatResponse.normalize(response, configured_model)
    if type(response) ~= "table" then
        error(PROVIDER .. " API returned an invalid response", 2)
    end
    ChatResponse.raise_if_error(response)
    if type(response.choices) ~= "table" or type(response.choices[1]) ~= "table" then
        error(PROVIDER .. " API returned no choices", 2)
    end
    local choice = response.choices[1]
    local raw_message = choice.message
    if type(raw_message) ~= "table" then
        error(PROVIDER .. " API returned an invalid message", 2)
    end
    local content = raw_message.content
    if content == nil or content == JSON.null then
        content = ""
    end
    if type(content) == "table" then
        -- Some compatible servers answer with content parts.
        local texts = {}
        for _, part in ipairs(content) do
            if type(part) == "table" and part.type == "text"
                and type(part.text) == "string" then
                texts[#texts + 1] = part.text
            else
                Content.unsupported(
                    "openai_compatible",
                    type(part) == "table" and tostring(part.type)
                        or "unknown",
                    "returned content part is not representable")
            end
        end
        content = table.concat(texts)
    end
    if type(content) ~= "string" then
        error(PROVIDER .. " API returned non-text message content", 2)
    end
    local reasoning = raw_message.reasoning_content
    if reasoning == nil or reasoning == JSON.null then
        reasoning = raw_message.reasoning
    end
    if reasoning ~= nil and reasoning ~= JSON.null
        and type(reasoning) ~= "string" then
        error(PROVIDER .. " API returned invalid reasoning content", 2)
    end
    local tool_calls = normalize_tool_calls(raw_message.tool_calls)
    return ChatResponse.from_parts({
        model = response.model,
        content = content,
        reasoning = reasoning ~= JSON.null and reasoning or nil,
        tool_calls = tool_calls,
        finish_reason = choice.finish_reason,
        usage = response.usage
    }, configured_model)
end

return ChatResponse
