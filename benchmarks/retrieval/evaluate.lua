-- Retrieval quality evaluation against a real embedding provider.
--
-- Indexes the versioned corpus in corpus.json through the Aither Lua
-- Runtime (index_documents / retrieve) with the Ollama embedding provider
-- and the built-in in-memory VectorStore, then reports recall@k and MRR
-- per configuration. Every configuration runs the same corpus, queries,
-- model, similarity and raw result limit; only chunking changes.
--
-- Usage (from the repository root, with the native transport built):
--   LUA_PATH="src/?.lua;src/?/init.lua;;" \
--   LUA_CPATH="build/native/lua/?.so;build/native/lua/?/?.so;;" \
--   lua benchmarks/retrieval/evaluate.lua [--model NAME] [--base-url URL]
--       [--limit N] [--output PATH]
--   lua benchmarks/retrieval/evaluate.lua --self-test
--   lua benchmarks/retrieval/evaluate.lua --validate-corpus
--
-- Requires a running Ollama with the embedding model pulled, for example:
--   ollama pull nomic-embed-text:latest
-- The harness fails explicitly when the provider is unreachable or the
-- model is missing; it never substitutes a fake embedding.

local script_dir = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."

local JSON = require("aither.codecs.json")

local RECALL_KS = { 1, 3, 5, 10 }

local CONFIGURATIONS = {
    { name = "unchunked", chunking = nil },
    {
        name = "chunk-600-80",
        chunking = { max_chars = 600, overlap_chars = 80 }
    },
    {
        name = "chunk-280-40",
        chunking = { max_chars = 280, overlap_chars = 40 }
    }
}

local function fail(message)
    io.stderr:write("retrieval evaluation: " .. message .. "\n")
    os.exit(1)
end

local function read_file(path)
    local handle = io.open(path, "rb")
    if not handle then
        fail("cannot open " .. path)
    end
    local content = handle:read("*a")
    handle:close()
    return content
end

local function load_corpus(path)
    local corpus = JSON.decode(read_file(path))
    if type(corpus) ~= "table" or type(corpus.version) ~= "number" then
        fail("corpus must carry a numeric version")
    end
    if type(corpus.documents) ~= "table" or #corpus.documents == 0 then
        fail("corpus has no documents")
    end
    if type(corpus.queries) ~= "table" or #corpus.queries == 0 then
        fail("corpus has no queries")
    end
    local document_ids = {}
    for index, document in ipairs(corpus.documents) do
        if type(document.id) ~= "string" or document.id == ""
            or type(document.text) ~= "string" or document.text == "" then
            fail("document at index " .. index .. " needs id and text")
        end
        if document_ids[document.id] then
            fail("duplicate document id " .. document.id)
        end
        document_ids[document.id] = true
    end
    local query_ids = {}
    for index, query in ipairs(corpus.queries) do
        if type(query.id) ~= "string" or query.id == ""
            or type(query.text) ~= "string" or query.text == ""
            or type(query.expected) ~= "table" or #query.expected == 0 then
            fail("query at index " .. index .. " needs id, text, expected")
        end
        if query_ids[query.id] then
            fail("duplicate query id " .. query.id)
        end
        query_ids[query.id] = true
        for _, expected_id in ipairs(query.expected) do
            if not document_ids[expected_id] then
                fail("query " .. query.id
                    .. " expects unknown document " .. tostring(expected_id))
            end
        end
    end
    return corpus
end

