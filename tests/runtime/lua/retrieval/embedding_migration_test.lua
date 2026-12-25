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
assert(result.skipped_tombstoned == 0)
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

-- An explicit model and dimensions pair is verified against the
-- provider probe instead of being trusted as a substitute for it.
status = runtime:embedding_index_status({
    model = "new-model", dimensions = 3
})
assert(status.matching == 3)
local explicit_error = assert_error(function()
    runtime:embedding_index_status({
        model = "other-model", dimensions = 3
    })
end, "does not match the configured embedding provider")
assert(explicit_error.code == "embedding_model_mismatch")
assert_error(function()
    runtime:reindex_embeddings({ model = "new-model", dimensions = 99 })
end, "does not match the configured embedding provider")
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


-- A repeating cursor fails before the repeated page is written, and
-- non-JSON metadata fails in preflight before any batch lands.
local cursor_writes = 0
local cursor_store = {
    upsert = function() cursor_writes = cursor_writes + 1 end,
    search = function() return {} end,
    scan_entries = function(_, options)
        if options.cursor == nil then
            return {
                entries = { {
                    document = documents[1],
                    model = "old-model", dimensions = 2
                } },
                next_cursor = "page-2"
            }
        end
        return {
            entries = { {
                document = documents[2],
                model = "old-model", dimensions = 2
            } },
            next_cursor = "page-2"
        }
    end
}
local cursor_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = cursor_store
})
cursor_runtime:start()
assert_error(function()
    cursor_runtime:reindex_embeddings({ batch_size = 1 })
end, "does not make progress")
assert(cursor_writes == 0)
cursor_runtime:stop()

local metadata_writes = 0
local metadata_store = MemoryVectorStore.new()
metadata_store:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 },
    { document = {
            id = "doc-bad", text = "bad metadata",
            metadata = { callback = function() end }
        },
        vector = { 0, 1 }, model = "old-model", dimensions = 2 }
})
local counting_target = {
    upsert = function(_, entries)
        metadata_writes = metadata_writes + #entries
        return true
    end,
    search = function() return {} end,
    scan_entries = function() return { entries = {} } end
}
local metadata_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = counting_target
})
metadata_runtime:start()
local metadata_error = assert_error(function()
    metadata_runtime:reindex_embeddings({
        source = metadata_store, batch_size = 1
    })
end, "JSON-serializable")
assert(metadata_error.code == "stored_entry_invalid")
assert(metadata_writes == 0)
metadata_runtime:stop()

-- A failure after earlier batches declares the partial state: the
-- migrated batch stays searchable and the error says so with counts.
local partial_state = { model = "new-model", dimensions = 3 }
local partial_provider = switchable_provider(partial_state)
local embed_many_calls = 0
local base_embed_many = partial_provider.embed_many
partial_provider.embed_many = function(self, inputs)
    embed_many_calls = embed_many_calls + 1
    if embed_many_calls > 1 then
        error("provider unavailable mid-migration")
    end
    return base_embed_many(self, inputs)
end
local partial_store = MemoryVectorStore.new()
partial_store:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 },
    { document = documents[2], vector = { 0, 1 },
        model = "old-model", dimensions = 2 }
})
local partial_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = partial_provider,
    vector_store = partial_store
})
partial_runtime:start()
local partial_error = assert_error(function()
    partial_runtime:reindex_embeddings({ batch_size = 1 })
end, "migration state: 1 entries were reindexed and confirmed")
assert(tostring(partial_error):find("remain searchable", 1, true))
status = partial_runtime:embedding_index_status()
assert(status.matching == 1 and status.stale == 1)
partial_runtime:stop()

-- An outbox instance passed directly queues writes instead of
-- confirming them; queued upserts and deletes are not successes.
local queued_target = MemoryVectorStore.new()
queued_target.status = function() return { pending = queued_target.pending or 0 } end
local queued_upsert = queued_target.upsert
queued_target.upsert = function(self, entries)
    self.pending = (self.pending or 0) + 1
    return true
end
local queued_source = MemoryVectorStore.new()
queued_source:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 }
})
local queued_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = queued_target
})
queued_runtime:start()
local queued_error = assert_error(function()
    queued_runtime:reindex_embeddings({ source = queued_source })
end, "queued the migration write in its outbox")
assert(queued_error.code == "persistence_pending")
queued_runtime:stop()

local delete_source = MemoryVectorStore.new()
delete_source:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 }
})
delete_source.pending = 0
delete_source.status = function()
    return { pending = delete_source.pending }
end
delete_source.delete = function()
    delete_source.pending = 1
    return 0, "queued in local outbox"
