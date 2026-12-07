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
    return Validation.is_finite_number(value) and value % 1 == 0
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
        if not Validation.is_positive_integer(index) then
            return false
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end

    return count == maximum_index, count
end

function Validation.is_non_empty_string(value)
    return type(value) == "string" and not value:match("^%s*$")
end

function Validation.is_bearer_token(value)
    return type(value) == "string"
        and #value <= 1024
        and value:match("^[A-Za-z0-9._~+/%-]+=*$") ~= nil
end

return Validation
