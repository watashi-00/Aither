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
    max_tokens = true,
    seed = true,
    stop = true,
    parallel_tool_calls = true,
    tool_choice = true
}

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
        elseif message.role == "assistant"
            and type(message.tool_calls) == "table" then
            if type(message.content) ~= "string" then
                error(PROVIDER .. " chat currently supports text message content only", 3)
            end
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
            result[#result + 1] = {
                role = "assistant",
                content = message.content,
                tool_calls = tool_calls
            }
        elseif message.role == "system"
            or message.role == "developer"
            or message.role == "user"
            or message.role == "assistant" then
            if type(message.content) ~= "string" then
                error(PROVIDER .. " chat currently supports text message content only", 3)
            end
            result[#result + 1] = {
                role = message.role,
                content = message.content
            }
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
    if options.max_output_tokens ~= nil then
        payload.max_tokens = options.max_output_tokens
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
            if options.options[name] ~= nil then
                payload[name] = options.options[name]
            end
        end
    end
    return payload
end

function CompatibleChat.new(options)
    local config = Compatible.configure(options, PROVIDER .. " chat provider")
    config.supports_worker_transport = true
    config.supports_tools = true
    config.supports_structured_output = true
    config.service_option_allowlist = SERVICE_OPTION_ALLOWLIST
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
