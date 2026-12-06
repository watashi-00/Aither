local Aither = require("aither")
local MemoryVectorStore = require("tests.fixtures.memory_vector_store")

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
        store_state.entries = entries
    end,
    search = function(_, vector, options)
        store_state.search_calls = store_state.search_calls + 1
        store_state.query_vector = vector
        store_state.search_options = options
        return store_state.results
    end
}

local runtime = Aither.new({
    debug = false,
    timeout = 4,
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
assert(store_state.entries[2].document.id == "second")
assert(store_state.entries[2].vector[1] == #"second document")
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
runtime:stop()

local no_store_runtime = Aither.new({
    debug = false,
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
no_store_runtime:stop()

local mismatch_store_calls = 0
local mismatched_runtime = Aither.new({
    debug = false,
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
end, "inconsistent dimensions")
assert(mismatch_store_calls == 0)
mismatched_runtime:stop()

local failed_upsert_runtime = Aither.new({
    debug = false,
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
    debug = false,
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

local memory_store = MemoryVectorStore.new({ max_documents = 2 })
memory_store:upsert({
    { document = documents[1], vector = { 1, 0 } },
    { document = documents[2], vector = { 0, 1 } }
})
local memory_results = memory_store:search({ 0, 1 }, { limit = 1 })
assert(#memory_results == 1)
assert(memory_results[1].document.id == "second")
assert(memory_results[1].document.metadata.source == "two")
assert(memory_results[1].score == 1)

memory_store:upsert({
    { document = documents[1], vector = { 0, 1 } }
})
memory_results = memory_store:search({ 0, 1 }, { limit = 2 })
assert(#memory_results == 2)
assert(memory_results[1].document.id == "first")
assert(memory_results[1].document.metadata.source == "one")

local capacity_upserted, capacity_error = memory_store:upsert({
    { document = documents[1], vector = { 1, 0 } },
    { document = { id = "third", text = "third document" }, vector = { 0, 1 } }
})
assert(capacity_upserted == false)
assert(capacity_error == "VECTOR_STORE_CAPACITY_EXCEEDED")
memory_results = memory_store:search({ 0, 1 }, { limit = 2 })
assert(memory_results[1].document.id == "first")
assert(memory_results[1].score == 1)

assert(memory_store:upsert({
    { document = documents[1], vector = { 1, 0 } }
}) ~= false)

local upserted, dimension_error = memory_store:upsert({
    { document = { id = "third", text = "third document" }, vector = { 1, 2, 3 } }
})
assert(upserted == false)
assert(dimension_error == "VECTOR_STORE_DIMENSION_MISMATCH")
memory_results = memory_store:search({ 0, 1 }, { limit = 2 })
assert(#memory_results == 2)
assert_error(function()
    memory_store:search({ 1, 2, 3 }, { limit = 1 })
end, "different dimensions")

local default_capacity_store = MemoryVectorStore.new()
local capacity_entries = {}
for index = 1, 10000 do
    capacity_entries[index] = {
        document = {
            id = "default-capacity-" .. index,
            text = "document " .. index
        },
        vector = { 1 }
    }
end
assert(default_capacity_store:upsert(capacity_entries) ~= false)
local exceeds_default_capacity, default_capacity_error =
    default_capacity_store:upsert({
        {
            document = { id = "default-capacity-overflow", text = "overflow" },
            vector = { 1 }
        }
    })
assert(exceeds_default_capacity == false)
assert(default_capacity_error == "VECTOR_STORE_CAPACITY_EXCEEDED")

print("retrieval tests passed")
