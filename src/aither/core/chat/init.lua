local Contract = require("aither.core.chat.contract")
local ChatStream = require("aither.core.chat.stream")

local Chat = {}

---@class AitherChatConfig
---@field chat_provider AitherChatProvider?
---@field timeout number
---@field total_timeout number?

---@param config AitherChatConfig
---@param messages AitherChatMessage[]
---@param options table?
---@return AitherChatResponse
function Chat.complete(config, messages, options)
    Contract.validate_messages(messages)

    local provider = config.chat_provider
    if not provider then
        error("No chat provider is configured", 2)
    end

    local response = provider:chat(
        messages,
        Contract.copy_options(options, config.timeout)
    )
    return Contract.validate_response(response)
end

---@param config AitherChatConfig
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

    return ChatStream.new(provider:chat_stream(
        messages,
        Contract.copy_options(options, config.timeout, config.total_timeout)
    ))
end

return Chat
