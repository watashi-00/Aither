local Aither = require("aither")
local MemoryVectorStore = require("aither.providers.memory.vector_store")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true),
        "expected '" .. expected .. "' in: " .. tostring(err))
    return err
end

-- Switchable embedding provider: the test swaps model and dimensions
-- the way a host swapping embedding providers would.
local function switchable_provider(state)
    local function vector_for(input)
        local vector = {}
        for index = 1, state.dimensions do
            vector[index] = (#input + index) / 100
        end
        return vector
    end
    return {
        embed = function(_, input)
            if state.fail_probe then
                error("probe must not be called")
            end
            return { vector = vector_for(input), model = state.model }
        end,
        embed_many = function(_, inputs)
            local responses = {}
            for index, input in ipairs(inputs) do
                responses[index] = {
                    vector = vector_for(input),
                    model = state.batch_model or state.model
                }
            end
            return responses
        end
    }
end

local documents = {
    { id = "doc-a", text = "alpha document", metadata = { tenant = "a" } },
    { id = "doc-b", text = "beta document", metadata = { tenant = "b" } },
    { id = "doc-c", text = "gamma document", metadata = { tenant = "a" } }
}

-- In-place migration after a model and dimension change.
local state = { model = "old-model", dimensions = 2 }
local store = MemoryVectorStore.new()
local runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(state),
    vector_store = store
})
runtime:start()
assert(runtime:index_documents(documents) == 3)
local status = runtime:embedding_index_status()
assert(status.model == "old-model" and status.dimensions == 2)
assert(status.total == 3 and status.matching == 3 and status.stale == 0)
assert(#status.stale_models == 0)
assert(status.store_dimensions == nil)
assert(status.target_accepts_dimensions == true)

state.model = "new-model"
state.dimensions = 3
-- Search filters by model and dimensions, so the old entries are
-- orphaned until they are reindexed.
assert(#runtime:retrieve("alpha", { limit = 3 }) == 0)
status = runtime:embedding_index_status({ batch_size = 2 })
assert(status.model == "new-model" and status.dimensions == 3)
assert(status.total == 3 and status.matching == 0 and status.stale == 3)
assert(#status.stale_models == 1)
assert(status.stale_models[1].model == "old-model")
assert(status.stale_models[1].dimensions == 2)
assert(status.stale_models[1].count == 3)

local result = runtime:reindex_embeddings({ batch_size = 2 })
assert(result.model == "new-model" and result.dimensions == 3)
assert(result.scanned == 3 and result.reindexed == 3)
assert(result.skipped_matching == 0 and result.deleted_stale == 0)
assert(#runtime:retrieve("alpha", { limit = 3 }) == 3)
local filtered = runtime:retrieve("alpha", {
    limit = 3, filter = { tenant = "a" }
})
assert(#filtered == 2)
status = runtime:embedding_index_status()
assert(status.matching == 3 and status.stale == 0)

-- Rerunning is a no-op for entries already on the current model.
result = runtime:reindex_embeddings()
assert(result.reindexed == 0 and result.skipped_matching == 3)

-- Explicit model and dimensions skip the probe embedding.
state.fail_probe = true
status = runtime:embedding_index_status({
    model = "new-model", dimensions = 3
})
assert(status.matching == 3)
state.fail_probe = false
assert_error(function()
    runtime:embedding_index_status({ model = "new-model" })
end, "provided together")
assert_error(function()
    runtime:reindex_embeddings({ delete_stale = true })
end, "delete_stale requires a source")
assert_error(function()
    runtime:reindex_embeddings({ source = store })
end, "different VectorStore")
assert_error(function()
    runtime:reindex_embeddings({ unknown_option = true })
end, "Unsupported embedding migration option")
runtime:stop()

-- Migration from a source store, deleting only the stale source copies.
local source_store = MemoryVectorStore.new()
source_store:upsert({
    {
        document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2
    },
    {
        document = documents[2], vector = { 0, 1 },
        model = "old-model", dimensions = 2
    },
    {
        document = documents[3], vector = { 1, 0, 0 },
        model = "new-model", dimensions = 3
    }
})
local target_store = MemoryVectorStore.new()
local source_state = { model = "new-model", dimensions = 3 }
local source_runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(source_state),
    vector_store = target_store
})
source_runtime:start()
status = source_runtime:embedding_index_status({ source = source_store })
assert(status.total == 3 and status.matching == 1 and status.stale == 2)
result = source_runtime:reindex_embeddings({
    source = source_store,
    delete_stale = true,
    batch_size = 2
})
assert(result.scanned == 3 and result.reindexed == 3)
assert(result.skipped_matching == 0 and result.deleted_stale == 2)
assert(#source_runtime:retrieve("alpha", { limit = 3 }) == 3)
local remaining = source_store:scan_entries({ limit = 10 })
assert(#remaining.entries == 1)
assert(remaining.entries[1].document.id == "doc-c")
source_runtime:stop()

-- A fixed-dimension target refuses a dimension change with guidance
-- instead of failing halfway through the batches.
local fixed_store = MemoryVectorStore.new()
fixed_store.dimensions = 2
local fixed_state = { model = "new-model", dimensions = 3 }
local fixed_runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(fixed_state),
    vector_store = fixed_store
})
fixed_runtime:start()
status = fixed_runtime:embedding_index_status({ source = source_store })
assert(status.store_dimensions == 2)
assert(status.target_accepts_dimensions == false)
local fixed_error = assert_error(function()
    fixed_runtime:reindex_embeddings({ source = source_store })
end, "new table_name for PostgreSQL")
assert(fixed_error.code == "dimension_mismatch")
fixed_runtime:stop()

-- Stores without scan_entries fail explicitly.
local no_scan_runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = {
        upsert = function() end,
        search = function() return {} end
    }
})
no_scan_runtime:start()
local no_scan_error = assert_error(function()
    no_scan_runtime:embedding_index_status()
end, "does not support scan_entries")
assert(no_scan_error.code == "scan_unsupported")
no_scan_runtime:stop()

-- Stored entries without text cannot be reindexed from the store.
local broken_store = {
    upsert = function() end,
    search = function() return {} end,
    scan_entries = function()
        return {
            entries = {
                {
                    document = { id = "broken" },
                    model = "old-model",
                    dimensions = 2
                }
            }
        }
    end
}
local broken_runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = broken_store
})
broken_runtime:start()
local broken_error = assert_error(function()
    broken_runtime:reindex_embeddings()
end, "reindex it from the source documents")
assert(broken_error.code == "stored_entry_invalid")
broken_runtime:stop()

