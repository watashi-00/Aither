local JSON = require("aither.codecs.json")

local Schema = {}

local VALID_TYPES = {
    array = true,
    boolean = true,
    integer = true,
    null = true,
    number = true,
    object = true,
    string = true
}

local function is_finite_number(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
end

local function dense_array_length(value)
    if type(value) ~= "table" or value == JSON.null then
        return nil
    end
    local count = 0
    local maximum_index = 0
    for index in pairs(value) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1 then
            return nil
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end
    if count ~= maximum_index then
        return nil
    end
    return count
end

local function validate_schema(schema, active)
    if type(schema) ~= "table" or schema == JSON.null then
        return false, "schema must be an object"
    end
    if active[schema] then
        return false, "schema must not contain cycles"
    end
    active[schema] = true

    local schema_type = schema.type
    if type(schema_type) ~= "string" or not VALID_TYPES[schema_type] then
        active[schema] = nil
        return false, "schema.type must be a supported JSON type"
    end
    if schema.minimum ~= nil or schema.maximum ~= nil then
        if schema_type ~= "number" and schema_type ~= "integer" then
            active[schema] = nil
            return false, "minimum and maximum require a numeric schema type"
        end
        if schema.minimum ~= nil and not is_finite_number(schema.minimum) then
            active[schema] = nil
            return false, "schema.minimum must be a finite number"
        end
        if schema.maximum ~= nil and not is_finite_number(schema.maximum) then
            active[schema] = nil
            return false, "schema.maximum must be a finite number"
        end
        if schema.minimum ~= nil and schema.maximum ~= nil
            and schema.minimum > schema.maximum then
            active[schema] = nil
            return false, "schema.minimum must not exceed schema.maximum"
        end
    end

    if schema.required ~= nil then
        if schema_type ~= "object" or dense_array_length(schema.required) == nil then
            active[schema] = nil
            return false, "schema.required must be a dense array on an object schema"
        end
        local seen = {}
        for _, name in ipairs(schema.required) do
            if type(name) ~= "string" or name == "" or seen[name] then
                active[schema] = nil
                return false, "schema.required must contain unique non-empty strings"
            end
            seen[name] = true
        end
    end

    if schema.properties ~= nil then
        if schema_type ~= "object" or type(schema.properties) ~= "table"
            or schema.properties == JSON.null or JSON.is_array(schema.properties) then
            active[schema] = nil
            return false, "schema.properties must be an object on an object schema"
        end
        for name, child in pairs(schema.properties) do
            if type(name) ~= "string" then
                active[schema] = nil
                return false, "schema.properties keys must be strings"
            end
            local valid, err = validate_schema(child, active)
            if not valid then
                active[schema] = nil
                return false, "schema.properties." .. name .. ": " .. err
            end
        end
    end

    if schema.items ~= nil then
        if schema_type ~= "array" then
            active[schema] = nil
            return false, "schema.items requires an array schema"
        end
        local valid, err = validate_schema(schema.items, active)
        if not valid then
            active[schema] = nil
            return false, "schema.items: " .. err
        end
    end

    if schema.additionalProperties ~= nil then
        if schema_type ~= "object"
            or type(schema.additionalProperties) ~= "boolean" then
            active[schema] = nil
            return false, "schema.additionalProperties must be a boolean on an object schema"
        end
    end

    if schema.enum ~= nil then
        local length = dense_array_length(schema.enum)
        if length == nil or length == 0 then
            active[schema] = nil
            return false, "schema.enum must be a non-empty dense array"
        end
    end

    active[schema] = nil
    return true
end

local function matches_type(value, schema_type)
    if schema_type == "null" then
        return value == JSON.null
    end
    if schema_type == "object" then
        if type(value) ~= "table" then
            return false
        end
        if value == JSON.null or JSON.is_array(value) then
            return false
        end
        for key in pairs(value) do
            if type(key) ~= "string" then
                return false
            end
        end
        return true
    end
    if schema_type == "array" then
        return JSON.is_array(value)
            or (dense_array_length(value) or 0) > 0
    end
    if schema_type == "integer" then
        return is_finite_number(value) and value % 1 == 0
    end
    if schema_type == "number" then
        return is_finite_number(value)
    end
    return type(value) == schema_type
end

local function deep_equal(left, right, seen)
    if left == right then
        return true
    end
    if type(left) ~= "table" or type(right) ~= "table"
        or left == JSON.null or right == JSON.null then
        return false
    end
    seen = seen or {}
    local matching = seen[left]
    if matching and matching[right] then
        return true
    end
    if not matching then
        matching = {}
        seen[left] = matching
    end
    matching[right] = true
    for key, value in pairs(left) do
        if not deep_equal(value, right[key], seen) then
            return false
        end
    end
    for key in pairs(right) do
        if left[key] == nil then
            return false
        end
    end
    return true
end

local function matches_schema(value, schema, active)
    if not matches_type(value, schema.type) then
        return false
    end
    local composite = schema.type == "array" or schema.type == "object"
    if composite then
        active = active or {}
        if active[value] then
            return false
        end
        active[value] = true
    end
    if schema.type == "number" or schema.type == "integer" then
        if schema.minimum ~= nil and value < schema.minimum then
            return false
        end
        if schema.maximum ~= nil and value > schema.maximum then
            return false
        end
    elseif schema.type == "array" and schema.items then
        local length = dense_array_length(value)
        for index = 1, length do
            if not matches_schema(value[index], schema.items, active) then
                return false
            end
        end
    elseif schema.type == "object" then
        for _, name in ipairs(schema.required or {}) do
            if value[name] == nil then
                return false
            end
        end
        for name, item in pairs(value) do
            local child_schema = schema.properties and schema.properties[name]
            if child_schema then
                if not matches_schema(item, child_schema, active) then
                    active[value] = nil
                    return false
                end
            elseif schema.additionalProperties == false then
                active[value] = nil
                return false
            end
        end
    end
    if composite then
        active[value] = nil
    end
    if schema.enum then
        for _, enum_value in ipairs(schema.enum) do
            if deep_equal(value, enum_value) then
                return true
            end
        end
        return false
    end
    return true
end

function Schema.validate(schema)
    return validate_schema(schema, {})
end

function Schema.matches(value, schema)
    local valid, err = Schema.validate(schema)
    if not valid then
        return false, err
    end
    if matches_schema(value, schema) then
        return true
    end
    return false, "value does not match schema"
end

return Schema
