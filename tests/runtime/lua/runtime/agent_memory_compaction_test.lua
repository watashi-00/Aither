local Aither = require("aither")
local MemoryVectorStore = require("aither.providers.memory.vector_store")
local TokenCounter = require("aither.core.agents.token_counter")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error, got none")
    assert(tostring(err):find(expected, 1, true), tostring(err))
end

local function echo_provider(captured)
    return {
        chat = function(_, messages)
            if captured then
                captured[#captured + 1] = messages
            end
            return {
                model = "test",
                message = { role = "assistant", content = "reply" }
            }
        end
    }
end

-- Deterministic bag-of-words embedding: shared words give shared
-- dimensions, so retrieval relevance is predictable in tests.
local function word_embedding_provider()
    local function embed_one(input)
        local vector = {}
        for index = 1, 32 do
            vector[index] = 0
        end
        for word in input:lower():gmatch("[%w]+") do
            local hash = 0
            for index = 1, #word do
                hash = (hash * 31 + word:byte(index)) % 32
            end
            vector[hash + 1] = vector[hash + 1] + 1
        end
        return { vector = vector, model = "word-embedding-test" }
    end
    return {
        embed = function(_, input)
            return embed_one(input)
        end,
        embed_many = function(_, inputs)
            local responses = {}
            for index, input in ipairs(inputs) do
                responses[index] = embed_one(input)
            end
            return responses
        end
    }
end

local function new_runtime(extra)
    local config = {
        aitherons_enabled = true,
        max_resident_aitherons = 8,
        debug = false,
        timeout = 3,
        total_timeout = 3,
        chat_provider = echo_provider()
    }
    for key, value in pairs(extra or {}) do
        config[key] = value
    end
    local runtime = Aither.new(config)
    runtime:start()
    return runtime
end

------------------------------------------------------------------------
-- Compaction and memory config validation, create and create_batch
------------------------------------------------------------------------
do
    local runtime = new_runtime()

    assert_error(function()
        runtime:create_aitheron({ name = "a", compaction = true })
    end, "compaction must be a table")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            context_budget = 100,
            compaction = { summarization = "magic" }
        })
    end, "compaction.summarization must be")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            context_budget = 100,
            compaction = { keep_recent_turns = -1 }
        })
    end, "keep_recent_turns must be a non-negative integer")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            context_budget = 100,
            compaction = { enabled = "yes" }
        })
    end, "compaction.enabled must be a boolean")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            context_budget = 100,
            compaction = { unknown_option = 1 }
        })
    end, "unsupported option")
    -- Enabled compaction without a budget fails at creation.
    assert_error(function()
        runtime:create_aitheron({ name = "a", compaction = {} })
    end, "compaction requires context_budget")
    -- Disabled compaction does not require a budget.
    local disabled_id = runtime:create_aitheron({
        name = "disabled-compaction",
        compaction = { enabled = false }
    })
    local disabled = runtime.aitherons.aitherons[disabled_id]
    assert(disabled.compaction.enabled == false)
    assert(disabled.compaction.summarization == "provider")
    assert(disabled.compaction.keep_recent_turns == 4)

    -- Memory prerequisites fail at creation with a clear error each.
    assert_error(function()
        runtime:create_aitheron({ name = "a", memory = {} })
    end, "memory requires a stable session_id")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            session_id = "s1",
            memory = {}
        })
    end, "memory requires a configured vector_store")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            session_id = "s1",
            memory = { write_policy = "silent" }
        })
    end, "memory.write_policy must be")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            session_id = "s1",
            memory = { retrieve_limit = 0 }
        })
    end, "memory.retrieve_limit must be a positive integer")
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            session_id = "s1",
            memory = { unknown_option = true }
        })
    end, "unsupported option")
    -- Disabled memory needs no prerequisites.
    local memory_disabled_id = runtime:create_aitheron({
        name = "disabled-memory",
        memory = { enabled = false }
    })
    assert(runtime.aitherons.aitherons[memory_disabled_id].memory.enabled
        == false)

    -- The batch path validates the same way, per item.
    local results = runtime:create_aitherons_batch({
        { name = "batch-no-budget", compaction = {} },
        { name = "batch-no-session", memory = {} },
        {
            name = "batch-ok",
            context_budget = 100,
            compaction = { summarization = "deterministic" }
        }
    })
    assert(results[1].error:find("compaction requires context_budget", 1, true),
        tostring(results[1].error))
    assert(results[2].error:find("memory requires a stable session_id", 1, true),
        tostring(results[2].error))
    assert(results[3].id ~= nil, tostring(results[3].error))
    local batch_ok = runtime.aitherons.aitherons[results[3].id]
    assert(batch_ok.compaction.enabled == true)
    assert(batch_ok.compaction.summarization == "deterministic")

    runtime:stop()
end

