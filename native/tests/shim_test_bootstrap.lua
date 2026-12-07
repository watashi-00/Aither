return function()
    local deep_value = 42
    for _ = 1, 64 do
        deep_value = { deep_value }
    end

    return {
        echo = function(_, value)
            return value
        end,
        count = function(_, ...)
            return select("#", ...)
        end,
        error_object = function()
            error(setmetatable({
                message = "structured Lua error"
            }, {
                __tostring = function(value)
                    return value.message
                end
            }), 0)
        end,
        deep_result = function()
            return deep_value
        end
    }
end
