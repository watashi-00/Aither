local JSON = require("aither.codecs.json")
local Validation = require("aither.utils.validation")

--- Token counting for Aitheron context budgets.
--
-- A token counter spec is one of:
--   * a Lua function `fun(text: string): number` supplied by the host or by
--     an extension, for example wrapping a model tokenizer;
--   * a string naming a counter registered with
--     `runtime:register_token_counter(name, fn)` before Runtime start;
--   * a table `{ bytes_per_token = number }` for a fixed byte ratio.
--
-- When no counter is configured, `fallback_count` estimates tokens from the
-- text itself. A counter that errors or returns an invalid count never fails
-- the chat turn: counting falls back to the estimate for the rest of that
-- turn and the failure is reported through the state's error callback.
local TokenCounter = {}

---@alias AitherTokenCounterSpec (fun(text: string): number)|string|{ bytes_per_token: number }

---@class AitherTokenCounter
---@field count fun(text: string): number
---@field kind "function"|"registered"|"bytes_per_token"
---@field name string? Registered name, when kind is "registered".
---@field bytes_per_token number? Fixed ratio, when kind is "bytes_per_token".

--- Conservative fallback estimate used when no counter is configured, and
-- when a configured counter fails.
--
-- ASCII text keeps the historical ratio of roughly one token per four
-- bytes, which matches English prose in common BPE vocabularies. Each
-- non-ASCII UTF-8 codepoint counts as one token instead: scripts such as
-- CJK, Cyrillic, and Arabic tokenize far denser than four bytes per token
-- (a CJK character is three UTF-8 bytes and commonly around one token), so
-- the plain byte ratio undercounts them and lets a context overflow the
-- provider limit. Counting codepoints errs on the side of trimming early.
-- Dense ASCII content (code, JSON, minified text) can still tokenize above
-- one token per four bytes; hosts that need a tighter bound should
-- configure a counter or leave headroom in the budget.
---@param text string
---@return integer
function TokenCounter.fallback_count(text)
    if type(text) ~= "string" or text == "" then
        return 0
    end
    local ascii_bytes = 0
    local non_ascii_codepoints = 0
    local index = 1
    local length = #text
    while index <= length do
        local byte = text:byte(index)
        if byte < 0x80 then
            ascii_bytes = ascii_bytes + 1
            index = index + 1
        elseif byte >= 0xc2 and byte <= 0xdf then
            non_ascii_codepoints = non_ascii_codepoints + 1
            index = index + 2
        elseif byte >= 0xe0 and byte <= 0xef then
            non_ascii_codepoints = non_ascii_codepoints + 1
            index = index + 3
        elseif byte >= 0xf0 and byte <= 0xf4 then
            non_ascii_codepoints = non_ascii_codepoints + 1
            index = index + 4
        else
            -- Invalid UTF-8 lead or continuation byte; count it as a byte.
            ascii_bytes = ascii_bytes + 1
            index = index + 1
        end
    end
    return math.ceil(ascii_bytes / 4) + non_ascii_codepoints
end

--- Validates the shape of a token counter spec. A string spec is only
-- checked to be a non-empty name here; whether that name is registered is
-- resolved when an Aitheron is created, after extensions have registered
-- their counters.
---@param spec any
---@return boolean valid
---@return string? error
function TokenCounter.validate_spec(spec)
    if spec == nil or type(spec) == "function" then
        return true
    end
    if type(spec) == "string" then
        if spec == "" then
            return false, "token_counter name must be a non-empty string"
        end
        return true
    end
    if type(spec) == "table" then
        for key in pairs(spec) do
            if key ~= "bytes_per_token" then
                return false, "token_counter contains an unsupported option: "
                    .. tostring(key)
            end
        end
        if not Validation.is_finite_positive_number(spec.bytes_per_token) then
            return false, "token_counter.bytes_per_token must be a finite positive number"
        end
        return true
    end
    return false,
        "token_counter must be a function, a registered counter name, or a table with bytes_per_token"
end

