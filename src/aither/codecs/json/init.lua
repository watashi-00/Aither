local JSON = {}
local Validation = require("aither.utils.validation")
local Array = require("aither.utils.array")
local ARRAY_METATABLE = Array.metatable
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

local ESCAPE_REPLACEMENTS = {
    ['"'] = '"',
    ["\\"] = "\\",
    ["/"] = "/",
    b = "\b",
    f = "\f",
    n = "\n",
    r = "\r",
    t = "\t"
}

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
    local byte = string.byte
    local sub = string.sub

    local function fail(message)
        error(string.format("JSON decode error at byte %d: %s", position, message), 0)
    end

    -- Pure ASCII is valid UTF-8 by construction; only pay for the
    -- full validation scan when a high byte is present.
    if source:find("[\128-\255]") then
        local valid_length, invalid_position = utf8.len(source)
        if not valid_length then
            position = invalid_position
            fail("invalid UTF-8")
        end
    end

    local function skip_whitespace()
        while position <= length do
            local character = byte(source, position)
            if character == 32 or character == 9
                or character == 13 or character == 10 then
                position = position + 1
            else
                return
            end
        end
    end

    local function read_hex_quad()
        local digits = sub(source, position, position + 3)
        if #digits ~= 4 or not digits:match("^%x%x%x%x$") then
            fail("invalid Unicode escape")
        end
        position = position + 4
        return tonumber(digits, 16)
    end

    local function parse_string()
        if byte(source, position) ~= 34 then
            fail("expected a string")
        end
        position = position + 1

        -- Fast scan to the next quote, backslash, or control byte
        -- instead of walking the string byte by byte in Lua.
        local chunks
        local chunk_start = position
        while true do
            local stop = source:find('["\\%z\1-\31]', position)
            if not stop then
                position = length + 1
                fail("unterminated string")
            end
            local marker = byte(source, stop)
            if marker == 34 then
                position = stop + 1
                if not chunks then
                    return sub(source, chunk_start, stop - 1)
                end
                chunks[#chunks + 1] = sub(source, chunk_start, stop - 1)
                return table.concat(chunks)
            elseif marker == 92 then
                chunks = chunks or {}
                chunks[#chunks + 1] = sub(source, chunk_start, stop - 1)
                position = stop + 1
                local escape = sub(source, position, position)
                local replacement = ESCAPE_REPLACEMENTS[escape]
                if replacement then
                    chunks[#chunks + 1] = replacement
                    position = position + 1
                elseif escape == "u" then
                    position = position + 1
                    local codepoint = read_hex_quad()
                    if codepoint >= 0xd800 and codepoint <= 0xdbff then
                        if sub(source, position, position + 1) ~= "\\u" then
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
            else
                position = stop
                fail("unescaped control character")
            end
        end
    end

    local function is_digit(at)
        local value = byte(source, at)
        return value ~= nil and value >= 48 and value <= 57
    end

    local function parse_number()
        local start = position
        if byte(source, position) == 45 then
            position = position + 1
        end

        local first_digit = byte(source, position)
        if first_digit == 48 then
            position = position + 1
            if is_digit(position) then
                fail("leading zero in number")
            end
        elseif first_digit ~= nil
            and first_digit >= 49 and first_digit <= 57 then
            repeat
                position = position + 1
            until not is_digit(position)
        else
            fail("invalid number")
        end

        if byte(source, position) == 46 then
            position = position + 1
            if not is_digit(position) then
                fail("fraction requires a digit")
            end
            repeat
                position = position + 1
            until not is_digit(position)
        end

        local exponent = byte(source, position)
        if exponent == 101 or exponent == 69 then
            position = position + 1
            local sign = byte(source, position)
            if sign == 43 or sign == 45 then
                position = position + 1
            end
            if not is_digit(position) then
                fail("exponent requires a digit")
            end
            repeat
                position = position + 1
            until not is_digit(position)
        end

        local number = tonumber(sub(source, start, position - 1))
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
        if byte(source, position) == 93 then
            position = position + 1
            return values
        end

        while true do
            values[#values + 1] = parse_value(depth + 1)
            skip_whitespace()
            local delimiter = byte(source, position)
            if delimiter == 93 then
                position = position + 1
                return values
            elseif delimiter ~= 44 then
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
        if byte(source, position) == 125 then
            position = position + 1
            return values
        end

        while true do
            local key = parse_string()
            skip_whitespace()
            if byte(source, position) ~= 58 then
                fail("expected ':'")
            end
            position = position + 1
            skip_whitespace()
            values[key] = parse_value(depth + 1)
            skip_whitespace()

            local delimiter = byte(source, position)
            if delimiter == 125 then
                position = position + 1
                return values
            elseif delimiter ~= 44 then
                fail("expected ',' or '}'")
            end
            position = position + 1
            skip_whitespace()
        end
    end

    function parse_value(depth)
        skip_whitespace()
        local character = byte(source, position)
        if character == 34 then
            return parse_string()
        elseif character == 123 then
            if depth > max_depth then
                fail("maximum nesting depth exceeded")
            end
            return parse_object(depth)
        elseif character == 91 then
            if depth > max_depth then
                fail("maximum nesting depth exceeded")
            end
            return parse_array(depth)
        elseif character == 45
            or (character ~= nil and character >= 48 and character <= 57) then
            return parse_number()
        elseif sub(source, position, position + 3) == "true" then
            position = position + 4
            return true
        elseif sub(source, position, position + 4) == "false" then
            position = position + 5
            return false
        elseif sub(source, position, position + 3) == "null" then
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

local ENCODE_ESCAPES = {
    ['"'] = '\\"',
    ["\\"] = "\\\\",
    ["\b"] = "\\b",
    ["\f"] = "\\f",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t"
}

local function encode_string(value)
    -- One scan decides: plain ASCII without escapes needs no UTF-8
    -- validation and no gsub pass, which is most provider payload
    -- text. High bytes still go through utf8.len exactly as before.
    local special = value:find('[%z\1-\31\\"\128-\255]')
    if not special then
        return '"' .. value .. '"'
    end
    if value:byte(special) >= 128 then
        if not utf8.len(value) then
            error("JSON strings must be valid UTF-8", 0)
        end
        if not value:find('[%z\1-\31\\"]') then
            return '"' .. value .. '"'
        end
    elseif value:find("[\128-\255]") and not utf8.len(value) then
        error("JSON strings must be valid UTF-8", 0)
    end
    local escaped = value:gsub('[%z\1-\31\\"]', function(character)
        return ENCODE_ESCAPES[character]
            or string.format("\\u%04x", string.byte(character))
    end)
    return '"' .. escaped .. '"'
end

-- Object keys repeat constantly across provider payloads ("role",
-- "content", "model", ...). Cache their encoded form; the cache is
-- dropped wholesale past a bound so hostile key churn cannot grow it
-- without limit.
local encoded_key_cache = {}
local encoded_key_count = 0

local function encode_key(key)
    local encoded = encoded_key_cache[key]
    if encoded then
        return encoded
    end
    encoded = encode_string(key)
    if encoded_key_count >= 512 then
        encoded_key_cache = {}
        encoded_key_count = 0
    end
    encoded_key_cache[key] = encoded
    encoded_key_count = encoded_key_count + 1
    return encoded
end

---@param value any
---@return string
function JSON.encode(value)
    local active_tables = {}
    local buffer = {}

    local function encode(current, depth)
        local value_type = type(current)
        if current == NULL or value_type == "nil" then
            buffer[#buffer + 1] = "null"
            return
        elseif value_type == "boolean" then
            buffer[#buffer + 1] = current and "true" or "false"
            return
        elseif value_type == "number" then
            if current ~= current
                or current == math.huge
                or current == -math.huge then
                error("JSON cannot encode a non-finite number", 0)
            end
            if math.type(current) == "integer" then
                buffer[#buffer + 1] = tostring(current)
            else
                buffer[#buffer + 1] = string.format("%.17g", current)
            end
            return
        elseif value_type == "string" then
            buffer[#buffer + 1] = encode_string(current)
            return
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
        local marked_array = metatable == ARRAY_METATABLE
            or (type(metatable) == "table"
                and rawget(metatable, "__aither_array") == true)

        -- Single classification pass: collect keys once and decide
        -- array versus object from them, instead of a dense-array
        -- scan followed by a second key scan.
        local keys = {}
        local count = 0
        local maximum = 0
        local all_integer_keys = true
        local all_string_keys = true
        for key in pairs(current) do
            count = count + 1
            keys[count] = key
            if type(key) == "number" then
                all_string_keys = false
                if key < 1 or key % 1 ~= 0 then
                    all_integer_keys = false
                elseif key > maximum then
                    maximum = key
                end
            elseif type(key) == "string" then
                all_integer_keys = false
            else
                all_integer_keys = false
                all_string_keys = false
            end
        end

        if marked_array then
            if not all_integer_keys then
                error("JSON arrays must have positive integer keys", 0)
            end
            if count ~= maximum then
                error("JSON arrays must be dense", 0)
            end
        end

        if marked_array or (count > 0 and all_integer_keys
            and count == maximum) then
            buffer[#buffer + 1] = "["
            for index = 1, maximum do
                if index > 1 then
                    buffer[#buffer + 1] = ","
                end
                encode(current[index], depth + 1)
            end
            buffer[#buffer + 1] = "]"
        else
            if not all_string_keys then
                error("JSON object keys must be strings", 0)
            end
            table.sort(keys)
            buffer[#buffer + 1] = "{"
            for index, key in ipairs(keys) do
                if index > 1 then
                    buffer[#buffer + 1] = ","
                end
                buffer[#buffer + 1] = encode_key(key)
                buffer[#buffer + 1] = ":"
                encode(current[key], depth + 1)
            end
            buffer[#buffer + 1] = "}"
        end

        active_tables[current] = nil
    end

    encode(value, 1)
    return table.concat(buffer)
end

return JSON
