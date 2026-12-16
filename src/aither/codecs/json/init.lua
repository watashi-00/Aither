local JSON = {}
local Validation = require("aither.utils.validation")
local ARRAY_METATABLE = {
    __aither_array = true
}
local NULL = setmetatable({}, {
    __tostring = function()
        return "null"
    end
})

JSON.null = NULL
JSON.MAX_DEPTH = 128

---@param values table?
---@return table
function JSON.array(values)
    return setmetatable(values or {}, ARRAY_METATABLE)
end

---@param value any
---@return boolean
function JSON.is_array(value)
    return type(value) == "table" and getmetatable(value) == ARRAY_METATABLE
end

local function utf8_from_codepoint(codepoint)
    if codepoint <= 0x7f then
        return string.char(codepoint)
    elseif codepoint <= 0x7ff then
        return string.char(
            0xc0 + math.floor(codepoint / 0x40),
            0x80 + codepoint % 0x40
        )
    elseif codepoint <= 0xffff then
        return string.char(
            0xe0 + math.floor(codepoint / 0x1000),
            0x80 + math.floor(codepoint / 0x40) % 0x40,
            0x80 + codepoint % 0x40
        )
    end

    return string.char(
        0xf0 + math.floor(codepoint / 0x40000),
        0x80 + math.floor(codepoint / 0x1000) % 0x40,
        0x80 + math.floor(codepoint / 0x40) % 0x40,
        0x80 + codepoint % 0x40
    )
end