--- Resolves a spec into a counter, or nil when no counter is configured.
---@param spec AitherTokenCounterSpec?
---@param find_registered (fun(name: string): table?)?
---@return AitherTokenCounter? counter
---@return string? error
function TokenCounter.resolve(spec, find_registered)
    if spec == nil then
        return nil
    end
    local valid, validation_error = TokenCounter.validate_spec(spec)
    if not valid then
        return nil, validation_error
    end
    if type(spec) == "function" then
        return { count = spec, kind = "function" }
    end
    if type(spec) == "string" then
        local entry = find_registered and find_registered(spec) or nil
        if not entry or type(entry.count) ~= "function" then
            return nil, "Unknown token counter '" .. spec
                .. "'; register it with runtime:register_token_counter before start"
        end
        return { count = entry.count, kind = "registered", name = spec }
    end
    local bytes_per_token = spec.bytes_per_token
    return {
        count = function(text)
            return math.ceil(#text / bytes_per_token)
        end,
        kind = "bytes_per_token",
        bytes_per_token = bytes_per_token
    }
end

---@class AitherTokenCounterState
---@field counter AitherTokenCounter?
---@field failed boolean
---@field on_error (fun(message: string))?

--- Per-turn counting state. Once a counter fails, the rest of the turn uses
-- the fallback estimate instead of calling the broken counter for every
-- message; the next turn retries the counter.
---@param counter AitherTokenCounter?
---@param on_error (fun(message: string))?
---@return AitherTokenCounterState
function TokenCounter.new_state(counter, on_error)
    return {
        counter = counter,
        failed = false,
        on_error = on_error
    }
end

---@param state AitherTokenCounterState
---@param text string
---@return integer
function TokenCounter.count_text(state, text)
    if type(text) ~= "string" or text == "" then
        return 0
    end
    if not state.counter or state.failed then
        return TokenCounter.fallback_count(text)
    end
    local ok, result = pcall(state.counter.count, text)
    if ok and Validation.is_finite_number(result) and result >= 0 then
        return math.ceil(result)
    end
    state.failed = true
    if state.on_error then
        if ok then
            state.on_error(
                "token counter returned an invalid count: " .. tostring(result)
            )
        else
            state.on_error(tostring(result))
        end
    end
    return TokenCounter.fallback_count(text)
end

---@param state AitherTokenCounterState
---@param message table
---@return integer
function TokenCounter.message_tokens(state, message)
    if type(message) ~= "table" then
        return 0
    end
    local total = TokenCounter.count_text(state, message.role or "")
    if type(message.content) == "string" then
        total = total + TokenCounter.count_text(state, message.content)
    elseif type(message.content) == "table" then
        for _, block in ipairs(message.content) do
            if type(block) == "table"
                and (block.type == "text" or block.type == "reasoning")
                and type(block.text) == "string" then
                -- Reasoning text is resent with the history, so it
                -- counts against the context budget like visible text.
                total = total + TokenCounter.count_text(state, block.text)
            elseif type(block) == "table"
                and (block.type == "image" or block.type == "audio") then
                -- Media token cost is provider and model specific; a
                -- fixed estimate keeps budgets bounded and predictable
                -- instead of counting base64 bytes as text.
                total = total + 256
            end
        end
    end
    if type(message.tool_calls) == "table" then
        for _, call in ipairs(message.tool_calls) do
            if type(call) == "table" then
                total = total + TokenCounter.count_text(state, call.name or "")
                if type(call.arguments) == "table" then
                    local encoded_ok, encoded = pcall(JSON.encode, call.arguments)
                    if encoded_ok and type(encoded) == "string" then
                        total = total + TokenCounter.count_text(state, encoded)
                    end
                end
            end
        end
    end
    return total
end

---@param state AitherTokenCounterState
---@param messages table[]
---@return integer
function TokenCounter.messages_tokens(state, messages)
    local total = 0
    for _, message in ipairs(messages) do
        total = total + TokenCounter.message_tokens(state, message)
    end
    return total
end

return TokenCounter
