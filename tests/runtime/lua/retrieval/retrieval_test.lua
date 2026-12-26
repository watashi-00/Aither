local Aither = require("aither")
local MemoryVectorStore = require("fixtures.lua.memory_vector_store")
local BuiltInMemoryVectorStore = require("aither.providers.memory.vector_store")

local function assert_error(callback, expected_message)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected_message, 1, true), tostring(err))
end

local documents = {
    {
        id = "first",
        text = "first document",
        metadata = { source = "one" }
    },
    {
        id = "second",
        text = "second document",
        metadata = { source = "two" }
    }
}

local embedding_calls = {}
local store_state = {
    upsert_calls = 0,
    search_calls = 0,
    delete_calls = 0,
    entries = {},
    results = {}
}
local embedding_provider = {
    embed = function(_, input, options)
        embedding_calls[#embedding_calls + 1] = input
        assert(options.timeout == 4)
        return {
            vector = { #input, 0.5 },
            model = "retrieval-test-model"
        }
    end,
    embed_many = function(_, inputs, options)
        assert(options.timeout == 4)
        local responses = {}
        for index, input in ipairs(inputs) do
            embedding_calls[#embedding_calls + 1] = input
            responses[index] = {
                vector = { #input, index },
                model = "retrieval-test-model"
            }
        end
        return responses
    end
}
local vector_store = {
    upsert = function(_, entries, options)
        store_state.upsert_calls = store_state.upsert_calls + 1
        assert(options.timeout == 4)
        assert(options.total_timeout == 9)
        store_state.entries = entries
    end,
    search = function(_, vector, options)
        store_state.search_calls = store_state.search_calls + 1
        store_state.query_vector = vector
        store_state.search_options = options
        assert(options.model == "retrieval-test-model")
        assert(options.dimensions == 2)
        assert(options.total_timeout == 9)
        return store_state.results
    end,
    delete = function(_, document_ids, options)
        store_state.delete_calls = store_state.delete_calls + 1
        store_state.deleted_ids = document_ids
        assert(options.timeout == 4)
        assert(options.total_timeout == 9)
        return #document_ids - 1
    end
}

local runtime = Aither.new({
    timeout = 4,
    total_timeout = 9,
    embedding_provider = embedding_provider,
    vector_store = vector_store
})
assert_error(function()
    runtime:index_documents(documents)
end, "RUNNING")
runtime:start()

assert(runtime:index_documents({}) == 0)
assert(store_state.upsert_calls == 0)
assert(runtime:index_documents(documents) == 2)
assert(store_state.upsert_calls == 1)
assert(#store_state.entries == 2)
assert(store_state.entries[1].document.id == "first")
assert(store_state.entries[1].vector[1] == #"first document")
assert(store_state.entries[1].model == "retrieval-test-model")
assert(store_state.entries[1].dimensions == 2)
assert(store_state.entries[2].document.id == "second")
assert(store_state.entries[2].vector[1] == #"second document")
assert(store_state.entries[2].model == "retrieval-test-model")
assert(store_state.entries[2].dimensions == 2)
assert(store_state.entries[2].document.metadata.source == "two")

store_state.results = {
    {
        document = store_state.entries[2].document,
        score = 0.9
    },
    {
        document = store_state.entries[1].document,
        score = 0.7
    }
}
local results = runtime:retrieve("find the second document", { limit = 2 })
assert(#results == 2)
assert(results[1].document.id == "second")
assert(results[1].score == 0.9)
assert(results[2].document.id == "first")
assert(results[2].document.metadata.source == "one")
assert(store_state.query_vector[1] == #"find the second document")
assert(store_state.search_options.limit == 2)
assert(store_state.search_options.timeout == 4)
assert(embedding_calls[#embedding_calls] == "find the second document")

assert_error(function()
    runtime:retrieve("query", { limit = 0 })
end, "positive integer")
assert_error(function()
    runtime:retrieve("query")
end, "positive integer")
assert_error(function()
    runtime:index_documents({
        documents[1],
        { id = "first", text = "duplicate id" }
    })
end, "duplicate id")
assert_error(function()
    runtime:index_documents({
        { id = "missing-text" }
    })
end, "text must be a non-empty string")
assert_error(function()
    runtime:index_documents({
        [1] = documents[1],
        [3] = documents[2]
    })
end, "dense array")
assert(store_state.upsert_calls == 1)

store_state.results = {
    { document = documents[1], score = 0.5 },
    { document = documents[2], score = 0.4 }
}
assert_error(function()
    runtime:retrieve("query", { limit = 1 })
end, "more results than the requested limit")
store_state.results = {
    { document = documents[1], score = math.huge }
}
assert_error(function()
    runtime:retrieve("query", { limit = 1 })
end, "score at index 1 must be finite")
assert(runtime:delete_documents({}) == 0)
assert(store_state.delete_calls == 0)
assert(runtime:delete_documents({ "first", "missing" }) == 1)
assert(store_state.delete_calls == 1)
assert(store_state.deleted_ids[1] == "first")
assert_error(function()
    runtime:delete_documents({ "first", "first" })
end, "duplicate id")
assert_error(function()
    runtime:delete_documents({ [1] = "first", [3] = "third" })
end, "dense array")
assert_error(function()
    runtime:delete_documents({ " " })
end, "non-empty string")
runtime:stop()

local no_store_runtime = Aither.new({
    timeout = 1,
    embedding_provider = embedding_provider
})
no_store_runtime:start()
assert_error(function()
    no_store_runtime:index_documents({ documents[1] })
end, "No VectorStore is configured")
assert_error(function()
    no_store_runtime:retrieve("query", { limit = 1 })
end, "No VectorStore is configured")
assert_error(function()
    no_store_runtime:delete_documents({ "first" })
end, "No VectorStore is configured")
no_store_runtime:stop()

local no_delete_runtime = Aither.new({
    timeout = 1,
    vector_store = {
        upsert = function() end,
        search = function()
            return {}
        end
    }
})
no_delete_runtime:start()
assert_error(function()
    no_delete_runtime:delete_documents({ "first" })
end, "does not support document deletion")
no_delete_runtime:stop()

local delete_failure_runtime = Aither.new({
    timeout = 1,
    vector_store = {
        upsert = function() end,
        search = function()
            return {}
        end,
        delete = function()
            return false, "backend unavailable"
        end
    }
})
delete_failure_runtime:start()
assert_error(function()
    delete_failure_runtime:delete_documents({ "first" })
end, "VectorStore delete failed: backend unavailable")
delete_failure_runtime:stop()

local mismatch_store_calls = 0
local mismatched_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            return { vector = { 1 }, model = "mismatch" }
        end,
        embed_many = function()
            return {
                { vector = { 1 }, model = "mismatch" },
                { vector = { 1, 2 }, model = "mismatch" }
            }
        end
    },
    vector_store = {
        upsert = function()
            mismatch_store_calls = mismatch_store_calls + 1
        end,
        search = function()
            return {}
        end
    }
})
mismatched_runtime:start()
assert_error(function()
    mismatched_runtime:index_documents(documents)
end, "inconsistent models or dimensions in batch")
assert(mismatch_store_calls == 0)
mismatched_runtime:stop()

local failed_upsert_runtime = Aither.new({
    timeout = 4,
    embedding_provider = embedding_provider,
    vector_store = {
        upsert = function()
            return false, "write unavailable"
        end,
        search = function()
            return {}
        end
    }
})
failed_upsert_runtime:start()
assert_error(function()
    failed_upsert_runtime:index_documents({ documents[1] })
end, "VectorStore upsert failed: write unavailable")
failed_upsert_runtime:stop()

local failed_embedding_store_calls = 0
local failed_embedding_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            error("embedding unavailable")
        end,
        embed_many = function()
            error("embedding unavailable")
        end
    },
    vector_store = {
        upsert = function()
            failed_embedding_store_calls = failed_embedding_store_calls + 1
        end,
        search = function()
            return {}
        end
    }
})
failed_embedding_runtime:start()
assert_error(function()
    failed_embedding_runtime:index_documents({ documents[1] })
end, "embedding unavailable")
assert(failed_embedding_store_calls == 0)
failed_embedding_runtime:stop()

assert_error(function()
    MemoryVectorStore.new({ max_documents = 0 })
end, "max_documents must be a positive integer")
assert_error(function()
    BuiltInMemoryVectorStore.new({ similarity = "euclidean" })
end, "similarity must be 'dot' or 'cosine'")

local memory_store = MemoryVectorStore.new({ max_documents = 2 })
memory_store:upsert({
    {
        document = documents[1],
        vector = { 1, 0 },
        model = "test-model",
        dimensions = 2
    },
    {
        document = documents[2],
        vector = { 0, 1 },
        model = "test-model",
        dimensions = 2
    }
})
local memory_results = memory_store:search({ 0, 1 }, {
    limit = 1, model = "test-model", dimensions = 2
})
assert(#memory_results == 1)
assert(memory_results[1].document.id == "second")
assert(memory_results[1].document.metadata.source == "two")
assert(memory_results[1].score == 1)
assert(#memory_store:search({ 0, 1 }, { limit = 2 }) == 2)

memory_store:upsert({
    {
        document = documents[1],
        vector = { 0, 1 },
        model = "test-model",
        dimensions = 2
    }
})
memory_results = memory_store:search({ 0, 1 }, {
    limit = 2, model = "test-model", dimensions = 2
})
assert(#memory_results == 2)
assert(memory_results[1].document.id == "first")
assert(memory_results[1].document.metadata.source == "one")

local capacity_upserted, capacity_error = memory_store:upsert({
    {
        document = documents[1],
        vector = { 1, 0 },
        model = "test-model",
        dimensions = 2
    },
    {
        document = { id = "third", text = "third document" },
        vector = { 0, 1 },
        model = "test-model",
        dimensions = 2
    }
})
assert(capacity_upserted == false)
assert(capacity_error == "VECTOR_STORE_CAPACITY_EXCEEDED")
memory_results = memory_store:search({ 0, 1 }, {
    limit = 2, model = "test-model", dimensions = 2
})
assert(memory_results[1].document.id == "first")
assert(memory_results[1].score == 1)

assert(memory_store:upsert({
    {
        document = documents[1],
        vector = { 1, 0 },
        model = "test-model",
        dimensions = 2
    }
}) ~= false)

-- The in-memory store has no fixed dimensions: entries from different
-- embedding spaces coexist and search only compares vectors with the
-- query dimensions, which is what makes in-place embedding migration
-- possible when the new model returns another dimension count.
assert(memory_store:upsert({
    {
        document = documents[1],
        vector = { 1, 2, 3 },
        model = "other-model",
        dimensions = 3
    }
}) ~= false)
memory_results = memory_store:search({ 0, 1 }, {
    limit = 2, model = "test-model", dimensions = 2
})
assert(#memory_results == 1)
assert(memory_results[1].document.id == "second")
memory_results = memory_store:search({ 1, 0, 0 }, {
    limit = 2, model = "other-model", dimensions = 3
})
assert(#memory_results == 1)
assert(memory_results[1].document.id == "first")

local default_capacity_store = MemoryVectorStore.new()
local capacity_entries = {}
for index = 1, 10000 do
    capacity_entries[index] = {
        document = {
            id = "default-capacity-" .. index,
            text = "document " .. index
        },
        vector = { 1 },
        model = "test-model",
        dimensions = 1
    }
end
assert(default_capacity_store:upsert(capacity_entries) ~= false)
local exceeds_default_capacity, default_capacity_error =
    default_capacity_store:upsert({
        {
            document = { id = "default-capacity-overflow", text = "overflow" },
            vector = { 1 },
            model = "test-model",
            dimensions = 1
        }
    })
assert(exceeds_default_capacity == false)
assert(default_capacity_error == "VECTOR_STORE_CAPACITY_EXCEEDED")

local similarity_entries = {
    {
        document = { id = "large-x", text = "large x vector" },
        vector = { 100, 0 },
        model = "cosine-test-model",
        dimensions = 2
    },
    {
        document = { id = "aligned", text = "aligned vector" },
        vector = { 1, 1 },
        model = "cosine-test-model",
        dimensions = 2
    }
}
local dot_store = BuiltInMemoryVectorStore.new()
assert(dot_store:upsert(similarity_entries) ~= false)
local dot_results = dot_store:search({ 1, 1 }, {
    limit = 3,
    model = "cosine-test-model",
    dimensions = 2
})
assert(dot_results[1].document.id == "large-x")
assert(dot_results[1].score == 100)

local cosine_store = BuiltInMemoryVectorStore.new({ similarity = "cosine" })
assert(cosine_store:upsert(similarity_entries) ~= false)
local cosine_results = cosine_store:search({ 1, 1 }, {
    limit = 3,
    model = "cosine-test-model",
    dimensions = 2
})
assert(cosine_results[1].document.id == "aligned")
assert(math.abs(cosine_results[1].score - 1) < 1e-12)
assert(cosine_results[2].document.id == "large-x")
assert(math.abs(cosine_results[2].score - math.sqrt(0.5)) < 1e-12)
local cosine_top_two = cosine_store:search({ 1, 1 }, {
    limit = 2,
    model = "cosine-test-model",
    dimensions = 2
})
assert(#cosine_top_two == 2)
for index, result in ipairs(cosine_top_two) do
    assert(result.document.id == cosine_results[index].document.id)
    assert(result.score == cosine_results[index].score)
end
-- Zero vectors are rejected by every built-in store, in both
-- similarity modes, on upsert and on search: the cosine stores
-- cannot rank a vector with no direction, and the in-memory store
-- follows the same contract instead of scoring it 0.
for _, zero_store in ipairs({ dot_store, cosine_store }) do
    local zero_upserted, zero_reason = zero_store:upsert({
        {
            document = { id = "zero", text = "zero vector" },
            vector = { 0, 0 },
            model = "cosine-test-model",
            dimensions = 2
        }
    })
    assert(zero_upserted == false)
    assert(zero_reason == "invalid_vector")
    assert_error(function()
        zero_store:search({ 0, 0 }, {
            limit = 3,
            model = "cosine-test-model",
            dimensions = 2
        })
    end, "zero vector")
end

local built_in_store = BuiltInMemoryVectorStore.new()
assert(built_in_store:upsert({
    {
        document = documents[1],
        vector = { 1, 0 },
        model = "retrieval-test-model",
        dimensions = 2
    },
    {
        document = documents[2],
        vector = { 0, 1 },
        model = "retrieval-test-model",
        dimensions = 2
    }
}) ~= false)
assert(#built_in_store:search({ 0, 1 }, {
    limit = 2, model = "other-model", dimensions = 2
}) == 0)
assert(built_in_store:delete({ "first", "missing" }) == 1)
local remaining_results = built_in_store:search({ 0, 1 }, {
    limit = 2, model = "retrieval-test-model", dimensions = 2
})
assert(#remaining_results == 1)
assert(remaining_results[1].document.id == "second")
assert(built_in_store:delete({ "second" }) == 1)
assert(built_in_store:delete({ "second" }) == 0)
assert(#built_in_store:search({ 1, 0 }, {
    limit = 1, model = "new-model", dimensions = 2
}) == 0)
assert(built_in_store:upsert({
    {
        document = { id = "third", text = "third document" },
        vector = { 1, 2, 3 },
        model = "new-model",
        dimensions = 3
    }
}) ~= false)
assert(#built_in_store:search({ 1, 2, 3 }, {
    limit = 1, model = "new-model", dimensions = 3
}) == 1)


-- Chunking, metadata filters, bounded batches, and reindex cleanup.
local chunk_store = BuiltInMemoryVectorStore.new({ similarity = "cosine" })
local batch_sizes = {}
local chunk_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function(_, input)
            return { vector = { #input, 1 }, model = "chunk-model" }
        end,
        embed_many = function(_, inputs)
            batch_sizes[#batch_sizes + 1] = #inputs
            local responses = {}
            for index, input in ipairs(inputs) do
                responses[index] = {
                    vector = { #input, index },
                    model = "chunk-model"
                }
            end
            return responses
        end
    },
    vector_store = chunk_store
})
chunk_runtime:start()
local long_text = "alpha beta gamma delta epsilon zeta eta theta iota kappa"
local indexed_chunks = chunk_runtime:index_documents({
    { id = "long", text = long_text, metadata = { tenant = "a", kind = "doc" } },
    { id = "other", text = "unrelated short text", metadata = { tenant = "b" } }
}, {
    chunking = { max_chars = 20, overlap_chars = 5 },
    embedding_batch_size = 2
})
assert(indexed_chunks > 3)
for _, size in ipairs(batch_sizes) do
    assert(size <= 2)
end
local chunk_results = chunk_runtime:retrieve("alpha", {
    limit = 10,
    filter = { tenant = "a" }
})
assert(#chunk_results >= 2)
for _, result in ipairs(chunk_results) do
    assert(result.document.metadata.tenant == "a")
    assert(result.document.metadata.aither_source_id == "long")
    assert(result.document.id:match("^long#chunk%-%d+$"))
    assert(result.document.metadata.aither_chunk_count == #chunk_results)
    assert(#result.document.text <= 20)
end
-- Overlap: consecutive chunks share text.
table.sort(chunk_results, function(left, right)
    return left.document.metadata.aither_chunk_index
        < right.document.metadata.aither_chunk_index
end)
local first_chunk = chunk_results[1].document
local second_chunk = chunk_results[2].document
assert(second_chunk.metadata.aither_chunk_start
    <= first_chunk.metadata.aither_chunk_end)
-- Filter with no matches returns empty, never unfiltered results.
assert(#chunk_runtime:retrieve("alpha", {
    limit = 5,
    filter = { tenant = "missing" }
}) == 0)
assert_error(function()
    chunk_runtime:retrieve("alpha", { limit = 1, filter = {} })
end, "must not be empty")
assert_error(function()
    chunk_runtime:retrieve("alpha", {
        limit = 1, filter = { tenant = { nested = true } }
    })
end, "strings, finite numbers, or booleans")
-- Reindex with shorter text removes stale chunks, keeps other tenants.
local reindexed = chunk_runtime:index_documents({
    { id = "long", text = "alpha beta", metadata = { tenant = "a" } }
}, { chunking = { max_chars = 20, overlap_chars = 5 } })
assert(reindexed == 1)
local after_reindex = chunk_runtime:retrieve("alpha", {
    limit = 10,
    filter = { aither_source_id = "long" }
})
assert(#after_reindex == 1)
assert(after_reindex[1].document.id == "long#chunk-1")
assert(#chunk_runtime:retrieve("unrelated", {
    limit = 5,
    filter = { tenant = "b" }
}) == 1)
assert_error(function()
    chunk_runtime:index_documents({
        { id = "x", text = "hello world" }
    }, { chunking = { max_chars = 5, overlap_chars = 5 } })
end, "smaller than max_chars")
chunk_runtime:stop()

-- A store without filter support must fail explicitly, never ignore it.
local unfiltered_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            return { vector = { 1, 0 }, model = "chunk-model" }
        end
    },
    vector_store = {
        upsert = function() end,
        search = function()
            return {}
        end
    }
})
unfiltered_runtime:start()
assert_error(function()
    unfiltered_runtime:retrieve("query", {
        limit = 1,
        filter = { tenant = "a" }
    })
end, "does not support metadata filters")
assert_error(function()
    unfiltered_runtime:index_documents({
        { id = "x", text = "hello world, hello retrieval" }
    }, { chunking = { max_chars = 10 } })
end, "delete_matching")
unfiltered_runtime:stop()

-- Embedding batch failure: earlier batches stay indexed, error propagates.
local failing_batch_store = BuiltInMemoryVectorStore.new()
local embed_call = 0
local failing_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function(_, input)
            return { vector = { #input, 1 }, model = "chunk-model" }
        end,
        embed_many = function(_, inputs)
            embed_call = embed_call + 1
            if embed_call == 2 then
                error("embedding batch unavailable")
            end
            local responses = {}
            for index, input in ipairs(inputs) do
                responses[index] = {
                    vector = { #input, index },
                    model = "chunk-model"
                }
            end
            return responses
        end
    },
    vector_store = failing_batch_store
})
failing_runtime:start()
assert_error(function()
    failing_runtime:index_documents({
        { id = "d1", text = "first" },
        { id = "d2", text = "second" },
        { id = "d3", text = "third" }
    }, { embedding_batch_size = 2 })
end, "embedding batch unavailable")
assert(#failing_batch_store:search({ 5, 1 }, {
    limit = 10, model = "chunk-model", dimensions = 2
}) == 2)
failing_runtime:stop()

-- min_score is inclusive in the store's own scale and pushed down
-- before the limit: with dot-product scores 2, 1, and 0 against the
-- query, min_score = 1 keeps the exact-boundary result and drops the
-- orthogonal one, and limit = 1 still returns the best passing entry.
local min_score_store = BuiltInMemoryVectorStore.new()
assert(min_score_store.supports_min_score == true)
local min_score_embeddings = 0
local min_score_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            min_score_embeddings = min_score_embeddings + 1
            return { vector = { 1, 0 }, model = "min-score-model" }
        end,
        embed_many = function(_, inputs)
            local vectors = { { 2, 0 }, { 1, 0 }, { 0, 1 } }
            local responses = {}
            for index in ipairs(inputs) do
                responses[index] = {
                    vector = vectors[index],
                    model = "min-score-model"
                }
            end
            return responses
        end
    },
    vector_store = min_score_store
})
min_score_runtime:start()
min_score_runtime:index_documents({
    { id = "best", text = "best" },
    { id = "edge", text = "edge" },
    { id = "orth", text = "orth" }
})
local thresholded = min_score_runtime:retrieve("query", {
    limit = 10, min_score = 1
})
assert(#thresholded == 2)
assert(thresholded[1].document.id == "best" and thresholded[1].score == 2)
assert(thresholded[2].document.id == "edge" and thresholded[2].score == 1)
assert(#min_score_runtime:retrieve("query", {
    limit = 1, min_score = 1
}) == 1)
assert(#min_score_runtime:retrieve("query", {
    limit = 10, min_score = 2.5
}) == 0)
assert(#min_score_runtime:retrieve("query", { limit = 10 }) == 3)
-- Unknown options fail explicitly instead of being ignored, before
-- any embedding call is spent.
local embeddings_before = min_score_embeddings
assert_error(function()
    min_score_runtime:retrieve("query", { limit = 1, hybrid = true })
end, "Unsupported retrieve option: hybrid")
assert_error(function()
    min_score_runtime:retrieve("query", { limit = 1, rerank = true })
end, "Unsupported retrieve option: rerank")
assert_error(function()
    min_score_runtime:retrieve("query", {
        limit = 1, min_score = math.huge
    })
end, "min_score must be a finite number")
assert_error(function()
    min_score_runtime:retrieve("query", {
        limit = 1, min_score = "high"
    })
end, "min_score must be a finite number")
assert(min_score_embeddings == embeddings_before)
min_score_runtime:stop()

-- A store without declared min-score support fails explicitly, also
-- before the embedding call; a store that declares support but
-- returns a below-threshold result violates the contract.
local unsupported_embeddings = 0
local unsupported_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            unsupported_embeddings = unsupported_embeddings + 1
            return { vector = { 1, 0 }, model = "min-score-model" }
        end
    },
    vector_store = {
        upsert = function() end,
        search = function()
            return { { document = { id = "x", text = "x" }, score = 0.1 } }
        end
    }
})
unsupported_runtime:start()
assert_error(function()
    unsupported_runtime:retrieve("query", { limit = 1, min_score = 0.9 })
end, "does not support min_score")
assert(unsupported_embeddings == 0)
unsupported_runtime:stop()

