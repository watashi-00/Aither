local ChatCommon = require("aither.service.handlers.chat_common")
local Utils = require("aither.service.utils")

local Chat = {}

function Chat.new(runtime, metrics)
    return function(request, transport)
        local provider = runtime.config.chat_provider
        if not provider then
            ChatCommon.record_operation(metrics, "/v1/chat", "error")
            return Utils.error_response(
                503,
                "chat_not_configured",
                "No chat provider is configured"
            )
        end

        local messages, options, validation_error =
            ChatCommon.validate_request(request, provider.service_option_allowlist)
        if not messages then
            return Utils.error_response(400, "invalid_request", validation_error)
        end

        local stream
        local ok, response = xpcall(function()
            stream = ChatCommon.open_stream(runtime, messages, options, transport)
            while true do
                local event = stream:next()
                if event == nil then
                    error("Chat provider stream ended before completion", 2)
                end
                if event.type == "completed" then
                    return ChatCommon.public_response(event.response)
                end
            end
        end, ChatCommon.traceback_error)
        if not ok then
            if stream then
                pcall(function()
                    stream:close()
                end)
            end
            ChatCommon.record_operation(
                metrics,
                "/v1/chat",
                ChatCommon.classify_failure(response)
            )
            error(response, 0)
        end

        ChatCommon.record_operation(metrics, "/v1/chat", "success")
        return 200, response
    end
end

return Chat
