-- Typed function declarations for extensions.
--
-- An extension may declare its operations in a Lua file named by the
-- manifest "functions" field, beside the manifest. The declaration is a
-- table mapping each function name to its description, typed parameters
-- and typed return:
--
--     return {
--         render = {
--             description = "Prometheus text exposition",
--             params = { now = { type = "number", optional = true } },
--             returns = {
--                 type = "table",
--                 fields = { body = "string", registered = "boolean" }
--             }
--         }
--     }
--
-- Types come from the closed set the transport already carries: string,
-- integer, float, number, boolean, table with named fields (or open
-- when no fields are declared, for values with dynamic keys), array of
-- one item type, and map from string keys to one value type. Integer
-- and float are explicit because number is ambiguous in typed
-- languages; number remains for values that genuinely accept both.
-- Numeric types may declare min and max bounds. A parameter, a table
-- field or the return value may be optional, meaning it may be absent.
-- Array items and map values may not: the transport has no absent
-- array item (a nil item is a hole, not a dense array) and no absent
-- map value (a nil value is a missing key), so declaring optional
-- there is rejected instead of silently dropping values.
--
-- The loader validates the declaration once, exposes it in the load
-- metadata so SDKs can build typed interfaces from it without a manual
-- step, and validates every declared call at the boundary: arguments
-- before the operation runs and the result before it returns. Errors
-- name the extension, the function and the field.
--
-- The declaration is part of the extension compatibility contract:
-- adding a function does not raise the manifest compatibility level,
-- changing or removing an existing function signature does.

local Functions = {}

local TYPE_NAMES = {
    string = true,
    integer = true,
    float = true,
    number = true,
    boolean = true,
    table = true,
    array = true,
    map = true
}

local MAX_DEPTH = 8

local function is_identifier(value)
    return type(value) == "string"
        and value:match("^[%a_][%w_]*$") ~= nil
end

local function declaration_error(extension_name, detail)
    error(
        "Extension " .. extension_name
            .. " function declaration is invalid: " .. detail,
        0
    )
end

local normalize_spec

local function normalize_fields(
    extension_name,
    path,
    fields,
    depth,
    allow_empty
)
    if type(fields) ~= "table" then
        declaration_error(
            extension_name,
            path .. " fields must be a table of field types"
        )
    end
    if not allow_empty and next(fields) == nil then
        -- An empty fields table cannot cross the transport distinctly
        -- from an open table, so generated SDK types would promise an
        -- open map while validation rejected every field. Omit fields
        -- for an open table instead.
        declaration_error(
            extension_name,
            path .. " fields must declare at least one field; "
                .. "omit fields for an open table"
        )
    end
    local normalized = {}
    for field, spec in next, fields do
        if not is_identifier(field) then
            declaration_error(
                extension_name,
                path .. " field names must be valid identifiers"
            )
        end
        normalized[field] = normalize_spec(
            extension_name,
            path .. "." .. field,
            spec,
            depth + 1
        )
    end
    return normalized
end