local lying_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            return { vector = { 1, 0 }, model = "min-score-model" }
        end
    },
    vector_store = {
        supports_min_score = true,
        upsert = function() end,
        search = function(_, _, options)
            assert(options.min_score == 0.9)
            return { { document = { id = "x", text = "x" }, score = 0.1 } }
        end
    }
})
lying_runtime:start()
assert_error(function()
    lying_runtime:retrieve("query", { limit = 1, min_score = 0.9 })
end, "below the requested min_score")
lying_runtime:stop()


-- Reserved metadata, chunked deletion, batch model uniformity,
-- UTF-8 chunk boundaries, zero vectors, and the required retrieve
-- limit.
local hardening_store = BuiltInMemoryVectorStore.new()
local hardening_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function(_, input)
            return { vector = { #input, 1 }, model = "hardening-model" }
        end,
        embed_many = function(_, inputs)
            local responses = {}
            for index, input in ipairs(inputs) do
                responses[index] = {
                    vector = { #input, index },
                    model = "hardening-model"
                }
            end
            return responses
        end
    },
    vector_store = hardening_store
})
hardening_runtime:start()

-- Caller metadata cannot set reserved aither_ keys, chunked or not:
-- chunking would silently overwrite them, and an unchunked spoof of
-- aither_source_id would be deleted by that source's reindex cleanup.
assert_error(function()
    hardening_runtime:index_documents({
        { id = "spoof", text = "spoofed chunk",
          metadata = { aither_source_id = "victim" } }
    })
end, "reserved for the Runtime")
assert_error(function()
    hardening_runtime:index_documents({
        { id = "spoof", text = "spoofed chunk",
          metadata = { aither_chunk_index = 1 } }
    }, { chunking = { max_chars = 4 } })
end, "reserved for the Runtime")
assert_error(function()
    hardening_runtime:index_documents({
        { id = "spoof", text = "spoofed memory",
          metadata = { aither_memory = true,
                       aither_memory_namespace = "session" } }
    })
end, "reserved for the Runtime")
hardening_runtime:index_documents({
    { id = "bystander", text = "bystander document",
      metadata = { tenant = "a" } }
})
hardening_runtime:index_documents({
    { id = "victim", text = "alpha beta gamma delta" }
}, { chunking = { max_chars = 6 } })
hardening_runtime:index_documents({
    { id = "victim", text = "alpha beta" }
}, { chunking = { max_chars = 6 } })
assert(#hardening_runtime:retrieve("bystander", {
    limit = 5, filter = { tenant = "a" }
}) == 1)

