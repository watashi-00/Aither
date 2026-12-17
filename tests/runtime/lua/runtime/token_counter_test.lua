local Aither = require("aither")
local TokenCounter = require("aither.core.agents.token_counter")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error, got none")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local function new_runtime(extra)
    local config = {
        aitherons_enabled = true,
        max_resident_aitherons = 8,
        debug = false,
        timeout = 3,
        total_timeout = 1,
        chat_provider = {
            chat = function()
                return {
                    model = "test",
                    message = { role = "assistant", content = "ok" }
                }
            end
        }
    }
    for key, value in pairs(extra or {}) do
        config[key] = value
    end
    return Aither.new(config)
end

------------------------------------------------------------------------
-- Test 1: fallback estimate keeps the ASCII ratio and weights
-- non-ASCII codepoints at one token each
------------------------------------------------------------------------
do
    assert(TokenCounter.fallback_count("") == 0)
    assert(TokenCounter.fallback_count("hello world") == 3) -- ceil(11 / 4)
    assert(TokenCounter.fallback_count("system instructions") == 5)
    -- Ten CJK characters: 30 UTF-8 bytes, counted as 10 tokens instead of
    -- the 8 the plain byte ratio would produce.
    local cjk = string.rep("\u{4f60}", 10)
    assert(#cjk == 30)
    assert(TokenCounter.fallback_count(cjk) == 10)
    -- Accented Latin: a + c-cedilla + a-tilde + o = 2 ASCII bytes and
    -- 2 non-ASCII codepoints.
    assert(TokenCounter.fallback_count("a\u{00e7}\u{00e3}o") == 3)
    -- Emoji are single codepoints.
    assert(TokenCounter.fallback_count("\u{1f600}\u{1f600}") == 2)
    -- Invalid UTF-8 bytes degrade to the byte ratio instead of erroring.
    assert(TokenCounter.fallback_count("\255\255\255\255") == 1)
end

------------------------------------------------------------------------
-- Test 2: tool call name and arguments are counted
------------------------------------------------------------------------
do
    local state = TokenCounter.new_state(nil)
    local plain = TokenCounter.message_tokens(state, {
        role = "assistant",
        content = ""
    })
    local with_call = TokenCounter.message_tokens(state, {
        role = "assistant",
        content = "",
        tool_calls = {
            { id = "1", name = "get_weather", arguments = { city = "Springfield" } }
        }
    })
    assert(with_call > plain, "tool call payload must be counted")
end

------------------------------------------------------------------------
-- Test 3: a host function counter drives trimming and usage estimates
------------------------------------------------------------------------
do
    local captured = {}
    local runtime = new_runtime({
        chat_provider = {
            chat = function(_, messages)
                captured[#captured + 1] = messages
                return {
                    model = "test",
                    message = { role = "assistant", content = "reply" }
                }
            end
        }
    })
    runtime:start()

    -- Byte-exact counter: system=25, user turns=14/15/14, assistant=14.
    -- The third turn totals 82, so budget 68 trims the oldest turn; the
    -- fallback estimate (~29 total) would never trim at this budget.
    local id = runtime:create_aitheron({
        name = "counted",
        instructions = "system instructions",
        context_budget = 68,
        token_counter = function(text)
            return #text
        end
    })

    runtime:aitheron_chat(id, { role = "user", content = "first turn" })
    runtime:aitheron_chat(id, { role = "user", content = "second turn" })
    runtime:aitheron_chat(id, { role = "user", content = "third turn" })

    local contents = {}
    for _, message in ipairs(captured[#captured]) do
        contents[#contents + 1] = tostring(message.content)
    end
    local joined = table.concat(contents, "\n")
    assert(not joined:find("first turn", 1, true), "oldest turn should be trimmed: " .. joined)
    assert(joined:find("second turn", 1, true), "second turn should be kept: " .. joined)
    assert(joined:find("third turn", 1, true), "latest turn should be kept: " .. joined)

    -- No provider usage, so usage is counted: 53 + 82 + 82.
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.context_usage == 217, "usage: " .. tostring(snapshot.context_usage))
    assert(snapshot.token_counter.kind == "function")
    assert(snapshot.token_counter_errors == 0)

    runtime:stop()
end

------------------------------------------------------------------------
-- Test 4: registered counters, Runtime default, and per-Aitheron override
------------------------------------------------------------------------
do
    local runtime = new_runtime({ token_counter = "half-bytes" })
    runtime:register_token_counter("half-bytes", function(text)
        return math.ceil(#text / 2)
    end)
    assert(runtime:list_token_counters()[1] == "half-bytes")
    runtime:start()

    local default_id = runtime:create_aitheron({ name = "default" })
    local snapshot = runtime:aitheron_context_usage(default_id)
    assert(snapshot.token_counter.kind == "registered")
    assert(snapshot.token_counter.name == "half-bytes")

    local ratio_id = runtime:create_aitheron({
        name = "ratio",
        token_counter = { bytes_per_token = 1 }
    })
    snapshot = runtime:aitheron_context_usage(ratio_id)
    assert(snapshot.token_counter.kind == "bytes_per_token")
    assert(snapshot.token_counter.bytes_per_token == 1)

    local named_id = runtime:create_aitheron({
        name = "named",
        token_counter = "half-bytes"
    })
    snapshot = runtime:aitheron_context_usage(named_id)
    assert(snapshot.token_counter.kind == "registered")

    -- Registration is frozen after start, like providers and tools.
    assert_error(function()
        runtime:register_token_counter("late", function()
            return 1
        end)
    end, "registry_frozen")

    runtime:stop()
end

------------------------------------------------------------------------
-- Test 5: misconfiguration fails clearly at start or creation time
------------------------------------------------------------------------
do
    -- Unknown Runtime-level default fails start; registering the counter
    -- afterwards still allows the Runtime to start.
    local runtime = new_runtime({ token_counter = "missing" })
    assert_error(function()
        runtime:start()
    end, "Unknown token counter 'missing'")
    runtime:register_token_counter("missing", function(text)
        return #text
    end)
    runtime:start()

    assert_error(function()
        runtime:create_aitheron({ name = "a", token_counter = "nope" })
    end, "Unknown token counter 'nope'")
    assert_error(function()
        runtime:create_aitheron({ name = "a", token_counter = 42 })
    end, "token_counter must be a function")
    assert_error(function()
        runtime:create_aitheron({ name = "a", token_counter = "" })
    end, "non-empty string")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            token_counter = { bytes_per_token = 0 }
        })
    end, "bytes_per_token must be a finite positive number")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            token_counter = { bytes_per_token = 2, chars_per_token = 4 }
        })
    end, "unsupported option")

    -- Batch creation reports the bad counter per item.
    local results = runtime:create_aitherons_batch({
        { name = "good", token_counter = "missing" },
        { name = "bad", token_counter = "nope" }
    })
    assert(results[1].id ~= nil, "valid batch item should be created")
    assert(results[2].error ~= nil
        and results[2].error:find("Unknown token counter", 1, true),
        tostring(results[2].error))

    runtime:stop()

    -- Invalid Runtime-level spec fails config validation.
    assert_error(function()
        new_runtime({ token_counter = { bytes_per_token = -1 } })
    end, "bytes_per_token")

    -- Duplicate registration is rejected.
    local duplicate = new_runtime()
    duplicate:register_token_counter("twice", function()
        return 1
    end)
    assert_error(function()
        duplicate:register_token_counter("twice", function()
            return 2
        end)
    end, "registry_duplicate")
    assert_error(function()
        duplicate:register_token_counter("not-a-function", 42)
    end, "must be a function")
