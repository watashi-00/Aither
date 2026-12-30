local Content = require("aither.core.chat.content")
local Contract = require("aither.core.chat.contract")
local ChatStream = require("aither.core.chat.stream")
local Cancellation = require("aither.transport.cancellation")

local Chat = {}

local function provider_name(provider)
    return provider.provider_name or provider.model or "chat"
end

---@param config AitherConfig|AitherChatConfig
---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatResponse
-- The validated flag is internal: the tool loop validates messages
-- and provider support once in start_state, and the plain path it
-- falls back to must not pay for the same validation again.
function Chat.complete(config, messages, options, validated)
    if not validated then
        Contract.validate_messages(messages)
    end

    local provider = config.chat_provider
    if not provider then
        error("No chat provider is configured", 2)
    end
    if not validated then
        Content.validate_provider_support(provider, messages)
    end

    local call_options = Cancellation.with_predicate(
        Contract.copy_options(options, config.timeout))
    -- A custom provider that ignores its options cannot be interrupted
    -- mid-call; the boundary checks keep a cancelled or over-deadline
    -- call from handing back a silent late success.
    Cancellation.check(call_options, provider_name(provider))
    local started_ms = Cancellation.now_ms(call_options)
    local response = provider:chat(messages, call_options)
    Cancellation.check_boundary(
        call_options, provider_name(provider), started_ms)
    return Contract.validate_response(response)
end

---@param config AitherConfig|AitherChatConfig
---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatStream
function Chat.open_stream(config, messages, options, validated)
    if not validated then
        Contract.validate_messages(messages)
    end

    local provider = config.chat_provider
    if not provider then
        error("No chat provider is configured", 2)
    end
    if type(provider.chat_stream) ~= "function" then
        error("Configured chat provider does not support streaming", 2)
    end
    if not validated then
        Content.validate_provider_support(provider, messages)
    end

    local call_options = Cancellation.with_predicate(Contract.copy_options(
        options, config.timeout, config.total_timeout))
    Cancellation.check(call_options, provider_name(provider))
    local started_ms = Cancellation.now_ms(call_options)
    local source = provider:chat_stream(messages, call_options)
    local ok, stream = pcall(
        ChatStream.new, source, call_options, provider_name(provider),
        started_ms)
    if not ok then
        if type(source) == "table" and type(source.close) == "function" then
            pcall(function()
                source:close()
            end)
        end
        error(stream, 0)
    end
    -- Cancellation or the deadline landing while the provider opened
    -- the stream closes it instead of delivering its first event.
    local boundary_ok, boundary_error = pcall(function()
        Cancellation.check_boundary(
            call_options, provider_name(provider), started_ms)
    end)
    if not boundary_ok then
        pcall(function()
            stream:close()
        end)
        error(boundary_error, 0)
    end
    return stream
end

return Chat
