local Utils = require("aither.service.utils")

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

            local provider = runtime.config.embedding_provider
            if type(provider.ready_async) ~= "function" then
                return unavailable(
                    "readiness_unavailable",
                    "Embedding provider does not implement readiness checks"
                )
            end

            local timeout = math.min(runtime.config.timeout, 2)
            local total_timeout = math.min(runtime.config.total_timeout or timeout, 2)
            local ok, ready = pcall(provider.ready_async, provider, {
                timeout = timeout,
                total_timeout = total_timeout,
                _aither_transport = transport
            })
            if not ok then
                io.stderr:write(
                    "Aither provider readiness failed [",
                    tostring(request.request_id or "unknown"),
                    "]: ",
                    tostring(ready),
                    "\n"
                )
                return unavailable("provider_unavailable", "Embedding provider is unavailable")
            end
            if ready ~= true then
                return unavailable("provider_unavailable", "Embedding provider is unavailable")
            end
            return 200, { status = "ready" }
        end
    }
end

return Health
