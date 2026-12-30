-- Shared array shape tag.
--
-- Tables that must cross a boundary as arrays (the native shim, JSON
-- encoding) carry this metatable so an empty table is not mistaken
-- for an empty object. The marker is a shape tag, not per-array
-- state, so every marked array shares one metatable instead of
-- allocating a fresh table per array.
local Array = {}

local ARRAY_METATABLE = {
    __aither_array = true
}

Array.metatable = ARRAY_METATABLE

---@param values table?
---@return table
function Array.mark(values)
    return setmetatable(values or {}, ARRAY_METATABLE)
end

---@param value any
---@return boolean
function Array.is_marked(value)
    return type(value) == "table" and getmetatable(value) == ARRAY_METATABLE
end

return Array