do
    -- Vector store present but no embedding provider.
    local runtime = new_runtime({
        vector_store = MemoryVectorStore.new()
    })
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            session_id = "s1",
            memory = {}
        })
    end, "memory requires a configured embedding_provider")
    runtime:stop()
end

do
    -- Vector store without metadata filter support cannot isolate memory.
    local runtime = new_runtime({
        embedding_provider = word_embedding_provider(),
        vector_store = {
            upsert = function() end,
            search = function() return {} end
        }
    })
    assert_error(function()
        runtime:create_aitheron({
            name = "a",
            session_id = "s1",
            memory = {}
        })
    end, "metadata filter support")
    local results = runtime:create_aitherons_batch({
        { name = "a", session_id = "s1", memory = {} }
    })
    assert(results[1].error:find("metadata filter support", 1, true),
        tostring(results[1].error))
    runtime:stop()
end


------------------------------------------------------------------------
-- Compaction: long session stays within budget, recent turns verbatim
------------------------------------------------------------------------
local function turn_text(index)
    return "marker" .. index .. " " .. string.rep("filler ", 12)
end

local function messages_tokens(messages)
    return TokenCounter.messages_tokens(TokenCounter.new_state(nil), messages)
end

local function joined_contents(messages)
    local contents = {}
    for _, message in ipairs(messages) do
        contents[#contents + 1] = tostring(message.content)
    end
    return table.concat(contents, "\n")
end

do
    local chat_calls = {}
    local summarization_calls = 0
    local provider = {
        chat = function(_, messages)
            if messages[1].content:find("summarize earlier", 1, true) then
                summarization_calls = summarization_calls + 1
                return {
                    model = "test",
                    message = {
                        role = "assistant",
                        content = "condensed facts from earlier turns"
                    }
                }
            end
            chat_calls[#chat_calls + 1] = messages
            return {
                model = "test",
                message = { role = "assistant", content = "reply" }
            }
        end
    }
    local runtime = new_runtime({ chat_provider = provider })
    local id = runtime:create_aitheron({
        name = "long-session",
        instructions = "You are helpful.",
        context_budget = 160,
        compaction = { summarization = "provider", keep_recent_turns = 2 }
    })

    for index = 1, 12 do
        runtime:aitheron_chat(id, { role = "user", content = turn_text(index) })
    end

    assert(summarization_calls >= 1, "provider summarization should run")
    for _, messages in ipairs(chat_calls) do
        assert(messages_tokens(messages) <= 160,
            "sent context exceeds budget: " .. messages_tokens(messages))
    end
    local last = chat_calls[#chat_calls]
    local joined = joined_contents(last)
    assert(joined:find("Summary of earlier conversation", 1, true), joined)
    assert(joined:find("condensed facts from earlier turns", 1, true), joined)
    -- Recent turns are preserved verbatim.
    assert(joined:find(turn_text(11), 1, true), joined)
    assert(joined:find(turn_text(12), 1, true), joined)
    -- Compacted turns left the resident history.
    local aitheron = runtime.aitherons.aitherons[id]
    assert(not joined_contents(aitheron.history):find("marker1 ", 1, true))

    -- Token accounting shows the compaction savings.
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.compaction.enabled == true)
    assert(snapshot.compaction_stats.count >= 1)
    assert(snapshot.compaction_stats.turns_compacted >= 1)
    assert(snapshot.compaction_stats.tokens_saved > 0,
        "tokens_saved: " .. snapshot.compaction_stats.tokens_saved)
    assert(snapshot.compaction_stats.last_tokens_before > 160)
    assert(snapshot.compaction_stats.last_tokens_after <= 160)
    assert(snapshot.compaction_stats.summarization_failures == 0)
    local event = snapshot.context_events[#snapshot.context_events]
    assert(event.type == "compaction")
    assert(event.summarization == "provider")
    assert(event.fallback == false)
    assert(event.tokens_saved > 0)
    -- Snapshot is a copy.
    snapshot.compaction_stats.count = 999
    assert(runtime:aitheron_context_usage(id).compaction_stats.count ~= 999)

    runtime:stop()
end

------------------------------------------------------------------------
-- Compaction: provider summarization failure falls back deterministically
------------------------------------------------------------------------
do
    local chat_calls = {}
    local provider = {
        chat = function(_, messages)
            if messages[1].content:find("summarize earlier", 1, true) then
                error("summarizer unavailable")
            end
            chat_calls[#chat_calls + 1] = messages
            return {
                model = "test",
                message = { role = "assistant", content = "reply" }
            }
        end
    }
    local runtime = new_runtime({ chat_provider = provider })
    local id = runtime:create_aitheron({
        name = "fallback",
        instructions = "You are helpful.",
        context_budget = 140,
        compaction = { summarization = "provider", keep_recent_turns = 1 }
    })
    for index = 1, 6 do
        runtime:aitheron_chat(id, { role = "user", content = turn_text(index) })
    end
    local last = chat_calls[#chat_calls]
    assert(messages_tokens(last) <= 140,
        "fallback context exceeds budget: " .. messages_tokens(last))
    local joined = joined_contents(last)
    assert(joined:find("Summary of earlier conversation", 1, true), joined)
    assert(joined:find("user: marker", 1, true),
        "extractive fallback lines expected: " .. joined)

    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.compaction_stats.count >= 1)
    assert(snapshot.compaction_stats.summarization_failures >= 1)
    local event = snapshot.context_events[#snapshot.context_events]
    assert(event.type == "compaction")
    assert(event.requested_summarization == "provider")
    assert(event.summarization == "deterministic")
    assert(event.fallback == true)
    assert(event.fallback_error:find("summarizer unavailable", 1, true),
        tostring(event.fallback_error))
    runtime:stop()
end

do
    -- An empty provider summary is invalid and also falls back.
    local provider = {
        chat = function(_, messages)
            if messages[1].content:find("summarize earlier", 1, true) then
                return {
                    model = "test",
                    message = { role = "assistant", content = "   " }
                }
            end
            return {
                model = "test",
                message = { role = "assistant", content = "reply" }
            }
        end
    }
    local runtime = new_runtime({ chat_provider = provider })
    local id = runtime:create_aitheron({
        name = "empty-summary",
        instructions = "You are helpful.",
        context_budget = 140,
        compaction = { keep_recent_turns = 1 }
    })
    for index = 1, 6 do
        runtime:aitheron_chat(id, { role = "user", content = turn_text(index) })
    end
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.compaction_stats.summarization_failures >= 1)
    assert(runtime.aitherons.aitherons[id].compacted_summary ~= nil)
    runtime:stop()
end

------------------------------------------------------------------------
-- Compaction: deterministic mode and summarization off
------------------------------------------------------------------------
do
    local captured = {}
    local runtime = new_runtime({ chat_provider = echo_provider(captured) })
    local id = runtime:create_aitheron({
        name = "deterministic",
        instructions = "You are helpful.",
        context_budget = 140,
        compaction = { summarization = "deterministic", keep_recent_turns = 1 }
    })
    for index = 1, 6 do
        runtime:aitheron_chat(id, { role = "user", content = turn_text(index) })
    end
    local last = captured[#captured]
    assert(messages_tokens(last) <= 140)
    assert(joined_contents(last):find("user: marker", 1, true))
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.compaction_stats.count >= 1)
    assert(snapshot.compaction_stats.summarization_failures == 0)
    runtime:stop()
end

do
    local captured = {}
    local runtime = new_runtime({ chat_provider = echo_provider(captured) })
    local id = runtime:create_aitheron({
        name = "summarization-off",
        instructions = "You are helpful.",
        context_budget = 140,
        compaction = { summarization = "off", keep_recent_turns = 1 }
    })
    for index = 1, 6 do
        runtime:aitheron_chat(id, { role = "user", content = turn_text(index) })
    end
    local last = captured[#captured]
    assert(messages_tokens(last) <= 140)
    local joined = joined_contents(last)
    assert(not joined:find("Summary of earlier conversation", 1, true), joined)
    assert(not joined:find("marker1 ", 1, true), joined)
    assert(joined:find(turn_text(6), 1, true), joined)
    assert(runtime.aitherons.aitherons[id].compacted_summary == nil)
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.compaction_stats.count >= 1)
    local event = snapshot.context_events[#snapshot.context_events]
    assert(event.summarization == "off")
    assert(event.fallback == false)
    runtime:stop()
end

do
    -- Under budget nothing compacts; disabled compaction keeps the
    -- historical silent trim with no summary and no stats.
    local captured = {}
    local runtime = new_runtime({ chat_provider = echo_provider(captured) })
    local under_id = runtime:create_aitheron({
        name = "under-budget",
        instructions = "You are helpful.",
        context_budget = 10000,
        compaction = { summarization = "deterministic", keep_recent_turns = 1 }
    })
    runtime:aitheron_chat(under_id, { role = "user", content = turn_text(1) })
    runtime:aitheron_chat(under_id, { role = "user", content = turn_text(2) })
    local under_snapshot = runtime:aitheron_context_usage(under_id)
    assert(under_snapshot.compaction_stats.count == 0)
    assert(#under_snapshot.context_events == 0)

    local disabled_id = runtime:create_aitheron({
        name = "compaction-disabled",
        instructions = "You are helpful.",
        context_budget = 60,
        compaction = { enabled = false }
    })
    for index = 1, 4 do
        runtime:aitheron_chat(
            disabled_id, { role = "user", content = turn_text(index) })
    end
    local disabled_snapshot = runtime:aitheron_context_usage(disabled_id)
    assert(disabled_snapshot.compaction_stats.count == 0)
    assert(runtime.aitherons.aitherons[disabled_id].compacted_summary == nil)
    assert(not joined_contents(captured[#captured])
        :find("Summary of earlier conversation", 1, true))
    runtime:stop()
end

print("agent memory compaction tests passed")
