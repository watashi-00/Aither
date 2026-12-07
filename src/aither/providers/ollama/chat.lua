local Ollama = require("aither.providers.ollama.common")
local Validation = require("aither.utils.validation")
local ChatResponse = require("aither.providers.ollama.chat_response")
local ChatStream = require("aither.providers.ollama.chat_stream")

local OllamaChat = {}
OllamaChat.__index = OllamaChat

local PROVIDER_OPTIONS = {
    format = true,
    tools = true,
    keep_alive = true,
    think = true,
    options = true
}

local SERVICE_OPTION_ALLOWLIST = {
    temperature = true,
    top_p = true,
    top_k = true,
    seed = true,
    num_predict = true,
    stop = true
}

local function provider_messages(messages)
    local result = {}
    for index, message in ipairs(messages) do
        if type(message.tool_calls) == "table" then
            local copied = {}
            for key, value in pairs(message) do
                if key ~= "tool_calls" then
                    copied[key] = value
                end
            end
            copied.tool_calls = {}
            for call_index, call in ipairs(message.tool_calls) do
                copied.tool_calls[call_index] = {
                    id = call.id,
                    ["function"] = {
                        name = call.name,
                        arguments = call.arguments
                    }
                }
            end
            result[index] = copied
        else
            result[index] = message
        end
    end
    return result
end

local function build_payload(model, messages, options, stream)
    local payload = {
        model = model,
        messages = provider_messages(messages),
        stream = stream
    }

    for name in pairs(PROVIDER_OPTIONS) do
        if options[name] ~= nil then
            payload[name] = options[name]
        end
    end
    if options.response_format ~= nil then
        payload.format = options.response_format.schema
    end
    return payload
end

---@class OllamaChatProviderOptions
---@field model string
---@field mode "local"|"cloud"?
---@field base_url string?
---@field api_key string?
---@field transport AitherTransport?
---@field max_response_bytes integer?

---@param options OllamaChatProviderOptions
---@return AitherChatModel
function OllamaChat.new(options)
    local config = Ollama.configure(options, "Ollama chat provider")
    config.supports_worker_transport = true
    config.supports_tools = true
    config.supports_structured_output = true
    config.service_option_allowlist = SERVICE_OPTION_ALLOWLIST
    return setmetatable(config, OllamaChat)
end

---@param messages AitherChatMessage[]
---@param options table
---@return AitherChatModelResponse
function OllamaChat:chat(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    if options.stream == true then
        error("Ollama chat streaming is not supported by this provider yet", 2)
    end

    local response = Ollama.post_json(
        self,
        "/api/chat",
        build_payload(self.model, messages, options, false),
        options,
        "Ollama chat provider"
    )

    return ChatResponse.normalize(response, self.model)
end

---@param messages AitherChatMessage[]
---@param options table
---@return AitherChatModelStream
function OllamaChat:chat_stream(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end

    local response = Ollama.post_json_stream(
        self,
        "/api/chat",
        build_payload(self.model, messages, options, true),
        options,
        "Ollama chat provider"
    )
    return ChatStream.new(response, self.model)
end

---@param options table
---@return boolean
function OllamaChat:ready_async(options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat readiness options must be a table", 2)
    end
    local response = Ollama.get_json_async(
        self,
        "/api/version",
        options,
        "Ollama chat readiness check"
    )
    return Validation.is_non_empty_string(response.version)
end

return OllamaChat
