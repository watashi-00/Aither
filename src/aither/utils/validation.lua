local Validation = {}

function Validation.is_finite_number(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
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

function Validation.is_non_empty_string(value)
    return type(value) == "string" and not value:match("^%s*$")
end

return Validation
