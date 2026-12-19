local Content = require("aither.core.chat.content")
local JSON = require("aither.codecs.json")
local OpenAI = require("aither.providers.openai.common")
local ChatResponse = require("aither.providers.openai.chat_response")
local ChatStream = require("aither.providers.openai.chat_stream")
local ProviderTools = require("aither.providers.commons.tools")

local OpenAIChat = {}
OpenAIChat.__index = OpenAIChat

local SERVICE_OPTION_ALLOWLIST = {
    temperature = true,
    top_p = true,
    max_output_tokens = true
}

local GENERATION_OPTIONS = {
    temperature = true,
    top_p = true,
    max_output_tokens = true,
    parallel_tool_calls = true,
    tool_choice = true,
    reasoning = true
}

local function input_parts(message)
    local parts = {}
    for _, part in ipairs(Content.parts(message.content) or {}) do
        if part.type == "text" then
            parts[#parts + 1] = { type = "input_text", text = part.text }
        elseif part.type == "image" then
            local image_url = part.url
                or ("data:" .. part.media_type .. ";base64," .. part.data)
            parts[#parts + 1] = {
                type = "input_image",
                image_url = image_url
            }
        else
            Content.unsupported("openai", part.type)
        end
    end
    return parts
end

local function reasoning_item(part)
    Content.validate_reasoning_target(part, "openai")
    local state = part.provider_state or {}
    if state.id == nil and state.encrypted_content == nil then
        Content.unsupported(
            "openai", "reasoning",
            "reasoning items require their provider id or "
                .. "encrypted content")
    end
    local summary = state.summary
    if summary == nil then
        summary = JSON.array({})
        if part.text ~= nil and part.text ~= "" then
            summary[1] = { type = "summary_text", text = part.text }
        end
    end
    return {
        type = "reasoning",
        id = state.id,
        encrypted_content = state.encrypted_content,
        summary = summary
    }
end

local function input_items(messages)
    local result = {}
    for _, message in ipairs(messages) do
        if message.role == "tool" then
            if type(message.tool_call_id) ~= "string" or message.tool_call_id == "" then
                error("OpenAI tool messages require a tool_call_id", 3)
            end
            result[#result + 1] = {
                type = "function_call_output",
                call_id = message.tool_call_id,
                output = ProviderTools.output(
                    message.content,
                    "OpenAI",
                    "tool messages"
                )
            }
        elseif message.role == "assistant" then
            -- Reasoning items precede the assistant text and function
            -- calls they produced, preserving the original order.
            local texts = {}
            for _, part in ipairs(Content.parts(message.content) or {}) do
                if part.type == "reasoning" then
                    if #texts > 0 then
                        result[#result + 1] = {
                            role = "assistant",
                            content = table.concat(texts)
                        }
                        texts = {}
                    end
                    result[#result + 1] = reasoning_item(part)
                elseif part.type == "text" then
                    texts[#texts + 1] = part.text
                else
                    Content.unsupported("openai", part.type)
                end
            end
            local text = table.concat(texts)
            if text ~= "" or type(message.tool_calls) ~= "table" then
                result[#result + 1] = {
                    role = "assistant",
                    content = text
                }
            end
            if type(message.tool_calls) == "table" then
                for _, call in ipairs(message.tool_calls) do
                    ProviderTools.validate_call(call, "OpenAI")
                    result[#result + 1] = {
                        type = "function_call",
                        call_id = call.id,
                        name = call.name,
                        arguments = JSON.encode(call.arguments)
                    }
                end
            end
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
                    content = input_parts(message)
                }
            elseif Content.has_non_text(message.content) then
                Content.unsupported(
                    "openai", "image",
                    message.role .. " messages are text-only")
            else
                result[#result + 1] = {
                    role = message.role,
                    content = Content.text_of(message.content)
                }
            end
        else
            error("OpenAI chat does not support message role: "
                .. tostring(message.role), 3)
        end
    end
    return result
end

local function has_reasoning_state(messages)
    for _, message in ipairs(messages) do
        for _, part in ipairs(Content.parts(message.content) or {}) do
            if part.type == "reasoning" then
                return true
            end
        end
    end
    return false
end

local function response_tools(tools)
    local result = {}
    local definitions = ProviderTools.normalize_function_definitions(tools, "OpenAI")
    if definitions == nil then
        return nil
    end
    for index, definition in ipairs(definitions) do
        result[index] = {
            type = "function",
            name = definition.name,
            description = definition.description,
            parameters = definition.parameters,
            strict = false
        }
    end
    return result
end

local function build_payload(self, messages, options, stream)
    local payload = {
        model = self.model,
        input = input_items(messages),
        stream = stream,
        store = false
    }

    if options.tools ~= nil then
        payload.tools = response_tools(options.tools)
    end
    -- Stateless continuation (store = false) needs the encrypted
    -- reasoning item back from the API to replay it in tool flows.
    if has_reasoning_state(messages)
        or options.reasoning ~= nil
        or (type(options.options) == "table"
            and options.options.reasoning ~= nil) then
        payload.include = { "reasoning.encrypted_content" }
    end
    if options.response_format ~= nil then
        if type(options.response_format) ~= "table"
            or type(options.response_format.schema) ~= "table" then
            error("OpenAI response_format must contain a JSON Schema", 3)
        end
        payload.text = {
            format = {
                type = "json_schema",
                name = "aither_response",
                schema = options.response_format.schema,
                strict = false
            }
        }
    end
    if options.options ~= nil and type(options.options) ~= "table" then
        error("OpenAI generation options must be a table", 3)
    end
    -- Provider-neutral options live at the top level of options.
    if options.temperature ~= nil then
        payload.temperature = options.temperature
    end
    if options.top_p ~= nil then
        payload.top_p = options.top_p
    end
    if options.max_output_tokens ~= nil then
        payload.max_output_tokens = options.max_output_tokens
    end
    if type(options.options) == "table" then
        for name in pairs(options.options) do
            if not GENERATION_OPTIONS[name] then
                error("OpenAI chat does not support generation option: "
                    .. tostring(name), 3)
            end
        end
        for name in pairs(GENERATION_OPTIONS) do
            if options.options[name] ~= nil then
                payload[name] = options.options[name]
            end
        end
    end
    -- Canonical placement is the top level (declared in
    -- top_level_options); nested values above stay accepted for direct
    -- provider calls, and an explicit top-level value wins.
    for _, name in ipairs({
        "reasoning", "parallel_tool_calls", "tool_choice"
    }) do
        if options[name] ~= nil then
            payload[name] = options[name]
        end
    end
    return payload
end

function OpenAIChat.new(options)
    local config = OpenAI.configure(options, "OpenAI chat provider")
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
        reasoning = true,
        parallel_tool_calls = true,
        tool_choice = true
    }
    config.supported_chat_options = {
        temperature = true,
        top_p = true,
        max_output_tokens = true,
    }
    return setmetatable(config, OpenAIChat)
end

function OpenAIChat:chat(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    local response = OpenAI.request_json(
        self,
        "POST",
        "/responses",
        build_payload(self, messages, options, false),
        options,
        "OpenAI chat provider"
    )
    return ChatResponse.normalize(response, self.model)
end

function OpenAIChat:chat_stream(messages, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat options must be a table", 2)
    end
    local response = OpenAI.open_stream(
        self,
        "/responses",
        build_payload(self, messages, options, true),
        options,
        "OpenAI chat provider"
    )
    return ChatStream.new(response, self.model)
end

function OpenAIChat:ready_async(options)
    options = options or {}
    if type(options) ~= "table" then
        error("Chat readiness options must be a table", 2)
    end
    return OpenAI.model_ready(
        self,
        self.model,
        "/models/" .. OpenAI.url_component(self.model),
        options,
        "OpenAI chat readiness check"
    )
end

return OpenAIChat
