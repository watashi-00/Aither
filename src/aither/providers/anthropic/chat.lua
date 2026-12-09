local Anthropic = require("aither.providers.anthropic.common")
local ChatResponse = require("aither.providers.anthropic.chat_response")
local ChatStream = require("aither.providers.anthropic.chat_stream")
local ProviderTools = require("aither.providers.commons.tools")
local Validation = require("aither.utils.validation")

local AnthropicChat = {}
AnthropicChat.__index = AnthropicChat

local SERVICE_OPTION_ALLOWLIST = {
    max_tokens = true
}

local GENERATION_OPTIONS = {
    max_tokens = true
}

local function text_content(content, role)
    if type(content) ~= "string" then
        error("Anthropic " .. role .. " messages currently support text content only", 3)
    end
    return content
end

local function build_messages(messages)
    local system = {}
    local result = {}

    for _, message in ipairs(messages) do
        if message.role == "system" then
            system[#system + 1] = text_content(message.content, "system")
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
        elseif message.role == "assistant" and type(message.tool_calls) == "table" then
            local content = {}
            local text = text_content(message.content, "assistant")
            if text ~= "" then
                content[#content + 1] = { type = "text", text = text }
            end
            for _, call in ipairs(message.tool_calls) do
                ProviderTools.validate_call(call, "Anthropic")
                content[#content + 1] = {
                    type = "tool_use",
                    id = call.id,
                    name = call.name,
                    input = call.arguments
                }
            end
            result[#result + 1] = {
                role = "assistant",
                content = content
            }
        elseif message.role == "user" or message.role == "assistant" then
            result[#result + 1] = {
                role = message.role,
                content = text_content(message.content, message.role)
            }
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
    -- Provider-neutral max_tokens lives at the top level of options.
    if options.max_tokens ~= nil then
        payload.max_tokens = options.max_tokens
    end
    if options.options and options.options.max_tokens ~= nil then
        payload.max_tokens = options.options.max_tokens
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
    config.service_option_allowlist = SERVICE_OPTION_ALLOWLIST
    config.supported_chat_options = {
        max_tokens = true,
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