end

------------------------------------------------------------------------
-- Test 6: a failing counter never fails the chat; fallback is used and
-- the failure is recorded once per turn
------------------------------------------------------------------------
do
    local runtime = new_runtime()
    runtime:start()
    local id = runtime:create_aitheron({
        name = "broken",
        instructions = "sys",
        context_budget = 100,
        token_counter = function()
            error("tokenizer exploded")
        end
    })

    local response = runtime:aitheron_chat(id, { role = "user", content = "hello world" })
    assert(response.message.content == "ok")
    local snapshot = runtime:aitheron_context_usage(id)
    -- Fallback estimate: messages 3 + 4, response 4.
    assert(snapshot.context_usage == 11, "usage: " .. tostring(snapshot.context_usage))
    assert(snapshot.token_counter_errors == 1)
    assert(snapshot.token_counter_last_error:find("tokenizer exploded", 1, true))

    runtime:aitheron_chat(id, { role = "user", content = "hello world" })
    snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.context_usage == 30, "usage: " .. tostring(snapshot.context_usage))
    assert(snapshot.token_counter_errors == 2, "counter is retried next turn")

    runtime:stop()
end

------------------------------------------------------------------------
-- Test 7: invalid counter returns fall back; a recovered counter is used
-- again on the next turn
------------------------------------------------------------------------
do
    local runtime = new_runtime()
    runtime:start()

    local invalid_id = runtime:create_aitheron({
        name = "invalid",
        instructions = "sys",
        token_counter = function()
            return -1
        end
    })
    runtime:aitheron_chat(invalid_id, { role = "user", content = "hello world" })
    local snapshot = runtime:aitheron_context_usage(invalid_id)
    assert(snapshot.context_usage == 11, "usage: " .. tostring(snapshot.context_usage))
    assert(snapshot.token_counter_errors == 1)
    assert(snapshot.token_counter_last_error:find("invalid count", 1, true))

    local calls = 0
    local flaky_id = runtime:create_aitheron({
        name = "flaky",
        instructions = "sys",
        token_counter = function(text)
            calls = calls + 1
            if calls == 1 then
                error("not ready")
            end
            return #text * 10
        end
    })
    runtime:aitheron_chat(flaky_id, { role = "user", content = "hello world" })
    runtime:aitheron_chat(flaky_id, { role = "user", content = "hello world" })
    snapshot = runtime:aitheron_context_usage(flaky_id)
    -- First turn fell back (11); second turn counted at 10x bytes (610).
    assert(snapshot.context_usage == 621, "usage: " .. tostring(snapshot.context_usage))
    assert(snapshot.token_counter_errors == 1)

    runtime:stop()
end

print("token counter tests passed")
