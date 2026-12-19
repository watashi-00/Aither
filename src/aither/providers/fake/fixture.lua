local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")

--- Recorded-conversation fixture format shared by the recorder and the fake
--- provider's replay mode.
---
--- A fixture is a plain JSON-compatible table:
---
---     {
---         version = 1,
---         kind = "aither.recorded_conversation",
---         provider = "ollama", -- optional, informational
---         model = "llama3.2",  -- optional, informational
---         exchanges = {
---             {
---                 request = { messages = { ... } },
---                 response = { model = "...", message = { ... } }
---             },
---             {
---                 request = { messages = { ... } },
---                 error = { kind = "upstream_http", message = "..." }
---             },
---             {
---                 request = { messages = { ... } },
---                 stream = { deltas = { "Hel", "lo" }, response = { ... } }
---             }
---         }
---     }
---
--- Each exchange carries exactly one outcome: `response`, `error`, or
--- `stream` (which itself ends in a `response` or an `error`). Replay
--- consumes exchanges in order and returns deep copies, so a recorded
--- conversation replays byte-identical responses in every SDK.
local Fixture = {}

Fixture.VERSION = 1
Fixture.KIND = "aither.recorded_conversation"
Fixture.REDACTED = "[redacted]"

-- Matched as a whole key or a `_`-delimited component, so usage counters
-- such as `prompt_tokens` are not mistaken for credentials.
local SECRET_KEY_PARTS = {
    "api_key",
    "apikey",
    "authorization",
    "credential",
    "credentials",
    "password",
    "secret",
    "token"
}

--- Deep-copy a JSON-compatible value. Tables keep their array/object shape;
--- the JSON null sentinel and scalars are returned as-is.
---@param value any
---@return any
function Fixture.deep_copy(value)
    if type(value) ~= "table" or value == JSON.null then
        return value
    end
    local copy = {}
    for key, entry in pairs(value) do
        copy[key] = Fixture.deep_copy(entry)
    end
    if JSON.is_array(value) then
        return JSON.array(copy)
    end
    return copy
end

local SENSITIVE_KEYS = {
    provider_state = true,
    signature = true,
    encrypted_content = true,
    redacted_data = true
}

local function is_sensitive_entry(table_value, key)
    if SENSITIVE_KEYS[key] then
        return true
    end
    if type(table_value) == "table" then
        if key == "data"
            and (table_value.type == "image"
                or table_value.type == "audio") then
            return true
        end
        if key == "text" and table_value.type == "reasoning" then
            return true
        end
    end
    return false
end

--- Structural equality for JSON-compatible values. A recorded
--- `[redacted]` sensitive field (inline media data, reasoning text,
--- provider state) matches any actual value, because fixtures never
--- store those payloads; every other field must match exactly.
---@param left any Actual value.
---@param right any Recorded value.
---@return boolean
function Fixture.deep_equal(left, right)
    if left == right then
        return true
    end
    if type(left) ~= "table" or type(right) ~= "table"
        or left == JSON.null or right == JSON.null then
        return false
    end
    for key, entry in pairs(left) do
        if right[key] == Fixture.REDACTED
            and is_sensitive_entry(left, key) then
            -- Redacted at record time; the payload is not comparable.
        elseif not Fixture.deep_equal(entry, right[key]) then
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