-- container is nil where an absent value has a representation (a
-- parameter, a table field, the return value) and names the container
-- ("array items" or "map values") where it does not, so optional can
-- be rejected there instead of silently dropping values.
normalize_spec = function(extension_name, path, spec, depth, container)
    if depth > MAX_DEPTH then
        declaration_error(extension_name, path .. " is nested too deeply")
    end
    if type(spec) == "string" then
        if not TYPE_NAMES[spec] or spec == "array" or spec == "map" then
            declaration_error(
                extension_name,
                path .. " has unknown type " .. spec
            )
        end
        return { type = spec }
    end
    if type(spec) ~= "table" then
        declaration_error(
            extension_name,
            path .. " must be a type name or a type table"
        )
    end
    local allowed = {
        type = true,
        optional = true,
        fields = true,
        items = true,
        values = true,
        min = true,
        max = true,
        name = true
    }
    for key in next, spec do
        if not allowed[key] then
            declaration_error(
                extension_name,
                path .. " has unknown type option " .. tostring(key)
            )
        end
    end
    local type_name = rawget(spec, "type")
    if not TYPE_NAMES[type_name] then
        declaration_error(
            extension_name,
            path .. " has unknown type " .. tostring(type_name)
        )
    end
    local optional = rawget(spec, "optional")
    if optional ~= nil and type(optional) ~= "boolean" then
        declaration_error(
            extension_name,
            path .. " optional must be a boolean"
        )
    end
    if optional and container ~= nil then
        declaration_error(
            extension_name,
            path .. " optional is not supported on " .. container
                .. ": the transport has no absent "
                .. (container == "array items" and "array item"
                    or "map value")
                .. "; declare optional on the containing "
                .. (container == "array items" and "array" or "map")
                .. " itself, or wrap each "
                .. (container == "array items" and "item" or "value")
                .. " in a table with optional fields"
        )
    end
    local normalized = { type = type_name }
    if optional then
        normalized.optional = true
    end
    local explicit_name = rawget(spec, "name")
    if explicit_name ~= nil then
        if type_name ~= "table" or not is_identifier(explicit_name) then
            declaration_error(
                extension_name,
                path .. " name must be an identifier on a table type"
            )
        end
        normalized.name = explicit_name
    end
    local minimum = rawget(spec, "min")
    local maximum = rawget(spec, "max")
    if minimum ~= nil or maximum ~= nil then
        if type_name ~= "integer" and type_name ~= "float"
            and type_name ~= "number" then
            declaration_error(
                extension_name,
                path .. " min and max apply to numeric types only"
            )
        end
        for _, bound in ipairs({ minimum, maximum }) do
            if bound ~= nil and (type(bound) ~= "number"
                or bound ~= bound
                or bound == math.huge or bound == -math.huge) then
                declaration_error(
                    extension_name,
                    path .. " min and max must be finite numbers"
                )
            end
        end
        if type_name == "integer" then
            for _, bound in ipairs({ minimum, maximum }) do
                if bound ~= nil and bound ~= math.floor(bound) then
                    declaration_error(
                        extension_name,
                        path .. " integer bounds must be whole numbers"
                    )
                end
                if bound ~= nil and (bound < math.mininteger
                    or bound > math.maxinteger) then
                    declaration_error(
                        extension_name,
                        path .. " integer bounds must fit the signed"
                            .. " 64-bit range"
                    )
                end
            end
        end
        if minimum ~= nil and maximum ~= nil and minimum > maximum then
            declaration_error(
                extension_name,
                path .. " min must not exceed max"
            )
        end
        normalized.min = minimum
        normalized.max = maximum
    end

    local fields = rawget(spec, "fields")
    local items = rawget(spec, "items")
    local values = rawget(spec, "values")
    if type_name == "table" then
        if items ~= nil or values ~= nil then
            declaration_error(
                extension_name,
                path .. " table type takes fields, not items or values"
            )
        end
        if fields ~= nil then
            normalized.fields = normalize_fields(
                extension_name,
                path,
                fields,
                depth
            )
        end
    elseif type_name == "array" then
        if fields ~= nil or values ~= nil then
            declaration_error(
                extension_name,
                path .. " array type takes items, not fields or values"
            )
        end
        if items == nil then
            declaration_error(
                extension_name,
                path .. " array type requires items"
            )
        end
        normalized.items = normalize_spec(
            extension_name,
            path .. "[]",
            items,
            depth + 1,
            "array items"
        )
    elseif type_name == "map" then
        if fields ~= nil or items ~= nil then
            declaration_error(
                extension_name,
                path .. " map type takes values, not fields or items"
            )
        end
        if values == nil then
            declaration_error(
                extension_name,
                path .. " map type requires values"
            )
        end
        normalized.values = normalize_spec(
            extension_name,
            path .. "{}",
            values,
            depth + 1,
            "map values"
        )
    else
        if fields ~= nil or items ~= nil or values ~= nil then
            declaration_error(
                extension_name,
                path .. " " .. type_name
                    .. " type takes no fields, items or values"
            )
        end
    end
    return normalized
end

-- Validates a raw declaration table and returns the normalized form the
-- loader stores and exposes: every type is a table with a type name and
-- only the options that apply to it.
function Functions.validate_declaration(declaration, extension_name)
    if type(declaration) ~= "table" then
        declaration_error(
            extension_name,
            "the declaration file must return a table of functions"
        )
    end
    local normalized = {}
    for name, entry in next, declaration do
        if not is_identifier(name) then
            declaration_error(
                extension_name,
                "function names must be valid identifiers"
            )
        end
        if type(entry) ~= "table" then
            declaration_error(
                extension_name,
                name .. " must declare a table with params and returns"
            )
        end
        for key in next, entry do
            if key ~= "description" and key ~= "params"
                and key ~= "returns" then
                declaration_error(
                    extension_name,
                    name .. " has unknown declaration option "
                        .. tostring(key)
                )
            end
        end
        local description = rawget(entry, "description")
        if description ~= nil and type(description) ~= "string" then
            declaration_error(
                extension_name,
                name .. " description must be a string"
            )
        end
        local normalized_entry = {}
        if description ~= nil then
            normalized_entry.description = description
        end
        local params = rawget(entry, "params")
        if params ~= nil then
            normalized_entry.params = normalize_fields(
                extension_name,
                name .. " params",
                params,
                1,
                true
            )
        else
            normalized_entry.params = {}
        end
        local returns = rawget(entry, "returns")
        if returns ~= nil then
            normalized_entry.returns = normalize_spec(
                extension_name,
                name .. " returns",
                returns,
                1
            )
        end
        normalized[name] = normalized_entry
    end
    return normalized
