local Anthropic = require("aither.providers.anthropic.common")
local Content = require("aither.core.chat.content")
local ChatResponse = require("aither.providers.anthropic.chat_response")
local ChatStream = require("aither.providers.anthropic.chat_stream")
local ProviderTools = require("aither.providers.commons.tools")
local Validation = require("aither.utils.validation")

local AnthropicChat = {}
AnthropicChat.__index = AnthropicChat

local SERVICE_OPTION_ALLOWLIST = {
    max_output_tokens = true,
    max_tokens = true
}

local GENERATION_OPTIONS = {
    max_output_tokens = true,
    max_tokens = true,
    thinking = true
}

local function user_blocks(message)
    local blocks = {}
    for _, part in ipairs(Content.parts(message.content) or {}) do
        if part.type == "text" then
            if part.text ~= "" then
                blocks[#blocks + 1] = { type = "text", text = part.text }
            end
        elseif part.type == "image" then
            if part.data ~= nil then
                blocks[#blocks + 1] = {
                    type = "image",
                    source = {
                        type = "base64",
                        media_type = part.media_type,
                        data = part.data
                    }
                }
            else
                blocks[#blocks + 1] = {
                    type = "image",
                    source = { type = "url", url = part.url }
                }
            end
        else
            Content.unsupported("anthropic", part.type)
        end
    end
    return blocks
end

local function assistant_blocks(message)
    local blocks = {}
    for _, part in ipairs(Content.parts(message.content) or {}) do
        if part.type == "text" then
            if part.text ~= "" then
                blocks[#blocks + 1] = { type = "text", text = part.text }
            end
        elseif part.type == "reasoning" then
            -- Thinking blocks must return to Anthropic unmodified,
            -- signature included, or a tool flow cannot continue.
            Content.validate_reasoning_target(part, "anthropic")
            local state = part.provider_state or {}
            if state.redacted_data ~= nil then
                blocks[#blocks + 1] = {
                    type = "redacted_thinking",
                    data = state.redacted_data
                }
            elseif type(state.signature) == "string" then
                blocks[#blocks + 1] = {
                    type = "thinking",
                    thinking = part.text or "",
                    signature = state.signature
                }
            else
                Content.unsupported(
                    "anthropic", "reasoning",
                    "thinking blocks require their provider signature")
            end
        else
            Content.unsupported("anthropic", part.type)
        end
    end
    return blocks
end

local function build_messages(messages)
    local system = {}
    local result = {}

    for _, message in ipairs(messages) do
        if message.role == "system" then
            if Content.has_non_text(message.content) then
                Content.unsupported(
                    "anthropic", "image", "system messages are text-only")
            end
            system[#system + 1] = Content.text_of(message.content)
        elseif message.role == "tool" then
            if type(message.tool_call_id) ~= "string" or message.tool_call_id == "" then
                error("Anthropic tool results require a tool_call_id", 3)
            end
            result[#result + 1] = {
                role = "user",
                content = {
                    {
                        type = "tool_result",
                        tool_use_id = message.tool_call_id,
                        content = ProviderTools.output(
                            message.content,
                            "Anthropic",
                            "tool results"
                        )
                    }
                }
            }
        elseif message.role == "assistant"
            and type(message.content) == "string"
            and type(message.tool_calls) ~= "table" then
            result[#result + 1] = {
                role = "assistant",
                content = message.content
            }
        elseif message.role == "assistant" then
            local content = assistant_blocks(message)
            if type(message.tool_calls) == "table" then
                for _, call in ipairs(message.tool_calls) do
                    ProviderTools.validate_call(call, "Anthropic")
                    content[#content + 1] = {
                        type = "tool_use",
                        id = call.id,
                        name = call.name,
                        input = call.arguments
                    }
                end
            end
            if #content == 0 then
                content[1] = { type = "text", text = "" }
            end
            result[#result + 1] = {
                role = "assistant",
                content = content
            }
        elseif message.role == "user" then
            if type(message.content) == "string" then
                result[#result + 1] = {
                    role = "user",
                    content = message.content
                }
            else
                local blocks = user_blocks(message)
                result[#result + 1] = {
                    role = "user",
                    content = #blocks > 0 and blocks or ""
                }
            end
        else
            error("Anthropic chat does not support message role: "
                .. tostring(message.role), 3)
        end
    end

    if #result == 0 then
        error("Anthropic Messages API requires a non-system message", 3)
    end
    return result, #system > 0 and table.concat(system, "\n\n") or nil
end

local function response_tools(tools)
    local result = {}
    local definitions = ProviderTools.normalize_function_definitions(
        tools,
        "Anthropic"
    )
    if definitions == nil then
        return nil
    end
    for index, definition in ipairs(definitions) do
        result[index] = {
            name = definition.name,
            description = definition.description,
            input_schema = definition.parameters
        }
    end
    return result
end

local function build_payload(self, messages, options, stream)
    local api_messages, system = build_messages(messages)
    local payload = {
        model = self.model,
        max_tokens = self.max_tokens,
        messages = api_messages,
        stream = stream
    }

    if system then
        payload.system = system
    end
    if options.tools ~= nil then
        payload.tools = response_tools(options.tools)
    end
    if options.response_format ~= nil then
        if type(options.response_format) ~= "table"
            or type(options.response_format.schema) ~= "table" then
            error("Anthropic response_format must contain a JSON Schema", 3)
        end
        payload.output_config = {
            format = {
                type = "json_schema",
                schema = options.response_format.schema
            }
        }
    end
    if options.options ~= nil and type(options.options) ~= "table" then
        error("Anthropic generation options must be a table", 3)
    end
    for name in pairs(options.options or {}) do
        if not GENERATION_OPTIONS[name] then
            error("Anthropic chat does not support generation option: "
                .. tostring(name), 3)
        end
    end
    -- The provider-neutral max_output_tokens and the Anthropic
    -- max_tokens name the same Messages API field. Either may be
    -- passed at the top level or nested under options (the service
    -- form), but differing values are a conflict, never a silent
    -- precedence pick.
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
                error("Anthropic max_output_tokens and max_tokens "
                    .. "conflict: pass one output token limit, or the "
                    .. "same value for both", 3)
            end
            limit = candidate
        end
    end
    if limit ~= nil then
        payload.max_tokens = limit
    end
    -- Canonical placement is the top level (declared in
    -- top_level_options); the nested form stays accepted for direct
    -- provider calls.
    if options.thinking ~= nil then
        payload.thinking = options.thinking
    elseif options.options and options.options.thinking ~= nil then
        payload.thinking = options.options.thinking
    end
    if not Validation.is_positive_integer(payload.max_tokens) then
        error("Anthropic max_tokens must be a positive integer", 3)
    end
    return payload
end

function AnthropicChat.new(options)
    local config = Anthropic.configure(options, "Anthropic chat provider")
    local max_tokens = options.max_tokens
    if max_tokens == nil then
        max_tokens = 1024
    end
    if not Validation.is_positive_integer(max_tokens) then
        error("Anthropic max_tokens must be a positive integer", 2)
    end
    config.max_tokens = max_tokens
    config.supports_worker_transport = true
    config.supports_tools = true
    config.supports_structured_output = true
    config.supported_content_types = {
        text = true,
        image = true,
        reasoning = true
    }
    config.service_option_allowlist = SERVICE_OPTION_ALLOWLIST
    config.top_level_options = {
        max_tokens = true,
        thinking = true
    }
    config.supported_chat_options = {
        max_output_tokens = true,
    }
    return setmetatable(config, AnthropicChat)
end

function AnthropicChat:chat(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    if options.stream == true then
        error("Anthropic chat does not accept stream=true; use chat_stream", 2)
    end
    local response = Anthropic.request_json(
        self,
        "POST",
        "/v1/messages",
        build_payload(self, messages, options, false),
        options,
        "Anthropic chat provider"
    )
    return ChatResponse.normalize(response, self.model)
end

function AnthropicChat:chat_stream(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    local response = Anthropic.open_stream(
        self,
        "/v1/messages",
        build_payload(self, messages, options, true),
        options,
        "Anthropic chat provider"
    )
    return ChatStream.new(response, self.model)
end

function AnthropicChat:ready_async(options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat readiness options must be a table", 2)
    end
    return Anthropic.model_ready(
        self,
        self.model,
        "/v1/models/" .. Anthropic.url_component(self.model),
        options,
        "Anthropic chat readiness check"
    )
end

return AnthropicChat
