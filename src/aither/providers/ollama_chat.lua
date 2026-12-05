local Ollama = require("aither.providers.ollama.common")
local JSON = require("aither.codecs.json")

local OllamaChat = {}
OllamaChat.__index = OllamaChat

local PROVIDER_OPTIONS = {
    format = true,
    tools = true,
    keep_alive = true,
    think = true,
    options = true
}

---@class OllamaChatProviderOptions
---@field model string
---@field mode "local"|"cloud"?
---@field base_url string?
---@field api_key string?
---@field transport AitherTransport?
---@field max_response_bytes integer?

---@param options OllamaChatProviderOptions
---@return AitherChatProvider
function OllamaChat.new(options)
    local config = Ollama.configure(options, "Ollama chat provider")
    return setmetatable(config, OllamaChat)
end

---@param messages AitherChatMessage[]
---@param options table
---@return AitherChatProviderResponse
function OllamaChat:chat(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    if options.stream == true then
        error("Ollama chat streaming is not supported by this provider yet", 2)
    end

    local payload = {
        model = self.model,
        messages = messages,
        stream = false
    }

    for name in pairs(PROVIDER_OPTIONS) do
        if options[name] ~= nil then
            payload[name] = options[name]
        end
    end

    local response = Ollama.post_json(
        self,
        "/api/chat",
        payload,
        options,
        "Ollama chat provider"
    )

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

    local model = response.model or self.model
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

return OllamaChat
