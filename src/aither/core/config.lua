local Config = {}
Config.__index = Config

---@param config AitherConfig
---@return AitherConfig
function Config.new(config)
    local self = setmetatable({}, Config)

    self.max_agents = config

    return self
end

function Config:validate(args)
    
end

---@class AitherConfig
---@field max_agents number
---@field debug boolean
---@field timeout number