-- Metrics over one deduplicated source ranking. ranked_ids is the ordered
-- list of distinct source document ids; expected is the relevant set.
-- Returns recall per k and the reciprocal rank of the first relevant hit.
local function query_metrics(ranked_ids, expected)
    local relevant = {}
    for _, id in ipairs(expected) do
        relevant[id] = true
    end
    local hits = {}
    local reciprocal_rank = 0
    local found = 0
    for rank, id in ipairs(ranked_ids) do
        if relevant[id] then
            found = found + 1
            if reciprocal_rank == 0 then
                reciprocal_rank = 1 / rank
            end
        end
        hits[rank] = found
    end
    local recall = {}
    for _, k in ipairs(RECALL_KS) do
        local at_k = hits[math.min(k, #ranked_ids)] or 0
        recall[k] = at_k / #expected
    end
    return recall, reciprocal_rank
end

local function self_test()
    -- Hand-checked rankings: the arithmetic under test is the metric
    -- definition, not an embedding stand-in.
    local recall, rr = query_metrics({ "a", "b", "c" }, { "a" })
    assert(recall[1] == 1 and recall[3] == 1 and rr == 1)
    recall, rr = query_metrics({ "x", "y", "a", "b" }, { "a", "b" })
    assert(recall[1] == 0 and recall[3] == 0.5 and recall[5] == 1)
    assert(math.abs(rr - 1 / 3) < 1e-12)
    recall, rr = query_metrics({ "x", "y" }, { "a" })
    assert(recall[10] == 0 and rr == 0)
    recall, rr = query_metrics({}, { "a" })
    assert(recall[1] == 0 and rr == 0)
    print("retrieval evaluation self-test passed")
end

local function parse_args()
    local options = {
        model = "nomic-embed-text:latest",
        base_url = "http://127.0.0.1:11434",
        limit = 10,
        corpus = script_dir .. "/corpus.json",
        output = nil,
        self_test = false,
        validate_corpus = false
    }
    local index = 1
    while index <= #arg do
        local flag = arg[index]
        local function value()
            index = index + 1
            if index > #arg then
                fail(flag .. " requires a value")
            end
            return arg[index]
        end
        if flag == "--model" then
            options.model = value()
        elseif flag == "--base-url" then
            options.base_url = value()
        elseif flag == "--limit" then
            options.limit = tonumber(value())
            if not options.limit or options.limit < 1
                or options.limit ~= math.floor(options.limit) then
                fail("--limit must be a positive integer")
            end
        elseif flag == "--corpus" then
            options.corpus = value()
        elseif flag == "--output" then
            options.output = value()
        elseif flag == "--self-test" then
            options.self_test = true
        elseif flag == "--validate-corpus" then
            options.validate_corpus = true
        else
            fail("unknown argument " .. tostring(flag))
        end
        index = index + 1
    end
    return options
end

local function source_id(document)
    if document.metadata and document.metadata.aither_source_id then
        return document.metadata.aither_source_id
    end
    return document.id
end

local function run_configuration(corpus, options, configuration)
    local Aither = require("aither")
    local OllamaEmbeddings = require("aither.providers.ollama.embeddings")
    local MemoryVectorStore = require("aither.providers.memory.vector_store")

    local runtime = Aither.new({
        timeout = 120,
        total_timeout = 300,
        embedding_provider = OllamaEmbeddings.new({
            model = options.model,
            base_url = options.base_url
        }),
        vector_store = MemoryVectorStore.new({ similarity = "cosine" })
    })
    runtime:start()

    local documents = {}
    for index, document in ipairs(corpus.documents) do
        documents[index] = { id = document.id, text = document.text }
    end
    local index_options = nil
    if configuration.chunking then
        index_options = { chunking = configuration.chunking }
    end
    local indexed = runtime:index_documents(documents, index_options)

    -- Probe the embedding space through the same provider so the report
    -- logs the dimensions the model actually returned.
    local probe = OllamaEmbeddings.new({
        model = options.model,
        base_url = options.base_url
    }):embed("dimension probe", { timeout = 120 })

    local totals = { mrr = 0 }
    for _, k in ipairs(RECALL_KS) do
        totals[k] = 0
    end
    local per_query = {}
    for _, query in ipairs(corpus.queries) do
        local results = runtime:retrieve(query.text, {
            limit = options.limit
        })
        local ranked_ids = {}
        local ranked_scores = {}
        local seen = {}
        local raw_ids = {}
        for _, result in ipairs(results) do
            raw_ids[#raw_ids + 1] = result.document.id
            local id = source_id(result.document)
            if not seen[id] then
                seen[id] = true
                ranked_ids[#ranked_ids + 1] = id
                ranked_scores[#ranked_scores + 1] = result.score
            end
        end
        local recall, reciprocal_rank =
            query_metrics(ranked_ids, query.expected)
        for _, k in ipairs(RECALL_KS) do
            totals[k] = totals[k] + recall[k]
        end
        totals.mrr = totals.mrr + reciprocal_rank
        local recall_by_k = {}
        for _, k in ipairs(RECALL_KS) do
            recall_by_k["recall_at_" .. k] = recall[k]
        end
        per_query[#per_query + 1] = {
            query_id = query.id,
            expected = query.expected,
            ranked_source_ids = ranked_ids,
            ranked_source_scores = ranked_scores,
            top1_margin = ranked_scores[2]
                and (ranked_scores[1] - ranked_scores[2]) or JSON.null,
            raw_result_ids = raw_ids,
            reciprocal_rank = reciprocal_rank,
            recall = recall_by_k
        }
    end
    runtime:stop()

    local query_count = #corpus.queries
    local margin_total, margin_min, margin_count = 0, nil, 0
    for _, entry in ipairs(per_query) do
        if type(entry.top1_margin) == "number" then
            margin_total = margin_total + entry.top1_margin
            margin_count = margin_count + 1
            if not margin_min or entry.top1_margin < margin_min then
                margin_min = entry.top1_margin
            end
        end
    end
    local summary = {
        mrr = totals.mrr / query_count,
        mean_top1_margin = margin_count > 0
            and margin_total / margin_count or JSON.null,
        min_top1_margin = margin_min or JSON.null
    }
    for _, k in ipairs(RECALL_KS) do
        summary["recall_at_" .. k] = totals[k] / query_count
    end
    return {
        name = configuration.name,
        chunking = configuration.chunking or JSON.null,
        indexed_entries = indexed,
        dimensions = #probe.vector,
        model = probe.model,
        summary = summary,
        per_query = per_query
    }
end

local function main()
    local options = parse_args()
    if options.self_test then
        self_test()
        return
    end
    local corpus = load_corpus(options.corpus)
    if options.validate_corpus then
        print(string.format(
            "corpus v%d valid: %d documents, %d queries",
            corpus.version, #corpus.documents, #corpus.queries))
        return
    end

    local started = os.time()
    local configurations = {}
    for _, configuration in ipairs(CONFIGURATIONS) do
        io.stderr:write("running configuration "
            .. configuration.name .. "\n")
        local ok, result = pcall(
            run_configuration, corpus, options, configuration)
        if not ok then
            fail("configuration " .. configuration.name
                .. " failed: " .. tostring(result)
                .. " (is Ollama running at " .. options.base_url
                .. " with model " .. options.model .. " pulled?)")
        end
        configurations[#configurations + 1] = result
    end

    local report = {
        corpus_version = corpus.version,
        corpus_path = options.corpus,
        document_count = #corpus.documents,
        query_count = #corpus.queries,
        model = options.model,
        base_url = options.base_url,
        vector_store = "memory (cosine)",
        raw_result_limit = options.limit,
        ranking = "deduplicated by source document id, best rank kept",
        started_at_unix = started,
        configurations = configurations
    }
    local encoded = JSON.encode(report)
    if options.output then
        local handle = io.open(options.output, "wb")
        if not handle then
            fail("cannot write " .. options.output)
        end
        handle:write(encoded, "\n")
        handle:close()
    end

    print(string.format(
        "corpus v%d: %d documents, %d queries, model %s, "
            .. "raw limit %d, store memory/cosine",
        corpus.version, #corpus.documents, #corpus.queries,
        options.model, options.limit))
    for _, configuration in ipairs(configurations) do
        local function margin_text(value)
            if type(value) ~= "number" then
                return "n/a"
            end
            return string.format("%.4f", value)
        end
        print(string.format(
            "%s: indexed=%d dimensions=%d recall@1=%.4f recall@3=%.4f "
                .. "recall@5=%.4f recall@10=%.4f mrr=%.4f "
                .. "mean_top1_margin=%s min_top1_margin=%s",
            configuration.name, configuration.indexed_entries,
            configuration.dimensions,
            configuration.summary.recall_at_1,
            configuration.summary.recall_at_3,
            configuration.summary.recall_at_5,
            configuration.summary.recall_at_10,
            configuration.summary.mrr,
            margin_text(configuration.summary.mean_top1_margin),
            margin_text(configuration.summary.min_top1_margin)))
    end
end

main()