-- Deleting a chunked source deletes its chunks and counts the
-- source once; a plain copy beside the chunks goes too, and a
-- repeated delete counts nothing.
assert(hardening_runtime:delete_documents({ "victim" }) == 1)
assert(#hardening_runtime:retrieve("alpha", {
    limit = 10, filter = { aither_source_id = "victim" }
}) == 0)
assert(hardening_runtime:delete_documents({ "victim" }) == 0)
hardening_runtime:index_documents({
    { id = "both", text = "plain copy" }
})
hardening_runtime:index_documents({
    { id = "both", text = "chunked copy with several words here" }
}, { chunking = { max_chars = 8 } })
hardening_runtime:index_documents({
    { id = "plain", text = "plain only" }
})
assert(hardening_runtime:delete_documents(
    { "both", "plain", "missing" }) == 2)
assert(#hardening_runtime:retrieve("copy", {
    limit = 10, filter = { aither_source_id = "both" }
}) == 0)
assert(#hardening_runtime:retrieve("plain", { limit = 10 }) == 1)

-- A one-byte window over multibyte text emits whole characters,
-- and an overlap landing inside a character advances to its end.
local function chunked_documents(id, text, max_chars, overlap)
    hardening_runtime:index_documents({
        { id = id, text = text }
    }, { chunking = {
        max_chars = max_chars, overlap_chars = overlap } })
    local results = hardening_runtime:retrieve("chunk", {
        limit = 50, filter = { aither_source_id = id }
    })
    table.sort(results, function(left, right)
        return left.document.metadata.aither_chunk_index
            < right.document.metadata.aither_chunk_index
    end)
    local documents = {}
    for index, result in ipairs(results) do
        documents[index] = result.document
        assert(utf8.len(result.document.text) ~= nil,
            "chunk is not valid UTF-8: " .. result.document.id)
        local start_byte = text:byte(
            result.document.metadata.aither_chunk_start)
        assert(start_byte < 128 or start_byte >= 192,
            "chunk starts inside a character: " .. result.document.id)
    end
    return documents
end
local e_acute = "\195\169"
local one_byte = chunked_documents(
    "utf8-one", e_acute .. e_acute .. "x", 1, 0)
assert(#one_byte == 3)
assert(one_byte[1].text == e_acute)
assert(one_byte[1].metadata.aither_chunk_start == 1)
assert(one_byte[1].metadata.aither_chunk_end == 2)
assert(one_byte[2].metadata.aither_chunk_start == 3)
assert(one_byte[3].text == "x")
local overlapped = chunked_documents(
    "utf8-overlap", e_acute .. e_acute .. e_acute, 2, 1)
assert(#overlapped == 3)
for _, document in ipairs(overlapped) do
    assert(document.text == e_acute)
end
local emoji = "\240\159\152\128"
local emoji_chunks = chunked_documents(
    "utf8-emoji", emoji .. emoji, 3, 2)
assert(#emoji_chunks == 2)
assert(emoji_chunks[1].text == emoji)
assert(emoji_chunks[2].text == emoji)
hardening_runtime:stop()

-- A batch answered by two embedding models (or two dimension
-- counts) is rejected before anything is stored, whether the
-- provider batches or the Runtime falls back to single embeds.
local mixed_store = BuiltInMemoryVectorStore.new()
local mixed_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            return { vector = { 1, 0 }, model = "model-a" }
        end,
        embed_many = function(_, inputs)
            local responses = {}
            for index in ipairs(inputs) do
                responses[index] = {
                    vector = { 1, index },
                    model = index == 1 and "model-a" or "model-b"
                }
            end
            return responses
        end
    },
    vector_store = mixed_store
})
mixed_runtime:start()
assert_error(function()
    mixed_runtime:index_documents({
        { id = "a", text = "aaa" },
        { id = "b", text = "bbb" }
    })
end, "inconsistent models or dimensions in batch")
assert(#mixed_store:scan_entries({ limit = 10 }).entries == 0)
mixed_runtime:stop()

local switching_calls = 0
local switching_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            switching_calls = switching_calls + 1
            return {
                vector = { 1, switching_calls },
                model = switching_calls == 1 and "model-a" or "model-b"
            }
        end
    },
    vector_store = BuiltInMemoryVectorStore.new()
})
switching_runtime:start()
assert_error(function()
    switching_runtime:embed_many({ "one", "two" })
end, "inconsistent models or dimensions in batch")
switching_runtime:stop()

