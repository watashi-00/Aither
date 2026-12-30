local ChatCommon = require("aither.service.handlers.chat_common")
local Errors = require("aither.errors")
local Utils = require("aither.service.utils")

local Chat = {}

local function drain_stream(runtime, spec, transport, messages)
    local stream = ChatCommon.open_stream(runtime, spec, transport, messages)
    local ok, response = xpcall(function()
        while true do
            local event = stream:next()
            if event == nil then
                error("Chat provider stream ended before completion", 2)
            end
            if event.type == "completed" then
                return event.response
            end
        end
    end, ChatCommon.traceback_error)
    pcall(function()
        stream:close()
    end)
    if not ok then
        error(response, 0)
    end
    return response
end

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

        local spec, code, validation_error = ChatCommon.validate_request(
            request, provider, runtime, "chat")
        if not spec then
            return Utils.error_response(400, code, validation_error)
        end
        local scope_status, scope_body, scope_headers =
            ChatCommon.tools_scope_error(request, spec)
        if scope_status then
            return scope_status, scope_body, scope_headers
        end

        -- Structured-output repairs run as further streaming provider
        -- calls with a repair instruction appended, mirroring the
        -- Runtime tool loop without a synchronous provider call that
        -- would block the service event loop.
        local messages = spec.messages
        local repairs = 0
        while true do
            local ok, response = xpcall(function()
                return drain_stream(runtime, spec, transport, messages)
            end, ChatCommon.traceback_error)
            if ok then
                ChatCommon.record_operation(metrics, "/v1/chat", "success")
                return 200, ChatCommon.public_response(response)
            end
            if Errors.is(response, "invalid_structured_output")
                and repairs < (spec.max_repairs or 0) then
                repairs = repairs + 1
                local next_messages = {}
                for index, message in ipairs(messages) do
                    next_messages[index] = message
                end
                next_messages[#next_messages + 1] = {
                    role = "user",
                    content = "The previous response was not valid JSON "
                        .. "matching the required schema. "
                        .. "Return only valid JSON."
                }
                messages = next_messages
            else
                ChatCommon.record_operation(
                    metrics,
                    "/v1/chat",
                    ChatCommon.classify_failure(response)
                )
                if Errors.is(response, "invalid_structured_output") then
                    return Utils.error_response(
                        502,
                        "invalid_structured_output",
                        "Chat provider response did not match the "
                            .. "required schema"
                    )
                end
                error(response, 0)
            end
        end
    end
end

return Chat
