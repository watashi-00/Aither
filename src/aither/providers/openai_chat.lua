local JSON = require("aither.codecs.json")
local OpenAI = require("aither.providers.openai.common")
local ChatResponse = require("aither.providers.openai.chat_response")
local ChatStream = require("aither.providers.openai.chat_stream")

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
    tool_choice = true
}

local function input_items(messages)
    local result = {}
    for _, message in ipairs(messages) do
        if message.role == "tool" then
            if type(message.tool_call_id) ~= "string" or message.tool_call_id == "" then
                error("OpenAI tool messages require a tool_call_id", 3)
            end
            local output = message.content
            if type(output) == "table" then
                output = JSON.encode(output)
            elseif type(output) ~= "string" then
                error("OpenAI tool messages require string or JSON content", 3)
            end
            result[#result + 1] = {
                type = "function_call_output",
                call_id = message.tool_call_id,
                output = output
            }
        elseif message.role == "assistant" and type(message.tool_calls) == "table" then
            if type(message.content) ~= "string" then
                error("OpenAI chat currently supports text message content only", 3)
            end
            if message.content ~= "" then
                result[#result + 1] = {
                    role = "assistant",
                    content = message.content
                }
            end
            for _, call in ipairs(message.tool_calls) do
                if type(call.id) ~= "string" or call.id == ""
                    or type(call.name) ~= "string" or call.name == ""
                    or type(call.arguments) ~= "table" then
                    error("OpenAI assistant messages contain an invalid tool call", 3)
                end
                result[#result + 1] = {
                    type = "function_call",
                    call_id = call.id,
                    name = call.name,
                    arguments = JSON.encode(call.arguments)
                }
            end
        elseif message.role == "system"
            or message.role == "developer"
            or message.role == "user"
            or message.role == "assistant" then
            if type(message.content) ~= "string" then
                error("OpenAI chat currently supports text message content only", 3)
            end
            result[#result + 1] = {
                role = message.role,
                content = message.content
            }
        else
            error("OpenAI chat does not support message role: "
                .. tostring(message.role), 3)
        end
    end
    return result
end

local function response_tools(tools)
    if tools == nil then
        return nil
    end
    if type(tools) ~= "table" then
        error("OpenAI chat tools must be an array", 3)
    end

    local result = {}
    for index, tool in ipairs(tools) do
        if type(tool) ~= "table"
            or type(tool["function"]) ~= "table"
            or type(tool["function"].name) ~= "string"
            or type(tool["function"].parameters) ~= "table" then
            error("OpenAI chat received an invalid function tool", 3)
        end
        result[index] = {
            type = "function",
            name = tool["function"].name,
            description = tool["function"].description or "",
            parameters = tool["function"].parameters,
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
    return payload
end

function OpenAIChat.new(options)
    local config = OpenAI.configure(options, "OpenAI chat provider")
    config.supports_worker_transport = true
    config.supports_tools = true
    config.supports_structured_output = true
    config.service_option_allowlist = SERVICE_OPTION_ALLOWLIST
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
