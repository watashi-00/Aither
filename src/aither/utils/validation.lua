local Validation = {}

function Validation.is_finite_number(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
end

function Validation.is_finite_positive_number(value)
    return Validation.is_finite_number(value) and value > 0
end

function Validation.is_integer(value)
    -- NaN and infinities fail the modulo test on their own
    -- (math.huge % 1 is NaN), so no separate finite check is needed.
    return type(value) == "number" and value % 1 == 0
end

function Validation.is_positive_integer(value)
    return Validation.is_integer(value) and value > 0
end

function Validation.is_non_negative_integer(value)
    return Validation.is_integer(value) and value >= 0
end

function Validation.is_integer_in_range(value, minimum, maximum)
    return Validation.is_integer(value)
        and value >= minimum
        and value <= maximum
end

function Validation.is_dense_array(value)
    if type(value) ~= "table" then
        return false
    end

    local count = 0
    local maximum_index = 0
    for index in pairs(value) do
        if type(index) ~= "number" or index < 1 or index % 1 ~= 0 then
            return false
        end
        count = count + 1
        if index > maximum_index then
            maximum_index = index
        end
    end

    return count == maximum_index, count
end

function Validation.is_non_empty_string(value)
    if type(value) ~= "string" then
        return false
    end
    -- Byte scan instead of a pattern match: this runs on model names
    -- and identifiers on every turn. %s is space plus \t\n\v\f\r.
    for index = 1, #value do
        local byte = value:byte(index)
        if byte ~= 32 and (byte < 9 or byte > 13) then
            return true
        end
    end
    return false
end

-- Service bearer tokens are the only credential on the standalone
-- service, so a configured token must carry at least 32 bytes of
-- material; shorter values are rejected at startup instead of
-- being brute-forceable at request rate.
function Validation.is_bearer_token(value)
    return type(value) == "string"
        and #value >= 32
        and #value <= 1024
        and value:match("^[A-Za-z0-9._~+/%-]+=*$") ~= nil
end

return Validation
