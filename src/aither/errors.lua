local Errors = {}

local metatable = {
    __tostring = function(value)
        return value.message or value.kind or "Aither error"
    end
}

function Errors.new(kind, fields)
    if type(kind) ~= "string" or kind == "" then
        error("Aither error kind must be a non-empty string", 2)
    end
    if fields ~= nil and type(fields) ~= "table" then
        error("Aither error fields must be a table", 2)
    end

    local value = {}
    for key, field in pairs(fields or {}) do
        value[key] = field
    end
    value._aither_error = true
    value.kind = kind
    return setmetatable(value, metatable)
end

function Errors.is(value, kind)
    return type(value) == "table"
        and rawget(value, "_aither_error") == true
        and (kind == nil or rawget(value, "kind") == kind)
end

return Errors
