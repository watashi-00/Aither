local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")
local ProviderError = require("aither.providers.commons.provider_error")
local ChatResponse = {}

local function valid_usage(value)
    return Validation.is_non_negative_integer(value)
end

function ChatResponse.normalize(response, configured_model)
    if type(response) ~= "table" then
        error("OpenAI API returned an invalid response", 2)
    end
    if response.status == "failed" then
        local detail = type(response.error) == "table" and response.error.message
            or type(response.error) == "string" and response.error
            or nil
        error(ProviderError.new(
            "OpenAI",
            "OpenAI API response failed" .. (detail and ": " .. detail or "")
        ), 2)
    end

    local output = response.output
    if type(output) ~= "table" then
        error("OpenAI API returned no response output", 2)
    end

    local content = {}
    local tool_calls = {}
    local count = 0
    for _, item in ipairs(output) do
        if type(item) ~= "table" then
            error("OpenAI API returned an invalid output item", 2)
        end
        if item.type == "message" then
            if type(item.content) ~= "table" then
                error("OpenAI API returned an invalid message content", 2)
            end
            for _, part in ipairs(item.content) do
                if type(part) ~= "table" then
                    error("OpenAI API returned an invalid message content part", 2)
                end
                if part.type == "output_text" and type(part.text) == "string" then
                    content[#content + 1] = part.text
                elseif part.type == "refusal" and type(part.refusal) == "string" then
                    content[#content + 1] = part.refusal
                end
            end
        elseif item.type == "function_call" then
            if type(item.call_id) ~= "string"
                or item.call_id == ""
                or type(item.name) ~= "string"
                or item.name == ""
                or type(item.arguments) ~= "string" then
                error("OpenAI API returned an invalid function call", 2)
            end
            local decoded_ok, arguments = pcall(JSON.decode, item.arguments)
            if not decoded_ok or type(arguments) ~= "table" then
                error("OpenAI API returned invalid function call arguments", 2)
            end
            count = count + 1
            tool_calls[count] = {
                id = item.call_id,
                name = item.name,
                arguments = arguments
            }
        end
    end

    local model = response.model or configured_model
    if not Validation.is_non_empty_string(model) then
        error("OpenAI API returned an invalid model name", 2)
    end

    local usage
    if response.usage ~= nil then
        if type(response.usage) ~= "table"
            or not valid_usage(response.usage.input_tokens or 0)
            or not valid_usage(response.usage.output_tokens or 0)
            or not valid_usage(response.usage.total_tokens
                or (response.usage.input_tokens or 0)
                    + (response.usage.output_tokens or 0)) then
            error("OpenAI API returned invalid token usage", 2)
        end
        usage = {
            prompt_tokens = response.usage.input_tokens or 0,
            completion_tokens = response.usage.output_tokens or 0,
            total_tokens = response.usage.total_tokens
                or (response.usage.input_tokens or 0)
                    + (response.usage.output_tokens or 0)
        }
    end

    local finish_reason = "stop"
    if count > 0 then
        finish_reason = "tool_calls"
    elseif response.status == "incomplete" then
        finish_reason = type(response.incomplete_details) == "table"
            and response.incomplete_details.reason or "incomplete"
    elseif response.status ~= nil and response.status ~= "completed" then
        error("OpenAI API returned unsupported response status: "
            .. tostring(response.status), 2)
    end

    local message = {
        role = "assistant",
        content = table.concat(content)
    }
    if count > 0 then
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
