---@class Config: AitherConfig
local Config = {}
Config.__index = Config

---@param config AitherConfig
---@return Config
function Config.new(config)
    local valid, err = Config.validate(config)

    if not valid then
        error("Invalid Aither Configuration: " ..err, 2)
    end

    ---@type Config
    local self = setmetatable({}, Config)

    self.max_agents = config.max_agents
    self.debug      = config.debug
    self.timeout    = config.timeout

    return self
end

---@param config AitherConfig
---@return boolean, string?
function Config.validate(config)
    if type(config.max_agents) ~= "number"
        or config.max_agents % 1 ~= 0
        or config.max_agents <= 0 then
        return false, "max_agents must be a positive integer"
    end

    if type(config.debug) ~= "boolean" then
        return false, "debug must be a boolean"
    end

    if type(config.timeout) ~= "number"
        or config.timeout ~= config.timeout
        or config.timeout == math.huge
        or config.timeout == -math.huge
        or config.timeout <= 0 then
        return false, "timeout must be a finite positive number"
    end

    return true
end

---@class AitherConfig
---@field max_agents number
---@field debug boolean
---@field timeout number