-- A provider that answers with another model mid-reindex (for example
-- a fallback) writes nothing from that batch.
local flip_state = {
    model = "new-model", dimensions = 3, batch_model = "fallback-model"
}
local flip_store = MemoryVectorStore.new()
flip_store:upsert({
    {
        document = documents[1], vector = { 1, 0, 0 },
        model = "old-model", dimensions = 3
    }
})
local flip_runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(flip_state),
    vector_store = flip_store
})
flip_runtime:start()
local flip_error = assert_error(function()
    flip_runtime:reindex_embeddings()
end, "no entries from this batch were written")
assert(flip_error.code == "embedding_model_mismatch")
status = flip_runtime:embedding_index_status()
assert(status.stale == 1 and status.matching == 0)
flip_runtime:stop()

-- Pending outbox writes block migration until the queue drains.
local pending_store = MemoryVectorStore.new()
pending_store.status = function()
    return { pending = 2 }
end
local pending_runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = pending_store
})
pending_runtime:start()
local pending_error = assert_error(function()
    pending_runtime:reindex_embeddings()
end, "pending outbox writes")
assert(pending_error.code == "persistence_pending")
pending_runtime:stop()

-- A scan that repeats documents or cursors is an adapter contract
-- violation, not a partial migration.
local repeating_store = {
    upsert = function() end,
    search = function() return {} end,
    scan_entries = function(_, options)
        return {
            entries = {
                {
                    document = documents[1],
                    model = "old-model",
                    dimensions = 2
                }
            },
            next_cursor = options.cursor or "again"
        }
    end
}
local repeating_runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = repeating_store
})
repeating_runtime:start()
assert_error(function()
    repeating_runtime:embedding_index_status({ batch_size = 1 })
end, "more than once")
repeating_runtime:stop()

-- A source given as a provider configuration is instantiated for the
-- call; an outbox source is rejected before instantiation.
local config_runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    provider_configs = { vector_store = { provider = "memory" } }
})
config_runtime:start()
status = config_runtime:embedding_index_status({
    source = { provider = "memory" }
})
assert(status.total == 0 and status.stale == 0)
assert_error(function()
    config_runtime:embedding_index_status({
        source = {
            provider = "postgres",
            write_policy = "outbox",
            outbox = { path = "/tmp/unused-outbox.json" }
        }
    })
end, "must not use write_policy")
assert_error(function()
    config_runtime:embedding_index_status({
        source = { provider = "no-such-store" }
    })
end, "Unsupported vector_store provider")
config_runtime:stop()

print("embedding migration tests passed")
