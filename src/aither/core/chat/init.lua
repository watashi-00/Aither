local Content = require("aither.core.chat.content")
local Contract = require("aither.core.chat.contract")
local ChatStream = require("aither.core.chat.stream")

local Chat = {}

---@param config AitherConfig|AitherChatConfig
---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatResponse
function Chat.complete(config, messages, options)
    Contract.validate_messages(messages)

    local provider = config.chat_provider
    if not provider then
        error("No chat provider is configured", 2)
    end
    Content.validate_provider_support(provider, messages)

    local response = provider:chat(
        messages,
        Contract.copy_options(options, config.timeout)
    )
    return Contract.validate_response(response)
end

---@param config AitherConfig|AitherChatConfig
---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatStream
function Chat.open_stream(config, messages, options)
    Contract.validate_messages(messages)

    local provider = config.chat_provider
    if not provider then
        error("No chat provider is configured", 2)
    end
    if type(provider.chat_stream) ~= "function" then
        error("Configured chat provider does not support streaming", 2)
    end
    Content.validate_provider_support(provider, messages)

    return ChatStream.new(provider:chat_stream(
        messages,
        Contract.copy_options(options, config.timeout, config.total_timeout)
    ))
end

return Chat
