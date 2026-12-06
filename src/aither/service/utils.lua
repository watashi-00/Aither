local JSON = require("aither.codecs.json")

local Utils = {}

function Utils.error_response(status, code, message, headers)
    return status, {
        error = {
            code = code,
            message = message
        }
    }, headers
end

function Utils.is_object(value)
    return type(value) == "table"
        and value ~= JSON.null
        and not JSON.is_array(value)
end

function Utils.is_non_empty_string(value)
    return type(value) == "string" and not value:match("^%s*$")
end

function Utils.is_bearer_token(value)
    return type(value) == "string"
        and #value <= 1024
        and value:match("^[A-Za-z0-9._~+/%-]+=*$") ~= nil
end

function Utils.is_positive_integer(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
        and value % 1 == 0
        and value > 0
end

function Utils.decode_object(request)
    local ok, value = pcall(JSON.decode, request.body)
    if not ok then
        return nil, tostring(value)
    end
    if not Utils.is_object(value) then
        return nil, "Request body must be a JSON object"
    end
    return value
end

return Utils
