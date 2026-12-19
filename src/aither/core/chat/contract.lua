local Contract = {}
local Content = require("aither.core.chat.content")
local Validation = require("aither.utils.validation")

local VALID_ROLES = {
    system = true,
    user = true,
    assistant = true,
    tool = true
}

function Contract.validate_messages(messages)
    if type(messages) ~= "table" then
        error("Chat messages must be a non-empty array", 3)
    end

    local is_dense, count = Validation.is_dense_array(messages)
    if not is_dense then
        error("Chat messages must be a dense array", 3)
    end
    if count == 0 then
        error("Chat messages must be a non-empty array", 3)
    end

    for index = 1, count do
        local message = messages[index]
        if type(message) ~= "table" then
            error("Chat message at index " .. index .. " must be a table", 3)
        end
        if not VALID_ROLES[message.role] then
            error("Chat message at index " .. index .. " has an invalid role", 3)
        end
        Content.validate(
            message.content,
            message.role,
            "Chat message at index " .. index .. " content")
    end
end

-- Provider-neutral chat option names. These are the only options the Runtime
-- validates cross-provider. Anything else is provider-specific: generation
-- options live under the `options` sub-table (see each provider's
-- GENERATION_OPTIONS), while options a provider declares in
-- `top_level_options` stay at the top level of the provider call.
local CHAT_OPTION_NAMES = {
    temperature = true,
    top_p = true,
    max_output_tokens = true,
    seed = true,
    stop = true,
}

--- Return the set of provider-neutral chat option names.
---@return table<string, true>
function Contract.chat_option_names()
    return CHAT_OPTION_NAMES
end

--- Split chat options into provider-neutral and provider-specific groups.
--
-- Neutral options (temperature, top_p, ...) are validated against the
-- provider's declared support. Provider-specific options are placed by
-- provider_call_options according to the provider's declaration.
--
---@param options table? Raw chat options from the caller.
---@return table neutral Provider-neutral options (may be empty).
---@return table provider Provider-specific options (may be empty).
function Contract.normalize_chat_options(options)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end

    local neutral = {}
    local provider = {}
    for key, value in pairs(options) do
        if CHAT_OPTION_NAMES[key] then
            neutral[key] = value
        else
            provider[key] = value
        end
    end
    return neutral, provider
end

-- Keys the Runtime itself owns on a provider call. They always stay at the
-- top level and are never treated as generation options.
local RUNTIME_OPTION_NAMES = {
    response_format = true,
    max_repairs = true,
    tools = true,
    on_retry = true,
    timeout = true,
    total_timeout = true,
    stream = true
}

--- Build the options table handed to a chat provider.
--
-- One placement rule for plain chat, streaming, the tool loop, and agent
-- runs, so an option cannot work until a tool appears and then break:
-- neutral options and Runtime-owned keys stay at the top level,
-- provider-specific options the provider declares in `top_level_options`
-- (Ollama `think` / `keep_alive`, Anthropic `thinking`, OpenAI
-- `reasoning`, ...) stay at the top level, and every other
-- provider-specific option goes under the `options` generation
-- sub-table. Callers may pass provider-specific options at the top level
-- or inside `options`; declared top-level options are hoisted out of
-- `options`, and an explicit top-level value wins over a nested one.
--
---@param provider table The configured chat provider.
---@param options table? Raw chat options from the caller.
---@return table provider_options Options for the provider call.
function Contract.provider_call_options(provider, options)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end
    local nested = options.options
    if nested ~= nil and type(nested) ~= "table" then
        error("Chat generation options must be a table", 3)
    end
    local top_level = type(provider) == "table"
        and provider.top_level_options or nil
    if top_level ~= nil and type(top_level) ~= "table" then
        error("Provider top_level_options must be a table", 3)
    end

    local call_options = {}
    local generation = {}
    local function place(key, value, from_nested)
        -- Nested generation options stay nested, except declared
        -- top-level options, which are hoisted so the documented nested
        -- form (options.thinking) and the top-level form (think) land in
        -- the same place. Top-level neutral, Runtime-owned, internal,
        -- and declared options stay at the top level.
        local hoist = top_level and top_level[key] == true
        if hoist
            or (not from_nested and (CHAT_OPTION_NAMES[key]
                or RUNTIME_OPTION_NAMES[key]
                or (type(key) == "string"
                    and key:sub(1, 8) == "_aither_"))) then
            call_options[key] = value
        else
            generation[key] = value
        end
    end
    -- Nested first so an explicit top-level value wins on duplicates.
    for key, value in pairs(nested or {}) do
        place(key, value, true)
    end
    for key, value in pairs(options) do
        if key ~= "options" then
            place(key, value, false)
        end
    end
    if next(generation) ~= nil then
        call_options.options = generation
    end
    return call_options
