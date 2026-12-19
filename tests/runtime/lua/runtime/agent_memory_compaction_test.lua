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
    local disabled = runtime:aitheron_context_usage(disabled_id).compaction
    assert(disabled.enabled == false)
    assert(disabled.summarization == "provider")
    assert(disabled.keep_recent_turns == 4)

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
    assert(runtime:aitheron_context_usage(memory_disabled_id).memory.enabled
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
    local batch_ok = runtime:aitheron_context_usage(results[3].id).compaction
    assert(batch_ok.enabled == true)
    assert(batch_ok.summarization == "deterministic")

    -- Observability state is allocated on first use: a fresh resident
    -- carries no stats or event tables, and the snapshot still reports
    -- zeroed stats that the caller cannot mutate back into the Runtime.
    local fresh_id = runtime:create_aitheron({ name = "fresh" })
    local fresh = runtime.aitherons.aitherons[fresh_id]
    assert(fresh.compaction_stats == nil)
    assert(fresh.memory_stats == nil)
    assert(fresh.context_events == nil)
    assert(fresh.context_usage_history == nil)
    assert(fresh.flags == nil)
    local fresh_snapshot = runtime:aitheron_context_usage(fresh_id)
    assert(fresh_snapshot.context_usage == 0)
    assert(fresh_snapshot.compaction == nil)
    assert(fresh_snapshot.memory == nil)
    assert(fresh_snapshot.compaction_stats.count == 0)
    assert(fresh_snapshot.memory_stats.writes == 0)
    assert(#fresh_snapshot.context_events == 0)
    fresh_snapshot.compaction_stats.count = 999
    fresh_snapshot.memory_stats.writes = 999
    local reread = runtime:aitheron_context_usage(fresh_id)
    assert(reread.compaction_stats.count == 0)
    assert(reread.memory_stats.writes == 0)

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
                    },
                    usage = { prompt_tokens = 10, completion_tokens = 5 }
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
    -- Summarization provider spend is accounted in context usage.
    local accounted_summarization = false
    for _, entry in ipairs(snapshot.context_usage_history) do
        if entry.turn_tokens == 15 and entry.prompt_tokens == 10 then
            accounted_summarization = true
        end
    end
    assert(accounted_summarization,
        "summarization usage should appear in context usage history")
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
    -- Empty array fields stay arrays across the native boundary.
    assert(getmetatable(under_snapshot.context_events).__aither_array
        == true)
    assert(getmetatable(under_snapshot.context_usage_history)
        .__aither_array == true)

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


------------------------------------------------------------------------
-- Memory: written in one session, recovered in a later session
------------------------------------------------------------------------
local function memory_runtime(store, captured, extra)
    local config = {
        embedding_provider = word_embedding_provider(),
        vector_store = store,
        chat_provider = echo_provider(captured)
    }
    for key, value in pairs(extra or {}) do
        config[key] = value
    end
    return new_runtime(config)
end

do
    local store = MemoryVectorStore.new()
    local captured = {}
    local runtime = memory_runtime(store, captured)
    local id = runtime:create_aitheron({
        name = "remembering",
        session_id = "user-1",
        memory = { write_policy = "explicit", retrieve_limit = 3 }
    })

    -- Nothing is remembered silently from chat turns.
    runtime:aitheron_chat(id, { role = "user", content = "hello there" })
    assert(not joined_contents(captured[#captured])
        :find("Relevant long-term memory", 1, true))
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.memory.enabled == true)
    assert(snapshot.memory_stats.writes == 0)
    assert(snapshot.memory_stats.last_retrieved == 0)

    local document_id = runtime:aitheron_remember(
        id, "The deploy window is on Friday afternoon")
    assert(document_id:find("aither-memory:user-1:", 1, true) == 1,
        document_id)
    -- Remembering the same fact again is the same document.
    assert(runtime:aitheron_remember(
        id, "The deploy window is on Friday afternoon") == document_id)
    assert(runtime:aitheron_remember(
        id, "The staging database is named atlas") ~= document_id)
    snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.memory_stats.writes == 3)
    local write_event = snapshot.context_events[#snapshot.context_events]
    assert(write_event.type == "memory_write")
    assert(write_event.document_id ~= nil)

    runtime:destroy_aitheron(id)

    -- A later resident Aitheron with the same session_id recovers it.
    local later_id = runtime:create_aitheron({
        name = "remembering-again",
        session_id = "user-1",
        memory = {}
    })
    runtime:aitheron_chat(later_id, {
        role = "user",
        content = "When is the deploy window?"
    })
    local joined = joined_contents(captured[#captured])
    assert(joined:find("Relevant long-term memory", 1, true), joined)
    assert(joined:find("deploy window is on Friday", 1, true), joined)
    snapshot = runtime:aitheron_context_usage(later_id)
    assert(snapshot.memory_stats.retrievals == 1)
    assert(snapshot.memory_stats.last_retrieved >= 1)
    runtime:stop()

    -- A new Runtime over the same store (a later process session)
    -- recovers the same fact for the same session_id.
    local captured2 = {}
    local runtime2 = memory_runtime(store, captured2)
    local id2 = runtime2:create_aitheron({
        name = "next-process",
        session_id = "user-1",
        memory = {}
    })
    runtime2:aitheron_chat(id2, {
        role = "user",
        content = "Remind me about the deploy window"
    })
    assert(joined_contents(captured2[#captured2])
        :find("deploy window is on Friday", 1, true))
    runtime2:stop()
end

------------------------------------------------------------------------
-- Memory: isolation between Aitherons
------------------------------------------------------------------------
do
    local store = MemoryVectorStore.new()
    local captured = {}
    local runtime = memory_runtime(store, captured)
    local alice = runtime:create_aitheron({
        name = "alice",
        session_id = "alice",
        memory = {}
    })
    local bob = runtime:create_aitheron({
        name = "bob",
        session_id = "bob",
        memory = {}
    })
    runtime:aitheron_remember(alice, "Alice prefers window seats on flights")
    runtime:aitheron_remember(bob, "Bob prefers aisle seats on flights")

    runtime:aitheron_chat(alice, {
        role = "user",
        content = "Which seats on flights do I prefer?"
    })
    local alice_joined = joined_contents(captured[#captured])
    assert(alice_joined:find("Alice prefers window seats", 1, true),
        alice_joined)
    assert(not alice_joined:find("Bob prefers", 1, true), alice_joined)

    runtime:aitheron_chat(bob, {
        role = "user",
        content = "Which seats on flights do I prefer?"
    })
    local bob_joined = joined_contents(captured[#captured])
    assert(bob_joined:find("Bob prefers aisle seats", 1, true), bob_joined)
    assert(not bob_joined:find("Alice prefers", 1, true), bob_joined)
    runtime:stop()
end

do
    -- Even a store that claims filter support but ignores the filter
    -- cannot leak memory: results are rechecked against the namespace.
    local backing = MemoryVectorStore.new()
    local ignoring_store = {
        supports_metadata_filter = true,
        upsert = function(_, entries, options)
            return backing:upsert(entries, options)
        end,
        search = function(_, vector, options)
            local unfiltered = {}
            for key, value in pairs(options) do
                if key ~= "filter" then
                    unfiltered[key] = value
                end
            end
            return backing:search(vector, unfiltered)
        end
    }
    local captured = {}
    local runtime = memory_runtime(ignoring_store, captured)
    local alice = runtime:create_aitheron({
        name = "alice",
        session_id = "alice",
        memory = {}
    })
    local bob = runtime:create_aitheron({
        name = "bob",
        session_id = "bob",
        memory = {}
    })
    runtime:aitheron_remember(alice, "Alice secret project codename is falcon")
    runtime:aitheron_remember(bob, "Bob secret project codename is badger")
    runtime:aitheron_chat(alice, {
        role = "user",
        content = "What is my secret project codename?"
    })
    local joined = joined_contents(captured[#captured])
    assert(joined:find("falcon", 1, true), joined)
    assert(not joined:find("badger", 1, true), joined)
    local snapshot = runtime:aitheron_context_usage(alice)
    local event = snapshot.context_events[#snapshot.context_events]
    assert(event.type == "memory_retrieval")
    assert(event.dropped >= 1, "foreign memory should be dropped")
    runtime:stop()
end

------------------------------------------------------------------------
-- Memory: write policy, disabled memory, retrieve limit
------------------------------------------------------------------------
do
    local store = MemoryVectorStore.new()
    local captured = {}
    local runtime = memory_runtime(store, captured)
    local writer = runtime:create_aitheron({
        name = "writer",
        session_id = "shared",
        memory = {}
    })
    runtime:aitheron_remember(writer, "The office plants need water on Mondays")
    runtime:destroy_aitheron(writer)

    -- write_policy off refuses writes but still retrieves.
    local reader = runtime:create_aitheron({
        name = "reader",
        session_id = "shared",
        memory = { write_policy = "off" }
    })
    assert_error(function()
        runtime:aitheron_remember(reader, "A new fact")
    end, "write_policy is \"off\"")
    runtime:aitheron_chat(reader, {
        role = "user",
        content = "When do the office plants need water?"
    })
    assert(joined_contents(captured[#captured])
        :find("office plants need water on Mondays", 1, true))

    local plain = runtime:create_aitheron({ name = "plain" })
    assert_error(function()
        runtime:aitheron_remember(plain, "A fact")
    end, "long-term memory is not enabled")
    assert_error(function()
        runtime:aitheron_remember(reader, "   ")
    end, "write_policy")
    runtime:stop()
end

do
    local store = MemoryVectorStore.new()
    local captured = {}
    local runtime = memory_runtime(store, captured)
    local id = runtime:create_aitheron({
        name = "limited",
        session_id = "limited",
        memory = { retrieve_limit = 1 }
    })
    runtime:aitheron_remember(id, "Travel rule one: book flights early")
    runtime:aitheron_remember(id, "Travel rule two: pack light for flights")
    runtime:aitheron_remember(id, "Travel rule three: check flight status")
    runtime:aitheron_chat(id, {
        role = "user",
        content = "What are the travel rules for flights?"
    })
    local joined = joined_contents(captured[#captured])
    local _, bullets = joined:gsub("\n%- ", "\n- ")
    assert(bullets == 1, "expected one memory fact, got: " .. joined)
    assert(runtime:aitheron_context_usage(id).memory_stats.last_retrieved == 1)
    runtime:stop()
end

------------------------------------------------------------------------
-- Memory: retrieval failure degrades with a recorded event
------------------------------------------------------------------------
do
    local store = MemoryVectorStore.new()
    local captured = {}
    local failing_embedding = word_embedding_provider()
    local embed_many = failing_embedding.embed_many
    failing_embedding.embed = function()
        error("embedding service down")
    end
    failing_embedding.embed_many = embed_many
    local runtime = new_runtime({
        embedding_provider = failing_embedding,
        vector_store = store,
        chat_provider = echo_provider(captured)
    })
    local id = runtime:create_aitheron({
        name = "degraded",
        session_id = "degraded",
        memory = {}
    })
    runtime:aitheron_remember(id, "The backup runs at midnight")
    local response = runtime:aitheron_chat(id, {
        role = "user",
        content = "When does the backup run?"
    })
    assert(response.message.content == "reply")
    assert(not joined_contents(captured[#captured])
        :find("Relevant long-term memory", 1, true))
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.memory_stats.retrieval_failures == 1)
    local event = snapshot.context_events[#snapshot.context_events]
    assert(event.type == "memory_retrieval_failed")
    assert(event.error:find("embedding service down", 1, true),
        tostring(event.error))
    runtime:stop()
end

------------------------------------------------------------------------
-- Memory and compaction together stay within the budget
------------------------------------------------------------------------
do
    local store = MemoryVectorStore.new()
    local chat_calls = {}
    local provider = {
        chat = function(_, messages)
            if messages[1].content:find("summarize earlier", 1, true) then
                return {
                    model = "test",
                    message = {
                        role = "assistant",
                        content = "condensed facts"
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
    local runtime = new_runtime({
        embedding_provider = word_embedding_provider(),
        vector_store = store,
        chat_provider = provider
    })
    local id = runtime:create_aitheron({
        name = "combined",
        instructions = "You are helpful.",
        session_id = "combined",
        context_budget = 160,
        compaction = { keep_recent_turns = 2 },
        memory = { retrieve_limit = 2 }
    })
    runtime:aitheron_remember(id, "filler schedule is weekly")
    for index = 1, 10 do
        runtime:aitheron_chat(id, { role = "user", content = turn_text(index) })
    end
    for _, messages in ipairs(chat_calls) do
        assert(messages_tokens(messages) <= 160,
            "combined context exceeds budget: " .. messages_tokens(messages))
    end
    local joined = joined_contents(chat_calls[#chat_calls])
    assert(joined:find("Relevant long-term memory", 1, true), joined)
    assert(joined:find("filler schedule is weekly", 1, true), joined)
    assert(joined:find("Summary of earlier conversation", 1, true), joined)
    local snapshot = runtime:aitheron_context_usage(id)
    assert(snapshot.compaction_stats.count >= 1)
    assert(snapshot.memory_stats.retrieved >= 1)
    runtime:stop()
end

print("agent memory compaction tests passed")
