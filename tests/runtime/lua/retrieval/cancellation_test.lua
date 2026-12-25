-- Cancellation of embedding, retrieval, and indexing calls.
--
-- The predicate form (`_aither_is_cancelled`) stands in for the native
-- token the SDKs register and for the service disconnect probe: both
-- reach the same checks. Flipping the flag mid-operation proves the
-- stage boundaries, and the structured error fields prove the partial
-- state a cancelled call leaves behind.
local Aither = require("aither")
local MemoryVectorStore = require("aither.providers.memory.vector_store")
local FakeEmbeddings = require("aither.providers.fake.embeddings")

local function assert_cancelled(callback)
    local ok, err = pcall(callback)
    assert(not ok, "expected a cancelled error, got success")
    assert(type(err) == "table" and err.kind == "cancelled",
        "expected kind=cancelled, got " .. tostring(err))
    assert(err.retryable == false)
    return err
end

local function flag()
    local state = { cancelled = false }
    return state, function()
        return state.cancelled
    end
end

local function embedding_provider(state, hooks)
    hooks = hooks or {}
    local provider = { calls = {}, batch_calls = 0, options = {} }
    function provider.embed(_, input, options)
        provider.calls[#provider.calls + 1] = input
        provider.options[#provider.options + 1] = options
        if hooks.on_embed then
            hooks.on_embed(input, #provider.calls)
        end
        return { vector = { #input, 1 }, model = hooks.model or "m1" }
    end
    if hooks.batch then
        function provider.embed_many(_, inputs, options)
            provider.batch_calls = provider.batch_calls + 1
            provider.options[#provider.options + 1] = options
            local responses = {}
            for index, input in ipairs(inputs) do
                provider.calls[#provider.calls + 1] = input
                responses[index] = {
                    vector = { #input, index },
                    model = hooks.model or "m1"
                }
            end
            if hooks.on_batch then
                hooks.on_batch(provider.batch_calls)
            end
            return responses
        end
    end
    return provider
end

local function recording_store(hooks)
    hooks = hooks or {}
    local store = {
        entries = {},
        upsert_calls = 0,
        search_calls = 0,
        delete_calls = 0,
        delete_matching_calls = 0,
        options = {}
    }
    function store.upsert(_, entries, options)
        store.upsert_calls = store.upsert_calls + 1
        store.options.upsert = options
        for _, entry in ipairs(entries) do
            store.entries[entry.document.id] = entry
        end
        if hooks.on_upsert then
            hooks.on_upsert(store.upsert_calls)
        end
        return true
    end
    function store.search(_, _, options)
        store.search_calls = store.search_calls + 1
        store.options.search = options
        return {}
    end
    function store.delete(_, ids, options)
        store.delete_calls = store.delete_calls + 1
        store.options.delete = options
        local deleted = 0
        for _, id in ipairs(ids) do
            if store.entries[id] then
                store.entries[id] = nil
                deleted = deleted + 1
            end
        end
        return deleted
    end
    function store.delete_matching(_, _, options)
        store.delete_matching_calls = store.delete_matching_calls + 1
        store.options.delete_matching = options
        return 0
    end
    return store
end

local function new_runtime(provider, store)
    local runtime = Aither.new({
        timeout = 4,
        total_timeout = 9,
        embedding_provider = provider,
        vector_store = store
    })
    runtime:start()
    return runtime
end

local function documents(count)
    local docs = {}
    for index = 1, count do
        docs[index] = {
            id = "doc-" .. index,
            text = "document number " .. index
        }
    end
    return docs
end

-- Cancelled before the call: the provider is never invoked, and the
-- options that would have reached it carry timeout and cancellation.
do
    local state, is_cancelled = flag()
    local provider = embedding_provider(state)
    local runtime = new_runtime(provider, recording_store())
    local embedding = runtime:embed("hello", {
        _aither_is_cancelled = is_cancelled
    })
    assert(embedding.model == "m1")
    assert(provider.options[1].timeout == 4)
    assert(provider.options[1].total_timeout == 9)
    assert(provider.options[1]._aither_is_cancelled == is_cancelled)
    state.cancelled = true
    assert_cancelled(function()
        runtime:embed("hello", { _aither_is_cancelled = is_cancelled })
    end)
    assert(#provider.calls == 1)
    runtime:stop()
end

-- Sequential fallback checks between items: cancelling after the
-- second input stops the batch instead of embedding the rest.
do
    local state, is_cancelled = flag()
    local provider = embedding_provider(state, {
        on_embed = function(_, count)
            if count == 2 then
                state.cancelled = true
            end
        end
    })
    local runtime = new_runtime(provider, recording_store())
    assert_cancelled(function()
        runtime:embed_many({ "a", "bb", "ccc", "dddd" }, {
            _aither_is_cancelled = is_cancelled
        })
    end)
    assert(#provider.calls == 2, #provider.calls)
    runtime:stop()
end

-- The fake batch provider checks between items too.
do
    local checks = 0
    local fake = FakeEmbeddings.new()
    assert_cancelled(function()
        fake:embed_many({ "a", "b", "c" }, {
            _aither_is_cancelled = function()
                checks = checks + 1
                return checks > 3
            end
        })
    end)
end

-- Indexing cancelled during the second embedding batch: the first
-- batch stays indexed, the second is never upserted, and the error
-- declares the confirmed partial progress.
do
    local state, is_cancelled = flag()
    local provider = embedding_provider(state, {
        batch = true,
        on_batch = function(count)
            if count == 2 then
                state.cancelled = true
            end
        end
    })
    local store = recording_store()
    local runtime = new_runtime(provider, store)
    local err = assert_cancelled(function()
        runtime:index_documents(documents(5), {
            embedding_batch_size = 2,
            _aither_is_cancelled = is_cancelled
        })
    end)
    assert(err.operation == "index_documents")
    assert(err.indexed_count == 2, err.indexed_count)
    assert(err.total_count == 5)
    assert(err.cleanup_pending == false)
    assert(store.upsert_calls == 1)
    assert(store.entries["doc-1"] and store.entries["doc-2"])
    assert(store.entries["doc-3"] == nil)
    assert(store.options.upsert._aither_is_cancelled == is_cancelled)
    runtime:stop()
end

-- Cancellation landing during an upsert that still succeeds: that
-- batch persisted and is counted, the next batch never starts.
do
    local state, is_cancelled = flag()
    local provider = embedding_provider(state, { batch = true })
    local store = recording_store({
        on_upsert = function(count)
            if count == 2 then
                state.cancelled = true
            end
        end
    })
    local runtime = new_runtime(provider, store)
    local err = assert_cancelled(function()
        runtime:index_documents(documents(5), {
            embedding_batch_size = 2,
            _aither_is_cancelled = is_cancelled
        })
    end)
    assert(err.indexed_count == 4, err.indexed_count)
    assert(store.upsert_calls == 2)
    assert(provider.batch_calls == 2)
    runtime:stop()
end

-- Chunked indexing cancelled before stale-chunk cleanup: chunks stay
-- indexed, cleanup does not run, and the error says it is pending.
do
    local state, is_cancelled = flag()
    local provider = embedding_provider(state, { batch = true })
    local store = recording_store({
        on_upsert = function()
            state.cancelled = true
        end
    })
    local runtime = new_runtime(provider, store)
    local err = assert_cancelled(function()
        runtime:index_documents({
            { id = "doc", text = "one two three four five six" }
        }, {
            chunking = { max_chars = 10, overlap_chars = 0 },
            _aither_is_cancelled = is_cancelled
        })
    end)
    assert(err.cleanup_pending == true)
    assert(err.indexed_count == err.total_count)
    assert(store.delete_matching_calls == 0)
    runtime:stop()
end

-- Retrieval cancelled while embedding the query never reaches search;
-- a completed retrieve passes cancellation options to the store.
do
    local state, is_cancelled = flag()
    local provider = embedding_provider(state, {
        on_embed = function()
            state.cancelled = true
        end
    })
    local store = recording_store()
    local runtime = new_runtime(provider, store)
    assert_cancelled(function()
        runtime:retrieve("query", {
            limit = 3,
            _aither_is_cancelled = is_cancelled
        })
    end)
    assert(store.search_calls == 0)
    runtime:stop()

    local state2, is_cancelled2 = flag()
    local runtime2 = new_runtime(
        embedding_provider(state2), store)
    runtime2:retrieve("query", {
        limit = 3,
        _aither_is_cancelled = is_cancelled2
    })
    assert(store.search_calls == 1)
    assert(store.options.search._aither_is_cancelled == is_cancelled2)
    assert(store.options.search.timeout == 4)
    runtime2:stop()
end

-- Delete cancelled before the store call deletes nothing.
do
    local state, is_cancelled = flag()
    state.cancelled = true
    local store = recording_store()
    local runtime = new_runtime(embedding_provider(state), store)
    assert_cancelled(function()
        runtime:delete_documents({ "doc-1" }, {
            _aither_is_cancelled = is_cancelled
        })
    end)
    assert(store.delete_calls == 0)
    runtime:stop()
end

-- Reindex cancelled after the first batch: migrated entries stay
-- migrated, the error carries the confirmed count, and a rerun
-- resumes with only the remaining stale entries.
do
    local store = MemoryVectorStore.new()
    local old_state = {}
    local old_runtime = new_runtime(
        embedding_provider(old_state, { batch = true, model = "old" }),
        store)
    old_runtime:index_documents(documents(4))
    old_runtime:stop()

    local state, is_cancelled = flag()
    local provider = embedding_provider(state, {
        batch = true,
        model = "new",
        on_batch = function(count)
            -- The probe embedding is a single embed, so batch calls
            -- are migration batches; cancelling during the second
            -- must stop before its upsert.
            if count == 2 then
                state.cancelled = true
            end
        end
    })
    local runtime = new_runtime(provider, store)
    local err = assert_cancelled(function()
        runtime:reindex_embeddings({
            batch_size = 2,
            _aither_is_cancelled = is_cancelled
        })
    end)
    assert(err.operation == "reindex_embeddings")
    assert(err.reindexed_count == 2, err.reindexed_count)
    state.cancelled = false
    local result = runtime:reindex_embeddings({ batch_size = 2 })
    assert(result.reindexed == 2, result.reindexed)
    assert(result.skipped_matching == 2)
    runtime:stop()
end

-- The in-memory store honors cancellation at entry and mutates
-- nothing when cancelled.
do
    local store = MemoryVectorStore.new()
    local cancelled = { _aither_is_cancelled = function() return true end }
    assert_cancelled(function()
        store:upsert({
            {
                document = { id = "x", text = "x" },
                vector = { 1, 0 },
                model = "m",
                dimensions = 2
            }
        }, cancelled)
    end)
    assert_cancelled(function()
        store:search({ 1, 0 }, {
            limit = 1,
            _aither_is_cancelled = cancelled._aither_is_cancelled
        })
    end)
    assert_cancelled(function()
        store:delete({ "x" }, cancelled)
    end)
    assert_cancelled(function()
        store:scan_entries({
            limit = 1,
            _aither_is_cancelled = cancelled._aither_is_cancelled
        })
    end)
    local page = store:scan_entries({ limit = 10 })
    assert(#page.entries == 0)
end

-- Aitheron memory retrieval shares the chat cancellation: cancelling
-- the turn stops it instead of degrading to a memory-less chat.
do
    local chat_calls = 0
    local runtime = Aither.new({
        aitherons_enabled = true,
        max_resident_aitherons = 4,
        timeout = 3,
        total_timeout = 3,
        chat_provider = {
            chat = function()
                chat_calls = chat_calls + 1
                return {
                    model = "test",
                    message = { role = "assistant", content = "reply" }
                }
            end
        },
        embedding_provider = embedding_provider({}, { batch = true }),
        vector_store = MemoryVectorStore.new()
    })
    runtime:start()
    local id = runtime:create_aitheron({
        name = "remembering",
        session_id = "user-1",
        memory = { write_policy = "explicit" }
    })
    runtime:aitheron_remember(id, "The deploy window is Friday")
    local state, is_cancelled = flag()
    state.cancelled = true
    assert_cancelled(function()
        runtime:aitheron_chat(id, {
            role = "user",
            content = "When is the deploy window?"
        }, { _aither_is_cancelled = is_cancelled })
    end)
    assert(chat_calls == 0)
    runtime:stop()
end

-- A custom embedding provider that ignores its total timeout and
-- returns late is an explicit timeout, not a silent success.
do
    local provider = {
        embed = function()
            local deadline = os.clock() + 0.05
            while os.clock() < deadline do
            end
            return { vector = { 1, 1 }, model = "m1" }
        end
    }
    local runtime = Aither.new({
        timeout = 0.01,
        total_timeout = 0.01,
        embedding_provider = provider,
        vector_store = recording_store()
    })
    runtime:start()
    local ok, err = pcall(function()
        return runtime:embed("hello")
    end)
    assert(not ok, "expected a timeout error, got success")
    assert(type(err) == "table" and err.kind == "timeout",
        "expected kind=timeout, got " .. tostring(
            type(err) == "table" and err.kind or err))
    runtime:stop()
end

print("retrieval cancellation tests passed")
