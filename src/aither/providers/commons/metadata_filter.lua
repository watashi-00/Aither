local Validation = require("aither.utils.validation")

local MetadataFilter = {}

-- Equality filter over document metadata: every key must match (AND).
-- Values are strings, finite numbers, or booleans. Returns nil for no
-- filter; raises on malformed input so a filter is never silently ignored.
function MetadataFilter.validate(filter, provider_name)
    if filter == nil then
        return nil
    end
    if type(filter) ~= "table" then
        error(provider_name .. " metadata filter must be a table", 3)
    end
    local normalized = {}
    local count = 0
    for key, value in pairs(filter) do
        if type(key) ~= "string" or not key:match("^[A-Za-z0-9_-]+$") then
            error(provider_name
                .. " metadata filter keys must match [A-Za-z0-9_-]+", 3)
        end
        local value_type = type(value)
        if value_type ~= "string" and value_type ~= "boolean"
            and not Validation.is_finite_number(value) then
            error(provider_name .. " metadata filter values must be strings, "
                .. "finite numbers, or booleans", 3)
        end
        normalized[key] = value
        count = count + 1
    end
    if count == 0 then
        error(provider_name .. " metadata filter must not be empty", 3)
    end
    return normalized
end

function MetadataFilter.matches(metadata, filter)
    if filter == nil then
        return true
    end
    if type(metadata) ~= "table" then
        return false
    end
    for key, value in pairs(filter) do
        if metadata[key] ~= value then
            return false
        end
    end
    return true
end

return MetadataFilter