-- A zero embedding vector is rejected at the provider boundary, so
-- indexing and retrieval fail the same way against every store.
local zero_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            return { vector = { 0, 0 }, model = "zero-model" }
        end,
        embed_many = function(_, inputs)
            local responses = {}
            for index in ipairs(inputs) do
                responses[index] = {
                    vector = { 0, 0 }, model = "zero-model" }
            end
            return responses
        end
    },
    vector_store = BuiltInMemoryVectorStore.new()
})
zero_runtime:start()
assert_error(function()
    zero_runtime:embed("query")
end, "zero vector")
assert_error(function()
    zero_runtime:index_documents({ { id = "z", text = "zero" } })
end, "zero vector")
assert_error(function()
    zero_runtime:retrieve("query", { limit = 1 })
end, "zero vector")
zero_runtime:stop()

-- The retrieve limit is required, matching the TypeScript type:
-- omitting options or the limit fails instead of defaulting.
local limit_runtime = Aither.new({
    timeout = 1,
    embedding_provider = {
        embed = function()
            return { vector = { 1, 0 }, model = "limit-model" }
        end
    },
    vector_store = BuiltInMemoryVectorStore.new()
})
limit_runtime:start()
assert_error(function()
    limit_runtime:retrieve("query", {})
end, "options.limit must be a positive integer")
assert_error(function()
    limit_runtime:retrieve("query")
end, "options.limit must be a positive integer")
limit_runtime:stop()

print("retrieval tests passed")
