local Aither = require("aither.init")

---@type AitherConfig
local args = {
    max_agents  = 10000,
    debug       = true,
    timeout     = 3
}

local runtime = Aither.new(args);

---@param value table
---@param indent number|nil default 0 
local function inspect(value, indent)
    indent = indent or 0

    for key, item in pairs(value) do
        local prefix = string.rep(" ", indent)

        if type(item) == "table" then
            print(prefix .. tostring(key) .. " = {")
            inspect(item, indent + 2)
            print(prefix .. "}")
        else
            print(prefix .. tostring(key) .. " = " .. tostring(item))
        end
    end
end


inspect(runtime)

