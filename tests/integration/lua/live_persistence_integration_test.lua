-- Live integration coverage for the PostgreSQL/pgvector and Qdrant
-- adapters (issue #61). Each store is exercised only when its
-- connection environment is present; otherwise it is skipped with a
-- clear message. CI sets AITHER_REQUIRE_LIVE_INTEGRATION=1 so a
-- missing service fails instead of silently skipping.
--
-- PostgreSQL: AITHER_PG_HOST, AITHER_PG_PORT, AITHER_PG_DATABASE,
--             AITHER_PG_USER, AITHER_PG_PASSWORD
-- Qdrant:     AITHER_QDRANT_URL (optional AITHER_QDRANT_API_KEY)

local require_live = os.getenv("AITHER_REQUIRE_LIVE_INTEGRATION") == "1"
local suffix = os.getenv("AITHER_LIVE_TEST_SUFFIX")
    or tostring(os.time())
suffix = suffix:gsub("[^A-Za-z0-9_]", "_")

local function skip_or_fail(name, missing)
    local message = name .. " live integration skipped: missing "
        .. missing
    if require_live then
        error(message .. " (AITHER_REQUIRE_LIVE_INTEGRATION=1)", 2)
    end
    print(message)
end

local function entry(id, text, tenant, vector)
    return {
        document = {
            id = id,
            text = text,
            metadata = {
                tenant = tenant,
                aither_source_id = "live-doc-" .. suffix
            }
        },
        vector = vector,
        model = "live-embedding-model",
        dimensions = 3
    }
end

local function search_options(extra)
    local options = {
        limit = 10,
        model = "live-embedding-model",
        dimensions = 3
    }
    for key, value in pairs(extra or {}) do
        options[key] = value
    end
    return options
end

-- Shared VectorStore scenario: upsert, ranked search, metadata
-- filter, delete_matching with exclude_ids (reindex cleanup), delete,
-- and the tombstones those deletes leave for migration reruns.
local function exercise_vector_store(name, store)
    assert(store.supports_metadata_filter == true, name)
    assert(store.supports_min_score == true, name)
    local chunk1 = "live-chunk-1-" .. suffix
    local chunk2 = "live-chunk-2-" .. suffix
    local other = "live-other-" .. suffix
    assert(store:upsert({
        entry(chunk1, "alpha document", "acme", { 1, 0, 0 }),
        entry(chunk2, "beta document", "globex", { 0.9, 0.1, 0 }),
        entry(other, "gamma document", "acme", { 0, 1, 0 })
    }) == true, name .. " upsert")

    local results = store:search({ 1, 0, 0 }, search_options())
    assert(#results == 3, name .. " search count")
    assert(results[1].document.id == chunk1, name .. " search ranking")
    assert(results[1].score > results[2].score, name .. " score order")

    local filtered = store:search({ 1, 0, 0 }, search_options({
        filter = { tenant = "acme" }
    }))
    assert(#filtered == 2, name .. " metadata filter count")
    for _, result in ipairs(filtered) do
        assert(result.document.metadata.tenant == "acme",
            name .. " metadata filter tenant")
    end

    local none = store:search({ 1, 0, 0 }, search_options({
        filter = { tenant = "missing-tenant" }
    }))
    assert(#none == 0, name .. " metadata filter no match")

    local thresholded = store:search({ 1, 0, 0 }, search_options({
        min_score = 0.5
    }))
    assert(#thresholded == 2, name .. " min_score count")
    for _, result in ipairs(thresholded) do
        assert(result.score >= 0.5, name .. " min_score threshold")
    end
    local above_all = store:search({ 1, 0, 0 }, search_options({
        min_score = 1.1
    }))
    assert(#above_all == 0, name .. " min_score above all")

    -- scan_entries pages every stored document with its embedding
    -- model and dimensions, for embedding migration.
    assert(store.dimensions == 3, name .. " declared dimensions")
    local scanned = {}
    local cursor
    repeat
        local page = store:scan_entries({ limit = 2, cursor = cursor })
        assert(#page.entries <= 2, name .. " scan page size")
        for _, scanned_entry in ipairs(page.entries) do
            assert(scanned_entry.model == "live-embedding-model",
                name .. " scan model")
            assert(scanned_entry.dimensions == 3,
                name .. " scan dimensions")
            assert(scanned_entry.document.text ~= "",
                name .. " scan text")
            scanned[scanned_entry.document.id] = true
        end
        cursor = page.next_cursor
    until cursor == nil
    assert(scanned[chunk1] and scanned[chunk2] and scanned[other],
        name .. " scan coverage")

    -- Reindex cleanup: remove stale chunks of the source, keeping the
    -- freshly written chunk1.
    local removed = store:delete_matching(
        { aither_source_id = "live-doc-" .. suffix },
        { exclude_ids = { [chunk1] = true } }
    )
    assert(removed == 2, name .. " delete_matching count: "
        .. tostring(removed))
    local remaining = store:search({ 1, 0, 0 }, search_options())
    assert(#remaining == 1, name .. " remaining count")
    assert(remaining[1].document.id == chunk1, name .. " remaining id")

    assert(store:delete({ chunk1 }) == 1, name .. " delete")
    assert(store:delete({ chunk1 }) == 0, name .. " delete again")

    -- Every delete above left a tombstone: delete_matching for chunk2
    -- and other, delete for chunk1. Search stays empty and the scan
    -- reports the three deleted IDs instead of entries, so a source
    -- migration rerun would skip them.
    assert(#store:search({ 1, 0, 0 }, search_options()) == 0,
        name .. " search after deletes")
    local tombstoned = {}
    local tombstone_cursor
    repeat
        local page = store:scan_entries({
            limit = 2, cursor = tombstone_cursor
        })
        assert(#page.entries == 0, name .. " tombstone scan entries")
        assert(#page.tombstoned_ids <= 2,
            name .. " tombstone scan page size")
        for _, id in ipairs(page.tombstoned_ids) do
            tombstoned[id] = true
        end
        tombstone_cursor = page.next_cursor
    until tombstone_cursor == nil
    assert(tombstoned[chunk1] and tombstoned[chunk2]
        and tombstoned[other], name .. " tombstone coverage")

    -- An explicit upsert clears the tombstone for that ID only.
    assert(store:upsert({
        entry(chunk1, "alpha document", "acme", { 1, 0, 0 })
    }) == true, name .. " upsert after delete")
    local revived = store:scan_entries({ limit = 10 })
    assert(#revived.entries == 1, name .. " revived entry count")
    assert(revived.entries[1].document.id == chunk1,
        name .. " revived entry id")
    assert(#revived.tombstoned_ids == 2,
        name .. " remaining tombstones")
    assert(store:delete({ chunk1 }) == 1, name .. " final delete")
    -- Pruning inside the retention window removes nothing; a zero
    -- retention operator prune removes every tombstone.
    local prune_result = store:prune_tombstones({
        retention_seconds = 100000000
    })
    assert(prune_result.pruned == 0, name .. " prune inside window")
    prune_result = store:prune_tombstones({ retention_seconds = 0 })
    assert(prune_result.pruned == 3, name .. " prune all tombstones: "
        .. tostring(prune_result.pruned))
    local pruned_page = store:scan_entries({ limit = 10 })
    assert(#pruned_page.tombstoned_ids == 0,
        name .. " tombstones after prune")
    if store.close then
        assert(store:close() == true, name .. " close")
    end
    print(name .. " live VectorStore integration passed")
end

local function exercise_postgres()
    local host = os.getenv("AITHER_PG_HOST")
    if not host then
        skip_or_fail("PostgreSQL", "AITHER_PG_HOST")
        return
    end
    -- Integer options are floats here on purpose: SDK numbers cross
    -- the host boundary as doubles, and the store must normalize them
    -- before they reach SQL text or bind parameters (issue #250).
    local connection = {
        host = host,
        port = (tonumber(os.getenv("AITHER_PG_PORT")) or 5432) + 0.0,
        database = os.getenv("AITHER_PG_DATABASE") or "aither",
        user = os.getenv("AITHER_PG_USER") or "aither",
        password = os.getenv("AITHER_PG_PASSWORD"),
        schema = "aither_live_" .. suffix,
        ssl = false
    }
    local PostgresVectorStore =
        require("aither.providers.postgres.vector_store")
    local vector_options = {}
    for key, value in pairs(connection) do
        vector_options[key] = value
    end
    vector_options.table_name = "vector_documents_live"
    vector_options.dimensions = 3.0
    exercise_vector_store(
        "PostgreSQL", PostgresVectorStore.new(vector_options))

    local PostgresSessionStore =
        require("aither.providers.postgres.session_store")
    local sessions = PostgresSessionStore.new(connection)
    local session_id = "live-session-" .. suffix
    assert(sessions:append_turn(session_id,
        { role = "user", content = "stored question" },
        { role = "assistant", content = "stored answer" }, { max_turns = 10.0 }) == true)
    local messages = sessions:load(session_id, { max_turns = 10.0 })
    assert(#messages == 2, "PostgreSQL session round trip count")
    assert(messages[1].content == "stored question")
    assert(messages[2].content == "stored answer")
    assert(sessions:clear(session_id, { max_turns = 10.0 }) == true)
    assert(#sessions:load(session_id, { max_turns = 10.0 }) == 0, "PostgreSQL session clear")
    assert(sessions:delete(session_id, { max_turns = 10.0 }) == true)
    print("PostgreSQL live SessionStore integration passed")
end

local function exercise_qdrant()
    local base_url = os.getenv("AITHER_QDRANT_URL")
    if not base_url then
        skip_or_fail("Qdrant", "AITHER_QDRANT_URL")
        return
    end
    local QdrantVectorStore =
        require("aither.providers.qdrant.vector_store")
    exercise_vector_store("Qdrant", QdrantVectorStore.new({
        base_url = base_url,
        api_key = os.getenv("AITHER_QDRANT_API_KEY"),
        collection = "aither_live_" .. suffix,
        dimensions = 3
    }))
    -- Exact search against the real server: params.exact must be
    -- accepted and rank the same scenario. The first exercise deleted
    -- its entries, so reusing the collection starts from tombstones
    -- the upserts clear.
    exercise_vector_store("Qdrant exact", QdrantVectorStore.new({
        base_url = base_url,
        api_key = os.getenv("AITHER_QDRANT_API_KEY"),
        collection = "aither_live_" .. suffix,
        dimensions = 3,
        exact_search = true
    }))
end

exercise_postgres()
exercise_qdrant()
print("Live persistence integration tests finished")