end

local function value_error(context, path, detail)
    error(context .. " " .. path .. " " .. detail, 0)
end

local validate_value

validate_value = function(context, path, spec, value)
    local type_name = spec.type
    if type_name == "string" then
        if type(value) ~= "string" then
            value_error(
                context,
                path,
                "must be string, got " .. type(value)
            )
        end
    elseif type_name == "number" or type_name == "float"
        or type_name == "integer" then
        if type(value) ~= "number" or value ~= value
            or value == math.huge or value == -math.huge then
            value_error(
                context,
                path,
                "must be " .. type_name .. ", got " .. type(value)
            )
        end
        if type_name == "integer" and value ~= math.floor(value) then
            value_error(
                context,
                path,
                "must be integer, got fractional number " .. tostring(value)
            )
        end
        if type_name == "integer"
            and (value < math.mininteger or value > math.maxinteger) then
            value_error(
                context,
                path,
                "must be integer within the signed 64-bit range, got "
                    .. tostring(value)
            )
        end
        if spec.min ~= nil and value < spec.min then
            value_error(
                context,
                path,
                "must be at least " .. tostring(spec.min)
                    .. ", got " .. tostring(value)
            )
        end
        if spec.max ~= nil and value > spec.max then
            value_error(
                context,
                path,
                "must be at most " .. tostring(spec.max)
                    .. ", got " .. tostring(value)
            )
        end
    elseif type_name == "boolean" then
        if type(value) ~= "boolean" then
            value_error(
                context,
                path,
                "must be boolean, got " .. type(value)
            )
        end
    elseif type_name == "table" then
        if type(value) ~= "table" then
            value_error(
                context,
                path,
                "must be table, got " .. type(value)
            )
        end
        if spec.fields then
            for key in next, value do
                if spec.fields[key] == nil then
                    value_error(
                        context,
                        path .. "." .. tostring(key),
                        "is not declared"
                    )
                end
            end
            for field, field_spec in pairs(spec.fields) do
                local field_value = rawget(value, field)
                if field_value == nil then
                    if not field_spec.optional then
                        value_error(
                            context,
                            path .. "." .. field,
                            "is required"
                        )
                    end
                else
                    validate_value(
                        context,
                        path .. "." .. field,
                        field_spec,
                        field_value
                    )
                end
            end
        end
    elseif type_name == "array" then
        if type(value) ~= "table" then
            value_error(
                context,
                path,
                "must be array, got " .. type(value)
            )
        end
        local count = 0
        for key in next, value do
            if type(key) ~= "number" or key < 1
                or key ~= math.floor(key) then
                value_error(context, path, "must be a dense array")
            end
            count = count + 1
        end
        if count ~= rawlen(value) then
            value_error(context, path, "must be a dense array")
        end
        for index = 1, count do
            validate_value(
                context,
                path .. "[" .. index .. "]",
                spec.items,
                rawget(value, index)
            )
        end
    elseif type_name == "map" then
        if type(value) ~= "table" then
            value_error(
                context,
                path,
                "must be map, got " .. type(value)
            )
        end
        for key, item in next, value do
            if type(key) ~= "string" then
                value_error(context, path, "must have string keys")
            end
            validate_value(
                context,
                path .. "." .. key,
                spec.values,
                item
            )
        end
    end
end

-- Validates call arguments against the declared params. Unknown and
-- missing required arguments fail before the operation runs.
function Functions.validate_arguments(
    extension_name,
    method,
    entry,
    arguments
)
    local context = "Extension " .. extension_name
        .. " function " .. method .. " argument"
    for key in next, arguments do
        if entry.params[key] == nil then
            value_error(context, tostring(key), "is not declared")
        end
    end
    for field, spec in pairs(entry.params) do
        local value = rawget(arguments, field)
        if value == nil then
            if not spec.optional then
                value_error(context, field, "is required")
            end
        else
            validate_value(context, field, spec, value)
        end
    end
end

-- Validates an operation result against the declared return type. A
-- function without a declared return is not checked.
function Functions.validate_result(extension_name, method, entry, result)
    if entry.returns == nil then
        return
    end
    local context = "Extension " .. extension_name
        .. " function " .. method .. " return"
    if result == nil then
        if not entry.returns.optional then
            value_error(context, "value", "is required")
        end
        return
    end
    validate_value(context, "value", entry.returns, result)
end

return Functions