local function is_secret_key(key)
    if type(key) ~= "string" then
        return false
    end
    local normalized = key:lower()
    for _, part in ipairs(SECRET_KEY_PARTS) do
        if normalized == part
            or normalized:sub(1, #part + 1) == part .. "_"
            or normalized:sub(-#part - 1) == "_" .. part then
            return true
        end
    end
    return false
end

local function redact_string(value, literal_secrets)
    local result = value
    for _, secret in ipairs(literal_secrets or {}) do
        if type(secret) == "string" and secret ~= "" then
            local escaped = secret:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%1")
            result = result:gsub(escaped, Fixture.REDACTED)
        end
    end
    result = result:gsub(
        "[Bb]earer%s+[A-Za-z0-9._~+/%-]+=*",
        "Bearer " .. Fixture.REDACTED
    )
    result = result:gsub("sk%-[A-Za-z0-9_%-][A-Za-z0-9_%-]+", function(match)
        if #match >= 19 then
            return Fixture.REDACTED
        end
        return match
    end)
    return result
end

--- Return a redacted deep copy of a value for storage in a fixture.
---
--- Object entries whose key looks like a credential (`api_key`,
--- `authorization`, `token`, `secret`, `password`, `credential`, ...) are
--- replaced with `[redacted]`. String values have bearer tokens, `sk-...`
--- style keys, and any caller-supplied literal secrets scrubbed. Values that
--- cannot appear in JSON (functions, userdata, threads) are dropped from
--- objects and rejected inside arrays, so recorded requests stay
--- serializable even when they carry callbacks such as `on_retry`.
---
---@param value any
---@param literal_secrets string[]? Exact secret strings to scrub anywhere.
---@return any
function Fixture.redact(value, literal_secrets)
    if type(value) == "string" then
        return redact_string(value, literal_secrets)
    end
    if type(value) ~= "table" or value == JSON.null then
        local value_type = type(value)
        if value_type == "function" or value_type == "userdata"
            or value_type == "thread" then
            return nil
        end
        return value
    end

    local is_array, count = Validation.is_dense_array(value)
    local result = {}
    if is_array then
        for index = 1, count do
            local entry = Fixture.redact(value[index], literal_secrets)
            if entry == nil then
                error(
                    "recorded fixture values must be JSON-compatible; "
                        .. "array entry " .. index .. " is not",
                    2
                )
            end
            result[index] = entry
        end
        if JSON.is_array(value) then
            return JSON.array(result)
        end
        return result
    end

    for key, entry in pairs(value) do
        if is_secret_key(key) or is_sensitive_entry(value, key) then
            -- Inline media, reasoning text, and provider state are
            -- never stored in a fixture, exactly like credentials.
            result[key] = Fixture.REDACTED
        else
            local redacted = Fixture.redact(entry, literal_secrets)
            if redacted ~= nil then
                result[key] = redacted
            end
        end
    end
    return result
end

local function validate_exchange(exchange, index)
    local label = "recorded fixture exchange " .. index
    if type(exchange) ~= "table" then
        return label .. " must be a table"
    end
    if type(exchange.request) ~= "table"
        or type(exchange.request.messages) ~= "table" then
        return label .. " must carry request.messages"
    end

    local outcomes = 0
    for _, name in ipairs({ "response", "error", "stream" }) do
        if exchange[name] ~= nil then
            outcomes = outcomes + 1
        end
    end
    if outcomes ~= 1 then
        return label .. " must carry exactly one of response, error, or stream"
    end
    if exchange.response ~= nil and type(exchange.response) ~= "table" then
        return label .. ".response must be a table"
    end
    if exchange.error ~= nil and type(exchange.error) ~= "table" then
        return label .. ".error must be a table"
    end
    if exchange.stream ~= nil then
        local stream = exchange.stream
        if type(stream) ~= "table" or type(stream.deltas) ~= "table" then
            return label .. ".stream must carry a deltas array"
        end
        for delta_index, delta in ipairs(stream.deltas) do
            if type(delta) ~= "string" then
                return label .. ".stream.deltas[" .. delta_index
                    .. "] must be a string"
            end
        end
        if stream.reasoning_deltas ~= nil then
            if type(stream.reasoning_deltas) ~= "table" then
                return label .. ".stream.reasoning_deltas must be an array"
            end
            for delta_index, delta in ipairs(stream.reasoning_deltas) do
                if type(delta) ~= "string" then
                    return label .. ".stream.reasoning_deltas["
                        .. delta_index .. "] must be a string"
                end
            end
        end
        local stream_outcomes = 0
        if stream.response ~= nil then
            stream_outcomes = stream_outcomes + 1
        end
        if stream.error ~= nil then
            stream_outcomes = stream_outcomes + 1
        end
        if stream_outcomes ~= 1 then
            return label
                .. ".stream must carry exactly one of response or error"
        end
    end
    return nil
end

--- Validate a fixture table. Returns true, or false plus a message.
---@param fixture any
---@return boolean, string?
function Fixture.validate(fixture)
    if type(fixture) ~= "table" then
        return false, "recorded fixture must be a table"
    end
    if fixture.version ~= Fixture.VERSION then
        return false, "recorded fixture version must be " .. Fixture.VERSION
    end
    if fixture.kind ~= nil and fixture.kind ~= Fixture.KIND then
        return false, "recorded fixture kind must be '" .. Fixture.KIND .. "'"
    end
    if type(fixture.exchanges) ~= "table" then
        return false, "recorded fixture must carry an exchanges array"
    end
    local is_dense, count = Validation.is_dense_array(fixture.exchanges)
    if not is_dense then
        return false, "recorded fixture exchanges must be a dense array"
    end
    for index = 1, count do
        local message = validate_exchange(fixture.exchanges[index], index)
        if message then
            return false, message
        end
    end
    return true
end

--- Load and validate a fixture from a JSON file.
---@param path string
---@return table
function Fixture.load(path)
    if not Validation.is_non_empty_string(path) then
        error("recorded fixture path must be a non-empty string", 2)
    end
    local file, open_error = io.open(path, "rb")
    if not file then
        error(
            "Unable to open recorded fixture '" .. path .. "': "
                .. tostring(open_error),
            2
        )
    end
    local contents = file:read("*a")
    file:close()
    if type(contents) ~= "string" then
        error("Unable to read recorded fixture '" .. path .. "'", 2)
    end
    local ok, fixture = pcall(JSON.decode, contents)
    if not ok then
        error(
            "Recorded fixture '" .. path .. "' is not valid JSON: "
                .. tostring(fixture),
            2
        )
    end
    local valid, message = Fixture.validate(fixture)
    if not valid then
        error("Recorded fixture '" .. path .. "': " .. message, 2)
    end
    return fixture
end

--- Write a fixture to a JSON file. Keys are sorted by the JSON codec, so
--- saving the same fixture always produces the same bytes.
---@param path string
---@param fixture table
function Fixture.save(path, fixture)
    if not Validation.is_non_empty_string(path) then
        error("recorded fixture path must be a non-empty string", 2)
    end
    local valid, message = Fixture.validate(fixture)
    if not valid then
        error("Cannot save recorded fixture: " .. message, 2)
    end
    local file, open_error = io.open(path, "wb")
    if not file then
        error(
            "Unable to open recorded fixture '" .. path
                .. "' for writing: " .. tostring(open_error),
            2
        )
    end
    file:write(JSON.encode(fixture))
    file:write("\n")
    file:close()
end

return Fixture
