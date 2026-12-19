local Ollama = require("aither.providers.ollama.common")
local ChatResponse = require("aither.providers.ollama.chat_response")
local ChatStream = require("aither.providers.ollama.chat_stream")
local Content = require("aither.core.chat.content")
local Contract = require("aither.core.chat.contract")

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

local GENERATION_OPTIONS = {
    frequency_penalty = true,
    low_vram = true,
    main_gpu = true,
    mirostat = true,
    mirostat_eta = true,
    mirostat_tau = true,
    min_p = true,
    num_batch = true,
    num_ctx = true,
    num_gpu = true,
    num_keep = true,
    numa = true,
    num_predict = true,
    num_thread = true,
    penalize_newline = true,
    presence_penalty = true,
    repeat_last_n = true,
    repeat_penalty = true,
    seed = true,
    stop = true,
    temperature = true,
    tfs_z = true,
    top_k = true,
    top_p = true,
    typical_p = true,
    use_mlock = true,
    use_mmap = true,
    vocab_only = true
}

local function provider_messages(messages)
    local result = {}
    for index, message in ipairs(messages) do
        local copied = {}
        for key, value in pairs(message) do
            if key ~= "tool_calls" and key ~= "content" then
                copied[key] = value
            end
        end
        local texts = {}
        local images = {}
        local thinking = {}
        for _, part in ipairs(Content.parts(message.content) or {}) do
            if part.type == "text" then
                texts[#texts + 1] = part.text
            elseif part.type == "image" then
                if part.data == nil then
                    Content.unsupported(
                        "ollama", "image",
                        "only inline base64 images are representable")
                end
                images[#images + 1] = part.data
            elseif part.type == "reasoning" then
                Content.validate_reasoning_target(part, "ollama")
                if part.provider_state ~= nil then
                    Content.unsupported(
                        "ollama", "reasoning",
                        "provider state cannot be represented")
                end
                thinking[#thinking + 1] = part.text or ""
            else
                Content.unsupported("ollama", part.type)
            end
        end
        if Content.parts(message.content) then
            copied.content = table.concat(texts)
        else
            -- Structured tool-result JSON passes through as before.
            copied.content = message.content
        end
        if #images > 0 then
            copied.images = images
        end
        if #thinking > 0 then
            copied.thinking = table.concat(thinking)
        end
        if type(message.tool_calls) == "table" then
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
        end
        result[index] = copied
    end
    return result
end

local function build_payload(model, messages, options, stream)
    if options.options ~= nil and type(options.options) ~= "table" then
        error("Ollama generation options must be a table", 3)
    end
    for name in pairs(options.options or {}) do
        if not GENERATION_OPTIONS[name] then
            error("Ollama chat does not support generation option: "
                .. tostring(name), 3)
        end
    end

    local payload = {
        model = model,
        messages = provider_messages(messages),
        stream = stream
    }

    -- Provider-neutral options go into the Ollama `options` sub-table.
    local generation_options = {}
    for name, value in pairs(options) do
        if Contract.chat_option_names()[name] then
            generation_options[name] = value
        end
    end
    for name, value in pairs(options.options or {}) do
        generation_options[name] = value
    end
    if next(generation_options) ~= nil then
        payload.options = generation_options
    end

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
    config.supported_content_types = {
        text = true,
        image = true,
        reasoning = true
    }
    config.service_option_allowlist = SERVICE_OPTION_ALLOWLIST
    -- Payload fields, not generation options: they stay at the top level
    -- of the provider call in plain chat and in the tool loop alike.
    config.top_level_options = {
        format = true,
        keep_alive = true,
        think = true
    }
    config.supported_chat_options = {
        temperature = true,
        top_p = true,
        seed = true,
        stop = true,
        num_predict = true,
        top_k = true,
    }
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
        error("Ollama chat does not accept stream=true; use chat_stream", 2)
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
    Ollama.post_json_async(
        self,
        "/api/show",
        { model = self.model },
        options,
        "Ollama chat readiness check"
    )
    return true
end

return OllamaChat
