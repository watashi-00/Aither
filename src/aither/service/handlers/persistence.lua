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

return Persistence
