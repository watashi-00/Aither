---@class Runtime : AitherRuntime
local Runtime = {}
Runtime.__index = Runtime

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
    return setmetatable(self, Runtime)
end

---@return AitherRuntimeState state Current runtime state.
function Runtime:status()
    return self.state
end

function Runtime:start()

end

return Runtime