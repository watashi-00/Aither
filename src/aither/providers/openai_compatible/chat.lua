local Content = require("aither.core.chat.content")
local JSON = require("aither.codecs.json")
local Compatible = require("aither.providers.openai_compatible.common")
local ChatResponse = require("aither.providers.openai_compatible.chat_response")
local ChatStream = require("aither.providers.openai_compatible.chat_stream")
local ProviderTools = require("aither.providers.commons.tools")

local CompatibleChat = {}
CompatibleChat.__index = CompatibleChat

local PROVIDER = "OpenAI-compatible"

local SERVICE_OPTION_ALLOWLIST = {
    temperature = true,
    top_p = true,
    max_output_tokens = true
}

local GENERATION_OPTIONS = {
    temperature = true,
    top_p = true,
    max_output_tokens = true,
    max_tokens = true,
    seed = true,
    stop = true,
    parallel_tool_calls = true,
    tool_choice = true,
    reasoning_effort = true
}

local AUDIO_FORMATS = {
    ["audio/wav"] = "wav",
    ["audio/x-wav"] = "wav",
    ["audio/mpeg"] = "mp3",
    ["audio/mp3"] = "mp3"
}

local function user_parts(message)
    local parts = {}
    for _, part in ipairs(Content.parts(message.content) or {}) do
        if part.type == "text" then
            parts[#parts + 1] = { type = "text", text = part.text }
        elseif part.type == "image" then
            local url = part.url
                or ("data:" .. part.media_type .. ";base64," .. part.data)
            parts[#parts + 1] = {
                type = "image_url",
                image_url = { url = url }
            }
        elseif part.type == "audio" then
            local format = AUDIO_FORMATS[part.media_type]
            if not format then
                Content.unsupported(
                    "openai_compatible", "audio",
                    "only wav and mp3 audio are representable")
            end
            parts[#parts + 1] = {
                type = "input_audio",
                input_audio = { data = part.data, format = format }
            }
        else
            Content.unsupported("openai_compatible", part.type)
        end
    end
    return parts
end

local function assistant_message(message)
    local texts = {}
    local reasoning = {}
    for _, part in ipairs(Content.parts(message.content) or {}) do
        if part.type == "text" then
            texts[#texts + 1] = part.text
        elseif part.type == "reasoning" then
            Content.validate_reasoning_target(part, "openai_compatible")
            if part.provider_state ~= nil then
                Content.unsupported(
                    "openai_compatible", "reasoning",
                    "provider state cannot be represented")
            end
            reasoning[#reasoning + 1] = part.text or ""
        else
            Content.unsupported("openai_compatible", part.type)
        end
    end
    local result = {
        role = "assistant",
        content = table.concat(texts)
    }
    if #reasoning > 0 then
        result.reasoning_content = table.concat(reasoning)
    end
    if type(message.tool_calls) == "table" then
        local tool_calls = {}
        for index, call in ipairs(message.tool_calls) do
            ProviderTools.validate_call(call, PROVIDER)
            tool_calls[index] = {
                id = call.id,
                type = "function",
                ["function"] = {
                    name = call.name,
                    arguments = JSON.encode(call.arguments)
                }
            }
        end
        result.tool_calls = tool_calls
    end
    return result
end

local function input_messages(messages)
    local result = {}
    for _, message in ipairs(messages) do
        if message.role == "tool" then
            if type(message.tool_call_id) ~= "string"
                or message.tool_call_id == "" then
                error(PROVIDER .. " tool messages require a tool_call_id", 3)
            end
            result[#result + 1] = {
                role = "tool",
                tool_call_id = message.tool_call_id,
                content = ProviderTools.output(
                    message.content,
                    PROVIDER,
                    "tool messages"
                )
            }
        elseif message.role == "assistant" then
            result[#result + 1] = assistant_message(message)
        elseif message.role == "system"
            or message.role == "developer"
            or message.role == "user" then
            if type(message.content) == "string" then
                result[#result + 1] = {
                    role = message.role,
                    content = message.content
                }
            elseif message.role == "user" then
                result[#result + 1] = {
                    role = "user",
                    content = user_parts(message)
                }
            elseif Content.has_non_text(message.content) then
                Content.unsupported(
                    "openai_compatible", "image",
                    message.role .. " messages are text-only")
            else
                result[#result + 1] = {
                    role = message.role,
                    content = Content.text_of(message.content)
                }
            end
        else
            error(PROVIDER .. " chat does not support message role: "
                .. tostring(message.role), 3)
        end
    end
    return result
end

local function chat_tools(tools)
    local definitions = ProviderTools.normalize_function_definitions(tools, PROVIDER)
    if definitions == nil then
        return nil
    end
    local result = {}
    for index, definition in ipairs(definitions) do
        result[index] = {
            type = "function",
            ["function"] = {
                name = definition.name,
                description = definition.description,
                parameters = definition.parameters
            }
        }
    end
    return result
end

local function build_payload(self, messages, options, stream)
    local payload = {
        model = self.model,
        messages = input_messages(messages),
        stream = stream
    }
    if stream then
        -- Ask for the final usage chunk; servers that do not support
        -- stream_options may reject it, which fails explicitly.
        payload.stream_options = { include_usage = true }
    end
    if options.tools ~= nil then
        payload.tools = chat_tools(options.tools)
    end
    if options.response_format ~= nil then
        if type(options.response_format) ~= "table"
            or type(options.response_format.schema) ~= "table" then
            error(PROVIDER .. " response_format must contain a JSON Schema", 3)
        end
        payload.response_format = {
            type = "json_schema",
            json_schema = {
                name = "aither_response",
                schema = options.response_format.schema,
                strict = false
            }
        }
    end
    if options.options ~= nil and type(options.options) ~= "table" then
        error(PROVIDER .. " generation options must be a table", 3)
    end
    -- Provider-neutral options live at the top level of options.
    if options.temperature ~= nil then
        payload.temperature = options.temperature
    end
    if options.top_p ~= nil then
        payload.top_p = options.top_p
    end
    if options.seed ~= nil then
        payload.seed = options.seed
    end
    if options.stop ~= nil then
        payload.stop = options.stop
    end
    if type(options.options) == "table" then
        for name in pairs(options.options) do
            if not GENERATION_OPTIONS[name] then
                error(PROVIDER .. " chat does not support generation option: "
                    .. tostring(name), 3)
            end
        end
        for name in pairs(GENERATION_OPTIONS) do
            -- max_output_tokens is resolved below: it names the same
            -- Chat Completions field as max_tokens, so it must not be
            -- copied into the payload under its neutral name.
            if name ~= "max_output_tokens"
                and options.options[name] ~= nil then
                payload[name] = options.options[name]
            end
        end
    end
    -- Canonical placement is the top level (declared in
    -- top_level_options); nested values above stay accepted for direct
    -- provider calls, and an explicit top-level value wins.
    for _, name in ipairs({
        "max_tokens", "reasoning_effort", "parallel_tool_calls",
        "tool_choice"
    }) do
        if options[name] ~= nil then
            payload[name] = options[name]
        end
    end
    -- The provider-neutral max_output_tokens and the provider-specific
    -- max_tokens name the same field. Either may be passed at the top
    -- level or nested under options (the service form), but differing
    -- values are a conflict, never a silent precedence pick.
    local nested = options.options or {}
    local limit
    for _, candidate in ipairs({
        { value = options.max_output_tokens },
        { value = nested.max_output_tokens },
        { value = options.max_tokens },
        { value = nested.max_tokens }
    }) do
        candidate = candidate.value
        if candidate ~= nil then
            if limit ~= nil and candidate ~= limit then
                error(PROVIDER .. " max_output_tokens and max_tokens "
                    .. "conflict: pass one output token limit, or the "
                    .. "same value for both", 3)
            end
            limit = candidate
        end
    end
    if limit ~= nil then
        payload.max_tokens = limit
    end
    return payload
end

function CompatibleChat.new(options)
    local config = Compatible.configure(options, PROVIDER .. " chat provider")
    config.supports_worker_transport = true
    config.supports_tools = true
    config.supports_structured_output = true
    config.supported_content_types = {
        text = true,
        image = true,
        audio = true,
        reasoning = true
    }
    config.service_option_allowlist = SERVICE_OPTION_ALLOWLIST
    config.top_level_options = {
        max_tokens = true,
        reasoning_effort = true,
        parallel_tool_calls = true,
        tool_choice = true
    }
    config.supported_chat_options = {
        temperature = true,
        top_p = true,
        max_output_tokens = true,
        seed = true,
        stop = true
    }
    return setmetatable(config, CompatibleChat)
end

function CompatibleChat:chat(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    local response = Compatible.request_json(
        self,
        "POST",
        "/chat/completions",
        build_payload(self, messages, options, false),
        options,
        PROVIDER .. " chat provider"
    )
    return ChatResponse.normalize(response, self.model)
end

function CompatibleChat:chat_stream(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    local response = Compatible.open_stream(
        self,
        "/chat/completions",
        build_payload(self, messages, options, true),
        options,
        PROVIDER .. " chat provider"
    )
    return ChatStream.new(response, self.model)
end

function CompatibleChat:ready_async(options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat readiness options must be a table", 2)
    end
    return Compatible.model_ready(
        self,
        self.model,
        "/models/" .. Compatible.url_component(self.model),
        options,
        PROVIDER .. " chat readiness check"
    )
end

return CompatibleChat
