local Utils = require("aither.service.utils")
local NativeTransport = require("aither.transport.native")

local Health = {}

function Health.new(runtime)
    return {
        live = function()
            if runtime:status() ~= "RUNNING" then
                return Utils.error_response(503, "not_ready", "Runtime is not running")
            end
            return 200, { status = "ok" }
        end,
        ready = function(request, transport)
            local function unavailable(code, message)
                local status, body, headers = Utils.error_response(503, code, message)
                body.error.request_id = request.request_id
                return status, body, headers
            end

            if runtime:status() ~= "RUNNING" then
                return unavailable("not_ready", "Runtime is not running")
            end

            local deadline_ms = NativeTransport.monotonic_ms() + 2000
            local providers = {
                {
                    name = "Embedding",
                    provider = runtime.config.embedding_provider
                },
                {
                    name = "Chat",
                    provider = runtime.config.chat_provider
                }
            }
            for _, item in ipairs(providers) do
                local provider = item.provider
                if provider ~= nil then
                    if type(provider.ready_async) ~= "function" then
                        return unavailable(
                            "readiness_unavailable",
                            item.name .. " provider does not implement readiness checks"
                        )
                    end

                    local remaining_ms = deadline_ms - NativeTransport.monotonic_ms()
                    if remaining_ms < 1 then
                        return unavailable(
                            "provider_unavailable",
                            item.name .. " provider readiness timed out"
                        )
                    end
                    local remaining_seconds = remaining_ms / 1000
                    local timeout = math.min(runtime.config.timeout, remaining_seconds)
                    local total_timeout = math.min(
                        runtime.config.total_timeout or runtime.config.timeout,
                        remaining_seconds
                    )
                    local ok, ready = pcall(provider.ready_async, provider, {
                        timeout = timeout,
                        total_timeout = total_timeout,
                        _aither_transport = transport,
                        _aither_is_cancelled = type(transport) == "table"
                            and transport.is_cancelled or nil
                    })
                    if not ok then
                        io.stderr:write(
                            "Aither ",
                            item.name:lower(),
                            " provider readiness failed [",
                            tostring(request.request_id or "unknown"),
                            "]\n"
                        )
                        return unavailable(
                            "provider_unavailable",
                            item.name .. " provider is unavailable"
                        )
                    end
                    if ready ~= true then
                        return unavailable(
                            "provider_unavailable",
                            item.name .. " provider is unavailable"
                        )
                    end
                end
            end
            return 200, { status = "ready" }
        end
    }
end

return Health