end
local delete_target = MemoryVectorStore.new()
local delete_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = delete_target
})
delete_runtime:start()
local delete_error = assert_error(function()
    delete_runtime:reindex_embeddings({
        source = delete_source, delete_stale = true
    })
end, "stale-entry delete is queued")
assert(delete_error.code == "persistence_pending")
delete_runtime:stop()

-- Source migration does not overwrite a newer target entry, and an
-- identical already-migrated entry is skipped on rerun.
local conflict_source = MemoryVectorStore.new()
conflict_source:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 }
})
local conflict_target = MemoryVectorStore.new()
conflict_target:upsert({
    { document = {
            id = "doc-a", text = "newer target text",
            metadata = { tenant = "a" }
        },
        vector = { 1, 0, 0 }, model = "new-model", dimensions = 3 }
})
local conflict_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = conflict_target
})
conflict_runtime:start()
local conflict_error = assert_error(function()
    conflict_runtime:reindex_embeddings({ source = conflict_source })
end, "refusing to overwrite the target entry")
assert(conflict_error.code == "target_conflict")
local conflict_page = conflict_target:scan_entries({ limit = 10 })
assert(conflict_page.entries[1].document.text == "newer target text")
conflict_runtime:stop()

local rerun_source = MemoryVectorStore.new()
rerun_source:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 },
    { document = documents[2], vector = { 0, 1 },
        model = "old-model", dimensions = 2 }
})
local rerun_target = MemoryVectorStore.new()
rerun_target:upsert({
    { document = documents[1], vector = { 1, 0, 0 },
        model = "new-model", dimensions = 3 }
})
local rerun_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = rerun_target
})
rerun_runtime:start()
result = rerun_runtime:reindex_embeddings({
    source = rerun_source, delete_stale = true
})
assert(result.reindexed == 1 and result.skipped_matching == 1)
assert(result.deleted_stale == 2)
rerun_runtime:stop()

-- Only known dimension-mismatch phrasing maps to dimension_mismatch;
-- an unrelated failure mentioning the word keeps no such code.
local function search_error_runtime(message)
    local runtime = Aither.new({
        timeout = 4, total_timeout = 9,
        embedding_provider = switchable_provider(
            { model = "new-model", dimensions = 3 }),
        vector_store = {
            upsert = function() end,
            search = function() error(message, 0) end
        }
    })
    runtime:start()
    return runtime
end
local unrelated_runtime = search_error_runtime(
    "dimension lookup service unavailable")
local unrelated_error = assert_error(function()
    unrelated_runtime:retrieve("alpha", { limit = 1 })
end, "dimension lookup service unavailable")
assert(unrelated_error.code == nil)
unrelated_runtime:stop()
local mismatch_runtime = search_error_runtime(
    "Qdrant VectorStore query dimensions do not match the collection")
local mismatch_error = assert_error(function()
    mismatch_runtime:retrieve("alpha", { limit = 1 })
end, "do not match the collection")
assert(mismatch_error.code == "dimension_mismatch")
mismatch_runtime:stop()

