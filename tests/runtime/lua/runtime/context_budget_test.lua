local Aither = require("aither")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error, got none")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

------------------------------------------------------------------------
-- Test 1: context_budget validation (must be a positive integer)
------------------------------------------------------------------------
do
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 4,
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
    })
    runtime:start()

    assert_error(function()
        runtime:create_aitheron({ name = "a", context_budget = 0 })
    end, "positive integer")
    assert_error(function()
        runtime:create_aitheron({ name = "a", context_budget = -3 })
    end, "positive integer")
    assert_error(function()
        runtime:create_aitheron({ name = "a", context_budget = 2.5 })
    end, "positive integer")
    assert_error(function()
        runtime:create_aitheron({ name = "a", context_budget = "10" })
    end, "positive integer")

    local id = runtime:create_aitheron({ name = "valid", context_budget = 10 })
    assert(type(id) == "number" and id > 0, "expected a valid aitheron id")
    local aitheron = runtime.aitherons.aitherons[id]
    assert(aitheron.context_budget == 10)
    -- Usage state is allocated on first use; the snapshot reports zero.
    assert(aitheron.context_usage == nil)
    assert(aitheron.context_usage_history == nil)
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.context_usage == 0)
    assert(#snapshot.context_usage_history == 0)

    runtime:stop()
end

------------------------------------------------------------------------
-- Test 2: context_usage accumulates; no trim when under budget
------------------------------------------------------------------------
do
    local provider = {
        chat = function()
            return {
                model = "test",
                message = { role = "assistant", content = "reply" },
                usage = { prompt_tokens = 4, completion_tokens = 6 }
            }
        end
    }
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 4,
        debug = false,
        timeout = 3,
        total_timeout = 1,
        chat_provider = provider
    })
    runtime:start()

    local id = runtime:create_aitheron({
        name = "accumulator",
        instructions = "system instructions",
        context_budget = 100
    })

    runtime:aitheron_chat(id, { role = "user", content = "first" })
    runtime:aitheron_chat(id, { role = "user", content = "second" })

    local aitheron = runtime.aitherons.aitherons[id]
    assert(aitheron.context_usage == 20, "usage: " .. tostring(aitheron.context_usage))
    assert(#aitheron.context_usage_history == 2)
    assert(aitheron.context_usage_history[1].turn_tokens == 10)
    assert(aitheron.context_usage_history[2].total_usage == 20)

    -- read-only snapshot via the Runtime; mutating it must not affect state
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.context_budget == 100)
    assert(snapshot.context_usage == 20)
    assert(#snapshot.context_usage_history == 2)
    snapshot.context_usage = 999999
    local snapshot2 = runtime:aitheron_context_usage(id)
    assert(snapshot2.context_usage == 20, "snapshot must be read-only")

    -- under budget: nothing trimmed, both turns retained in history
    local history = aitheron.history
    assert(#history == 4, "expected 4 history messages, got " .. #history)
    assert(history[1].content == "first")
    assert(history[3].content == "second")
    assert(history[4].content == "reply")

    runtime:stop()
end

------------------------------------------------------------------------
-- Test 3: trim removes oldest turns, preserves system and latest turn
------------------------------------------------------------------------
do
    local captured = {}
    local provider = {
        chat = function(_, messages)
            captured[#captured + 1] = messages
            return {
                model = "test",
                message = { role = "assistant", content = "reply" },
                usage = { prompt_tokens = 4, completion_tokens = 6 }
            }
        end
    }
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 4,
        debug = false,
        timeout = 3,
        total_timeout = 1,
        chat_provider = provider
    })
    runtime:start()

    -- Estimated message sizes: system=7, user=4, assistant=5
    -- chat1: [sys, u1] = 11   chat2: [sys, u1, a1, u2] = 20   chat3: 29 > 25 -> trim u1
    local id = runtime:create_aitheron({
        name = "trim-agent",
        instructions = "system instructions",
        context_budget = 25
    })

    runtime:aitheron_chat(id, { role = "user", content = "first turn" })
    runtime:aitheron_chat(id, { role = "user", content = "second turn" })
    runtime:aitheron_chat(id, { role = "user", content = "third turn" })

    local last = captured[#captured]
    assert(last[1].role == "system")
    assert(last[1].content == "system instructions")

    local contents = {}
    for _, message in ipairs(last) do
        contents[#contents + 1] = tostring(message.content)
    end
    local joined = table.concat(contents, "\n")
    assert(not joined:find("first turn", 1, true), "oldest turn should be trimmed: " .. joined)
    assert(joined:find("third turn", 1, true), "latest turn should be kept: " .. joined)

    local aitheron = runtime.aitherons.aitherons[id]
    assert(aitheron.context_usage == 30, "usage: " .. tostring(aitheron.context_usage))
    assert(#aitheron.context_usage_history == 3)

    runtime:stop()
end

------------------------------------------------------------------------
-- Test 4: streamed turns record context usage exactly once, with the
-- provider usage when present and the counter fallback otherwise,
-- including the deferred-commit path
------------------------------------------------------------------------
do
    local turn = 0
    local provider = {
        chat = function()
            return {
                model = "test",
                message = { role = "assistant", content = "reply" }
            }
        end,
        chat_stream = function()
            turn = turn + 1
            local response = {
                model = "test",
                message = { role = "assistant", content = "reply" },
                finish_reason = "stop"
            }
            if turn == 1 then
                response.usage = { prompt_tokens = 4, completion_tokens = 6 }
            end
            local events = {
                { type = "delta", content = "reply" },
                { type = "completed", response = response }
            }
            local position = 0
            return {
                next = function()
                    position = position + 1
                    return events[position]
                end,
                close = function() end
            }
        end
    }
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 4,
        debug = false,
        timeout = 3,
        total_timeout = 1,
        chat_provider = provider
    })
    runtime:start()
    local id = runtime:create_aitheron({
        name = "streamed",
        instructions = "system instructions",
        context_budget = 100
    })

    local stream = runtime:aitheron_chat_stream(id, {
        role = "user", content = "first"
    })
    while stream:next() ~= nil do end
    -- Repeated terminal reads must not record the turn again.
    assert(stream:next() == nil)
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.context_usage == 10,
        "streamed usage: " .. tostring(snapshot.context_usage))
    assert(#snapshot.context_usage_history == 1)
    assert(snapshot.context_usage_history[1].turn_tokens == 10)
    assert(snapshot.context_usage_history[1].prompt_tokens == 4)
    assert(snapshot.context_usage_history[1].completion_tokens == 6)

    -- Deferred commit: usage is recorded on the terminal event, once,
    -- even though history commits afterwards and commit is retried.
    -- No provider usage, so the fallback counts the sent messages
    -- (system 7 + user 3 + assistant 5 + user 3 = 18) plus the reply
    -- (5) with the default estimator.
    local deferred = runtime.aitherons:chat_stream_deferred(id, {
        role = "user", content = "second"
    })
    local event
    repeat
        event = deferred:next()
    until event == nil or event.type == "completed"
    assert(event ~= nil and event.type == "completed")
    assert(deferred:commit_history() == true)
    assert(deferred:commit_history() == false)
    snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.context_usage == 33,
        "deferred streamed usage: " .. tostring(snapshot.context_usage))
    assert(#snapshot.context_usage_history == 2)
    assert(snapshot.context_usage_history[2].turn_tokens == 23)
    assert(snapshot.context_usage_history[2].total_usage == 33)

    runtime:stop()
end

print("context budget tests passed")
