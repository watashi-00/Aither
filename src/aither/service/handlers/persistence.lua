local Utils = require("aither.service.utils")

local Persistence = {}

function Persistence.new(runtime)
    return function()
        local status = runtime:persistence_status()
        local stores = {}
        for capability, store_status in pairs(status) do
            stores[capability] = {
                pending = store_status.pending,
                failed = store_status.failed,
                oldest_pending_sequence = store_status.oldest_pending_sequence,
                bytes = store_status.bytes,
                max_bytes = store_status.max_bytes
            }
        end
        return 200, { stores = stores }
    end
end

--- Trigger one outbox retry pass now instead of waiting for the
--- service retry interval. Provider error text is omitted, matching
--- the status route; counts say what was attempted and what remains.
function Persistence.retry(runtime)
    return function(request)
        local payload, decode_error = Utils.decode_object(request)
        if not payload then
            return Utils.error_response(
                400, "invalid_request", decode_error)
        end
        for name in pairs(payload) do
            if name ~= "force" then
                return Utils.error_response(
                    400,
                    "invalid_request",
                    "Request contains an unsupported field"
                )
            end
        end
        if payload.force ~= nil and type(payload.force) ~= "boolean" then
            return Utils.error_response(
                400, "invalid_request", "force must be a boolean")
        end
        local results = runtime:retry_persistence({
            force = payload.force
        })
        local stores = {}
        for capability, result in pairs(results) do
            stores[capability] = {
                attempted = result.attempted,
                delivered = result.delivered,
                remaining = result.remaining
            }
        end
        return 200, { stores = stores }
    end
end

return Persistence