-- An ID deleted only from the target stays deleted on a migration
-- rerun: the target recorded a tombstone, so the rerun skips the
-- source copy instead of resurrecting it.
local tombstone_source = MemoryVectorStore.new()
tombstone_source:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 },
    { document = documents[2], vector = { 0, 1 },
        model = "old-model", dimensions = 2 },
    { document = documents[3], vector = { 1, 0 },
        model = "old-model", dimensions = 2 }
})
local tombstone_target = MemoryVectorStore.new()
local tombstone_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = tombstone_target
})
tombstone_runtime:start()
result = tombstone_runtime:reindex_embeddings({
    source = tombstone_source
})
assert(result.reindexed == 3 and result.skipped_tombstoned == 0)
assert(tombstone_runtime:delete_documents({ "doc-a" }) == 1)
-- batch_size 1 pages the target snapshot through entries and the
-- tombstone one ID at a time.
result = tombstone_runtime:reindex_embeddings({
    source = tombstone_source, batch_size = 1
})
assert(result.scanned == 3 and result.reindexed == 0)
assert(result.skipped_matching == 2)
assert(result.skipped_tombstoned == 1)
local after_rerun = tombstone_target:scan_entries({ limit = 10 })
assert(#after_rerun.entries == 2)
assert(#after_rerun.tombstoned_ids == 1)
assert(after_rerun.tombstoned_ids[1] == "doc-a")
status = tombstone_runtime:embedding_index_status()
assert(status.total == 2 and status.matching == 2)
-- delete_stale removes the migrated source copies and leaves the
-- tombstoned source copy alone; retiring it stays an explicit delete
-- from the source.
result = tombstone_runtime:reindex_embeddings({
    source = tombstone_source, delete_stale = true
})
assert(result.skipped_tombstoned == 1 and result.deleted_stale == 2)
local source_remaining = tombstone_source:scan_entries({ limit = 10 })
assert(#source_remaining.entries == 1)
assert(source_remaining.entries[1].document.id == "doc-a")
-- Explicitly indexing the ID again clears the tombstone, and the
-- next rerun treats it as already migrated instead of deleted.
assert(tombstone_runtime:index_documents({ documents[1] }) == 1)
result = tombstone_runtime:reindex_embeddings({
    source = tombstone_source
})
assert(result.reindexed == 0 and result.skipped_matching == 1)
assert(result.skipped_tombstoned == 0)
tombstone_runtime:stop()

-- delete_matching tombstones every document it removes, and deleting
-- an ID that is not present yet still records the intent.
local matching_source = MemoryVectorStore.new()
matching_source:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 },
    { document = documents[2], vector = { 0, 1 },
        model = "old-model", dimensions = 2 },
    { document = documents[3], vector = { 1, 0 },
        model = "old-model", dimensions = 2 }
})
local matching_target = MemoryVectorStore.new()
local matching_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = matching_target
})
matching_runtime:start()
assert(matching_runtime:delete_documents({ "doc-b" }) == 0)
result = matching_runtime:reindex_embeddings({
    source = matching_source
})
assert(result.reindexed == 2 and result.skipped_tombstoned == 1)
assert(matching_target:delete_matching({ tenant = "a" }) == 2)
result = matching_runtime:reindex_embeddings({
    source = matching_source
})
assert(result.reindexed == 0 and result.skipped_tombstoned == 3)
assert(#matching_runtime:retrieve("alpha", { limit = 3 }) == 0)
matching_runtime:stop()

-- A scan page reporting the same ID as entry and tombstone, or a
-- page over the limit counting both, is an adapter contract
-- violation, not a partial migration.
local duplicate_tombstone_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = {
        upsert = function() end,
        search = function() return {} end,
        scan_entries = function()
            return {
                entries = { {
                    document = documents[1],
                    model = "new-model", dimensions = 3
                } },
                tombstoned_ids = { "doc-a" }
            }
        end
    }
})
duplicate_tombstone_runtime:start()
local duplicate_tombstone_error = assert_error(function()
    duplicate_tombstone_runtime:embedding_index_status()
end, "more than once")
assert(duplicate_tombstone_error.code == "stored_entry_invalid")
duplicate_tombstone_runtime:stop()

-- Tombstone pruning: inside the retention window a rerun still
-- skips the deleted ID, pruning removes only expired tombstones,
-- and status reports how many tombstones the store carries.
local prune_clock = { now = 2000000 }
local prune_source = MemoryVectorStore.new()
prune_source:upsert({
    { document = documents[1], vector = { 1, 0 },
        model = "old-model", dimensions = 2 }
})
local prune_target = MemoryVectorStore.new({
    tombstone_retention_seconds = 100,
    clock = function() return prune_clock.now end
})
local prune_runtime = Aither.new({
    timeout = 4, total_timeout = 9,
    embedding_provider = switchable_provider(
        { model = "new-model", dimensions = 3 }),
    vector_store = prune_target
})
prune_runtime:start()
result = prune_runtime:reindex_embeddings({ source = prune_source })
assert(result.reindexed == 1)
assert(prune_runtime:delete_documents({ "doc-a" }) == 1)
status = prune_runtime:embedding_index_status()
assert(status.total == 0 and status.tombstones == 1)
local prune_result = prune_runtime:prune_tombstones({
    now_epoch_seconds = prune_clock.now + 50
})
assert(prune_result.pruned == 0 and prune_result.backfilled == 0)
result = prune_runtime:reindex_embeddings({ source = prune_source })
assert(result.reindexed == 0 and result.skipped_tombstoned == 1)
prune_result = prune_runtime:prune_tombstones({
    now_epoch_seconds = prune_clock.now + 101
})
assert(prune_result.pruned == 1 and prune_result.backfilled == 0)
status = prune_runtime:embedding_index_status()
assert(status.tombstones == 0)
-- After the window the tombstone is gone by design, so a rerun
-- migrates the source copy again instead of skipping it forever.
result = prune_runtime:reindex_embeddings({ source = prune_source })
assert(result.reindexed == 1 and result.skipped_tombstoned == 0)
-- Backfill: deleting a known ID that was never present records the
-- tombstone, which is how deletes made before tombstones existed
-- are recorded after the fact.
assert(prune_runtime:delete_documents({ "doc-b" }) == 0)
status = prune_runtime:embedding_index_status()
assert(status.tombstones == 1)
local bad_prune_error = assert_error(function()
    prune_runtime:prune_tombstones({ retention_seconds = -1 })
end, "retention_seconds")
assert(bad_prune_error ~= nil)
prune_runtime:stop()

print("embedding migration tests passed")