---@param source string
---@param options { max_depth: integer? }?
---@return any
function JSON.decode(source, options)
    if type(source) ~= "string" then
        error("JSON input must be a string", 2)
    end
    local max_depth = JSON.MAX_DEPTH
    if options ~= nil then
        if type(options) ~= "table" then
            error("JSON decode options must be a table", 2)
        end
        for key in pairs(options) do
            if key ~= "max_depth" then
                error("JSON decode does not support option '" .. tostring(key) .. "'", 2)
            end
        end
        if options.max_depth ~= nil then
            if not Validation.is_positive_integer(options.max_depth)
                or options.max_depth > 1024 then
                error("JSON decode max_depth must be an integer from 1 to 1024", 2)
            end
            max_depth = options.max_depth
        end
    end

    local position = 1
    local length = #source

    local function fail(message)
        error(string.format("JSON decode error at byte %d: %s", position, message), 0)
    end

    local valid_length, invalid_position = utf8.len(source)
    if not valid_length then
        position = invalid_position
        fail("invalid UTF-8")
    end

    local function skip_whitespace()
        while true do
            local character = source:sub(position, position)
            if character == " " or character == "\t"
                or character == "\r" or character == "\n" then
                position = position + 1
            else
                return
            end
        end
    end

    local function read_hex_quad()
        local digits = source:sub(position, position + 3)
        if #digits ~= 4 or not digits:match("^%x%x%x%x$") then
            fail("invalid Unicode escape")
        end
        position = position + 4
        return tonumber(digits, 16)
    end

    local function parse_string()
        if source:sub(position, position) ~= '"' then
            fail("expected a string")
        end
        position = position + 1

        local chunks = {}
        local chunk_start = position
        while position <= length do
            local byte = source:byte(position)
            if byte == 34 then
                chunks[#chunks + 1] = source:sub(chunk_start, position - 1)
                position = position + 1
                return table.concat(chunks)
            elseif byte == 92 then
                chunks[#chunks + 1] = source:sub(chunk_start, position - 1)
                position = position + 1
                local escape = source:sub(position, position)
                local replacements = {
                    ['"'] = '"',
                    ["\\"] = "\\",
                    ["/"] = "/",
                    b = "\b",
                    f = "\f",
                    n = "\n",
                    r = "\r",
                    t = "\t"
                }

                if replacements[escape] then
                    chunks[#chunks + 1] = replacements[escape]
                    position = position + 1
                elseif escape == "u" then
                    position = position + 1
                    local codepoint = read_hex_quad()
                    if codepoint >= 0xd800 and codepoint <= 0xdbff then
                        if source:sub(position, position + 1) ~= "\\u" then
                            fail("missing low surrogate")
                        end
                        position = position + 2
                        local low_surrogate = read_hex_quad()
                        if low_surrogate < 0xdc00 or low_surrogate > 0xdfff then
                            fail("invalid low surrogate")
                        end
                        codepoint = 0x10000
                            + (codepoint - 0xd800) * 0x400
                            + (low_surrogate - 0xdc00)
                    elseif codepoint >= 0xdc00 and codepoint <= 0xdfff then
                        fail("unexpected low surrogate")
                    end
                    chunks[#chunks + 1] = utf8_from_codepoint(codepoint)
                else
                    fail("invalid string escape")
                end
                chunk_start = position
            elseif byte < 0x20 then
                fail("unescaped control character")
            else
                position = position + 1
            end
        end

        fail("unterminated string")
    end

    local function parse_number()
        local start = position
        if source:sub(position, position) == "-" then
            position = position + 1
        end

        local first_digit = source:sub(position, position)
        if first_digit == "0" then
            position = position + 1
            if source:sub(position, position):match("%d") then
                fail("leading zero in number")
            end
        elseif first_digit:match("[1-9]") then
            repeat
                position = position + 1
            until not source:sub(position, position):match("%d")
        else
            fail("invalid number")
        end

        if source:sub(position, position) == "." then
            position = position + 1
            if not source:sub(position, position):match("%d") then
                fail("fraction requires a digit")
            end
            repeat
                position = position + 1
            until not source:sub(position, position):match("%d")
        end

        local exponent = source:sub(position, position)
        if exponent == "e" or exponent == "E" then
            position = position + 1
            local sign = source:sub(position, position)
            if sign == "+" or sign == "-" then
                position = position + 1
            end
            if not source:sub(position, position):match("%d") then
                fail("exponent requires a digit")
            end
            repeat
                position = position + 1
            until not source:sub(position, position):match("%d")
        end

        local number = tonumber(source:sub(start, position - 1))
        if not number or number ~= number
            or number == math.huge
            or number == -math.huge then
            fail("number is outside the supported range")
        end
        return number
    end

    local parse_value

    local function parse_array(depth)
        position = position + 1
        skip_whitespace()
        local values = JSON.array()
        if source:sub(position, position) == "]" then
            position = position + 1
            return values
        end

        while true do
            values[#values + 1] = parse_value(depth + 1)
            skip_whitespace()
            local delimiter = source:sub(position, position)
            if delimiter == "]" then
                position = position + 1
                return values
            elseif delimiter ~= "," then
                fail("expected ',' or ']'")
            end
            position = position + 1
            skip_whitespace()
        end
    end

    local function parse_object(depth)
        position = position + 1
        skip_whitespace()
        local values = {}
        if source:sub(position, position) == "}" then
            position = position + 1
            return values
        end

        while true do
            local key = parse_string()
            skip_whitespace()
            if source:sub(position, position) ~= ":" then
                fail("expected ':'")
            end
            position = position + 1
            skip_whitespace()
            values[key] = parse_value(depth + 1)
            skip_whitespace()

            local delimiter = source:sub(position, position)
            if delimiter == "}" then
                position = position + 1
                return values
            elseif delimiter ~= "," then
                fail("expected ',' or '}'")
            end
            position = position + 1
            skip_whitespace()
        end
    end

    function parse_value(depth)
        skip_whitespace()
        local character = source:sub(position, position)
        if (character == "{" or character == "[") and depth > max_depth then
            fail("maximum nesting depth exceeded")
        end
        if character == '"' then
            return parse_string()
        elseif character == "{" then
            return parse_object(depth)
        elseif character == "[" then
            return parse_array(depth)
        elseif character == "-" or character:match("%d") then
            return parse_number()
        elseif source:sub(position, position + 3) == "true" then
            position = position + 4
            return true
        elseif source:sub(position, position + 4) == "false" then
            position = position + 5
            return false
        elseif source:sub(position, position + 3) == "null" then
            position = position + 4
            return NULL
        end
        fail("unexpected token")
    end

    local value = parse_value(1)
    skip_whitespace()
    if position <= length then
        fail("trailing data")
    end
    return value
end

local function encode_string(value)
    if not utf8.len(value) then
        error("JSON strings must be valid UTF-8", 0)
    end
    local escaped = value:gsub('[%z\1-\31\\"]', function(character)
        local replacements = {
            ['"'] = '\\"',
            ["\\"] = "\\\\",
            ["\b"] = "\\b",
            ["\f"] = "\\f",
            ["\n"] = "\\n",
            ["\r"] = "\\r",
            ["\t"] = "\\t"
        }
        return replacements[character]
            or string.format("\\u%04x", string.byte(character))
    end)
    return '"' .. escaped .. '"'
end

---@param value any
---@return string
function JSON.encode(value)
    local active_tables = {}

    local function encode(current, depth)
        local value_type = type(current)
        if current == NULL then
            return "null"
        elseif value_type == "nil" then
            return "null"
        elseif value_type == "boolean" then
            return current and "true" or "false"
        elseif value_type == "number" then
            if current ~= current
                or current == math.huge
                or current == -math.huge then
                error("JSON cannot encode a non-finite number", 0)
            end
            return string.format("%.17g", current)
        elseif value_type == "string" then
            return encode_string(current)
        elseif value_type ~= "table" then
            error("JSON cannot encode a " .. value_type, 0)
        end

        if depth > JSON.MAX_DEPTH then
            error("JSON cannot encode values nested deeper than "
                .. JSON.MAX_DEPTH, 0)
        end
        if active_tables[current] then
            error("JSON cannot encode cyclic tables", 0)
        end
        active_tables[current] = true

        local metatable = getmetatable(current)
        local is_array = metatable == ARRAY_METATABLE
            or (type(metatable) == "table" and rawget(metatable, "__aither_array") == true)
        local count = 0
        local maximum = 0
        if is_array then
            for key in pairs(current) do
                if not Validation.is_positive_integer(key) then
                    error("JSON arrays must have positive integer keys", 0)
                end
                count = count + 1
                maximum = math.max(maximum, key)
            end
            if count ~= maximum then
                error("JSON arrays must be dense", 0)
            end
        elseif next(current) ~= nil then
            is_array, count = Validation.is_dense_array(current)
            maximum = count or 0
        end

        local result
        if is_array then
            local values = {}
            for index = 1, maximum do
                values[index] = encode(current[index], depth + 1)
            end
            result = "[" .. table.concat(values, ",") .. "]"
        else
            local keys = {}
            for key in pairs(current) do
                if type(key) ~= "string" then
                    error("JSON object keys must be strings", 0)
                end
                keys[#keys + 1] = key
            end
            table.sort(keys)

            local entries = {}
            for _, key in ipairs(keys) do
                entries[#entries + 1] = encode_string(key) .. ":" .. encode(current[key], depth + 1)
            end
            result = "{" .. table.concat(entries, ",") .. "}"
        end

        active_tables[current] = nil
        return result
    end

    return encode(value, 1)
end

return JSON