end

--- Validate that the provider supports every neutral chat option.
--
-- Providers declare which neutral options they support via
-- `config.supported_chat_options` (a table mapping option name to true).
-- Unsupported neutral options are reported explicitly rather than silently
-- ignored.
--
---@param provider table The configured chat provider.
---@param neutral table Provider-neutral options to validate.
function Contract.validate_chat_option_support(provider, neutral)
    local supported = provider.supported_chat_options
    -- If the provider declares no supported_chat_options at all, skip
    -- validation to preserve compatibility with providers that have not yet
    -- opted into the explicit declaration. An explicitly empty table means
    -- the provider supports no neutral options.
    if type(supported) ~= "table" then
        return
    end
    for name in pairs(neutral) do
        if supported[name] ~= true then
            error(
                "Unsupported chat option: " .. tostring(name)
                    .. " is not supported by provider " .. tostring(provider.model or "unknown"),
                3
            )
        end
    end
end

function Contract.copy_options(options, timeout, total_timeout)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("Chat options must be a table", 3)
    end

    local provider_options = {}
    for key, value in pairs(options) do
        provider_options[key] = value
    end
    if provider_options.timeout == nil then
        provider_options.timeout = timeout
    end
    if provider_options.total_timeout == nil then
        provider_options.total_timeout = total_timeout or timeout
    end
    return provider_options
end

function Contract.validate_response(response)
    if type(response) ~= "table" or type(response.message) ~= "table" then
        error("Chat provider must return a response with an assistant message", 3)
    end
    if response.message.role ~= "assistant" then
        error("Chat provider returned an invalid assistant message", 3)
    end
    -- Text-only responses keep plain string content; typed parts carry
    -- reasoning or media. Either way the parts must validate, so a
    -- provider cannot smuggle untyped structured content to hosts.
    local content_ok, content_error = pcall(
        Content.validate,
        response.message.content,
        "assistant",
        "Chat provider response content")
    if not content_ok then
        error(content_error, 0)
    end
    if not Validation.is_non_empty_string(response.model) then
        error("Chat provider must return a non-empty model name", 3)
    end
    if response.finish_reason ~= nil and type(response.finish_reason) ~= "string" then
        error("Chat provider returned an invalid finish reason", 3)
    end
    if response.tool_calls ~= nil then
        error("Chat provider returned tool calls outside the assistant message", 3)
    end
    local tool_calls = response.message.tool_calls
    if tool_calls ~= nil then
        if type(tool_calls) ~= "table" then
            error("Chat provider returned invalid tool calls", 3)
        end
        local is_dense = Validation.is_dense_array(tool_calls)
        if not is_dense then
            error("Chat provider returned invalid tool calls", 3)
        end
        local seen_call_ids = {}
        for index, call in ipairs(tool_calls) do
            if type(call) ~= "table"
                or not Validation.is_non_empty_string(call.id)
                or not Validation.is_non_empty_string(call.name)
                or type(call.arguments) ~= "table" then
                error("Chat provider returned invalid tool call at index " .. index, 3)
            end
            if seen_call_ids[call.id] then
                error(
                    "Chat provider returned duplicate tool call id '"
                        .. call.id .. "'",
                    3
                )
            end
            seen_call_ids[call.id] = true
        end
    end

    if response.usage ~= nil then
        if type(response.usage) ~= "table" then
            error("Chat provider returned invalid token usage", 3)
        end
        for _, name in ipairs({ "prompt_tokens", "completion_tokens", "total_tokens" }) do
            local value = response.usage[name]
            if value ~= nil and not Validation.is_non_negative_integer(value) then
                error("Chat provider returned invalid " .. name, 3)
            end
        end
    end

    return response
end

return Contract
