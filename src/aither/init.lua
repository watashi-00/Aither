local Runtime = require("aither.core.runtime")

local Aither = {}

---@param config AitherConfig
---@return AitherRuntime
function Aither.new(config)
    return Runtime.new(config)
end

return Aither