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

        local spec, code, validation_error = ChatCommon.validate_request(
            request, provider, runtime, "stream")
        if not spec then
            return Utils.error_response(400, code, validation_error)
        end
        local scope_status, scope_body, scope_headers =
            ChatCommon.tools_scope_error(request, spec)
        if scope_status then
            return scope_status, scope_body, scope_headers
        end

        local ok, stream = pcall(
            ChatCommon.open_stream,
            runtime,
            spec,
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
