local Runtime = {}

---@class AitherRuntime
---@field config AitherConfig
---@field state  AitherRuntimeState

---@enum AitherRuntimeState
local RuntimeState = {
    CREATED = "CREATED",
    RUNNING = "RUNNING",
    STOPPED = "STOPPED",
    FAILED = "FAILED"
}

---@param config AitherConfig
---@return AitherRuntime
function Runtime.new(config)
    local self = {
        config = config or {},
        state  = RuntimeState.CREATED
    }
    return self
end

return Runtime

