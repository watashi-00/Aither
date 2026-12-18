local Aither = require("aither")
local MemoryVectorStore = require("aither.providers.memory.vector_store")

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

print("agent memory compaction tests passed")
