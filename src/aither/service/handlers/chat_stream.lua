local ChatCommon = require("aither.service.handlers.chat_common")
local Utils = require("aither.service.utils")

local ChatStream = {}

function ChatStream.new(runtime, metrics)
    return function(request, transport)
        local provider = runtime.config.chat_provider
        if not provider then
            ChatCommon.record_operation(metrics, "/v1/chat/stream", "error")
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

        local ok, stream = pcall(
            ChatCommon.open_stream,
            runtime,
            messages,
            options,
            transport
        )
        if not ok then
            ChatCommon.record_operation(
                metrics,
                "/v1/chat/stream",
                ChatCommon.classify_failure(stream)
            )
            error(stream, 0)
        end

        return 200, Utils.stream_response(
            ChatCommon.sse_stream(stream, metrics, "/v1/chat/stream"),
            {
                ["Content-Type"] = "text/event-stream; charset=utf-8",
                ["Cache-Control"] = "no-cache"
            }
        )
    end
end

return ChatStream
