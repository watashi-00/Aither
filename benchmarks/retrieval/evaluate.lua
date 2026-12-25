-- Retrieval quality evaluation against a real embedding provider.
--
-- Protocol series 2. Series 1 (the first merged harness) requested a raw
-- result limit of 10 and deduplicated afterwards, so a chunked
-- configuration could return fewer than 10 distinct source documents and
-- its recall@10 was really recall at that smaller distinct depth. It also
-- embedded document and query text without the task prefixes the recorded
-- model expects, and its JSON carried neither the model digest nor a
-- corpus hash. Series 2 numbers are a new series and must not be compared
-- against series 1 numbers.
--
-- Series 2 protocol: every configuration indexes the same corpus with the
-- same model, store and similarity, then retrieves every indexed entry,
-- deduplicates by source document keeping the best rank, and only then
-- truncates to the evaluated depth of 10 distinct source documents.
-- Recall@k and MRR are therefore measured at the same distinct depth in
-- every configuration; only chunking changes. Document chunks are embedded
-- with the document task prefix and queries with the query task prefix
-- (nomic-embed-text defaults; overridable, and recorded in the report).
--
-- Usage (from the repository root, with the native transport built):
--   LUA_PATH="src/?.lua;src/?/init.lua;;" \
--   LUA_CPATH="build/native/lua/?.so;build/native/lua/?/?.so;;" \
--   lua benchmarks/retrieval/evaluate.lua [--model NAME] [--base-url URL]
--       [--document-prefix TEXT] [--query-prefix TEXT] [--output PATH]
--       [--store memory|qdrant] [--qdrant-url URL]
--       [--collection-prefix NAME] [--run-id ID]
--   lua benchmarks/retrieval/evaluate.lua --self-test
--   lua benchmarks/retrieval/evaluate.lua --validate-corpus
--
-- The store is the one deliberate variable beside the model: memory is
-- the recorded protocol, qdrant runs the identical corpus, queries,
-- configurations, prefixes, deduplication, and evaluated depth against
-- a live Qdrant collection per configuration with exact (brute-force)
-- cosine search, so the ranking is ground truth for that store rather
-- than an HNSW approximation. Collections are created fresh under a
-- run-scoped name, checked absent before indexing, and deleted after
-- each configuration; the report records the server version, the
-- collection names, and the cleanup outcome.
--
-- There is no raw limit option: a limit below the evaluated depth would
-- silently relabel recall at a shallower depth as recall@5 or recall@10.
--
-- Requires a running Ollama with the embedding model pulled, for example:
--   ollama pull nomic-embed-text:latest
-- The harness fails explicitly when the provider is unreachable, the model
-- is missing, or its digest cannot be read; it never substitutes a fake
-- embedding and never reports a run without provenance.

local script_dir = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."

local JSON = require("aither.codecs.json")

local PROTOCOL_SERIES = 2
local EVALUATED_DEPTH = 10
local RECALL_KS = { 1, 3, 5, 10 }
local DEFAULT_MODEL = "nomic-embed-text:latest"
-- Task prefixes the nomic-embed-text model card requires for retrieval.
local NOMIC_DOCUMENT_PREFIX = "search_document: "
local NOMIC_QUERY_PREFIX = "search_query: "
-- mxbai-embed-large takes no document prompt and requires this query
-- prompt for retrieval (mixedbread-ai/mxbai-embed-large-v1 model card).
-- Embedding its queries unprefixed would silently measure a usage the
-- model was not trained for, so the harness defaults it like nomic.
local MXBAI_QUERY_PREFIX =
    "Represent this sentence for searching relevant passages: "

-- Default task prefixes follow the model. Unknown models embed
-- unprefixed unless the caller passes explicit prefixes; the report
-- records the exact strings either way.
local function default_prefixes(model)
    if model:match("^nomic%-embed%-text") then
        return NOMIC_DOCUMENT_PREFIX, NOMIC_QUERY_PREFIX
    end
    if model:match("^mxbai%-embed%-large") then
        return "", MXBAI_QUERY_PREFIX
    end
    return "", ""
end

-- One fresh Qdrant collection per configuration, scoped to the run so
-- a leftover collection from an earlier run can never be silently
-- reused; the harness also checks the name is absent before indexing.
local function collection_name(prefix, run_id, configuration_name)
    return prefix .. "_" .. run_id .. "_"
        .. configuration_name:gsub("-", "_")
end

-- Minimum gate for the recorded protocol only (corpus v2, the default
-- model, its task prefixes). It is a gross-breakage floor for this
-- corpus: recall@1 allows 12 of 96 queries to miss the top rank and
-- recall@3 allows 6 of 96 to miss the top three. Passing it says nothing
-- about retrieval quality in general, on other corpora, or with other
-- models, and the gate is reported as not applicable outside the recorded
-- protocol instead of being silently applied there.
local GATE = {
    corpus_version = 2,
    model = DEFAULT_MODEL,
    recall_at_1_min = 0.875,
    recall_at_3_min = 0.9375,
    mrr_min = 0.90
}

-- Deterministic bootstrap for the MRR interval: fixed seed and resample
-- count, both recorded in the report, so the interval is reproducible
-- from the per-query reciprocal ranks.
local BOOTSTRAP_SEED = 20261224
local BOOTSTRAP_RESAMPLES = 10000
local WILSON_Z = 1.959963984540054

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
    local raw = read_file(path)
    local corpus = JSON.decode(raw)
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
    local min_chars, max_chars = nil, nil
    for index, document in ipairs(corpus.documents) do
        if type(document.id) ~= "string" or document.id == ""
            or type(document.text) ~= "string" or document.text == "" then
            fail("document at index " .. index .. " needs id and text")
        end
        if document_ids[document.id] then
            fail("duplicate document id " .. document.id)
        end
        document_ids[document.id] = true
        local chars = #document.text
        if not min_chars or chars < min_chars then
            min_chars = chars
        end
        if not max_chars or chars > max_chars then
            max_chars = chars
        end
    end
    -- Provenance is part of the measurement: every document and query
    -- records where it entered the corpus and its topic cluster, and
    -- every document names the near neighbours it must be separated
    -- from. A corpus without that record is rejected instead of
    -- silently producing numbers nobody can trace.
    if type(corpus.provenance) ~= "table"
        or type(corpus.provenance.origin) ~= "string"
        or corpus.provenance.origin == ""
        or type(corpus.provenance.method) ~= "string"
        or corpus.provenance.method == "" then
        fail("corpus must carry provenance origin and method")
    end
    local document_cluster = {}
    for _, document in ipairs(corpus.documents) do
        local provenance = document.provenance
        if type(provenance) ~= "table"
            or type(provenance.origin) ~= "string"
            or provenance.origin == ""
            or type(provenance.cluster) ~= "string"
            or provenance.cluster == ""
            or type(provenance.near_neighbors) ~= "table"
            or #provenance.near_neighbors == 0 then
            fail("document " .. document.id
                .. " needs provenance origin, cluster, near_neighbors")
        end
        for _, neighbour in ipairs(provenance.near_neighbors) do
            if not document_ids[neighbour] or neighbour == document.id then
                fail("document " .. document.id
                    .. " names unknown or self near neighbour "
                    .. tostring(neighbour))
            end
        end
        document_cluster[document.id] = provenance.cluster
    end
    local query_ids = {}
    for index, query in ipairs(corpus.queries) do
        if type(query.id) ~= "string" or query.id == ""
            or type(query.text) ~= "string" or query.text == ""
            or type(query.expected) ~= "table" or #query.expected ~= 1 then
            -- Exactly one expected document per query is what makes
            -- recall@k a per-query hit rate with a Wilson interval over
            -- queries. A multi-relevant corpus needs a different metric
            -- definition, not a silent reinterpretation of this one.
            fail("query at index " .. index
                .. " needs id, text, and exactly one expected document")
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
        local provenance = query.provenance
        if type(provenance) ~= "table"
            or type(provenance.origin) ~= "string"
            or provenance.origin == ""
            or (provenance.kind ~= "paraphrase"
                and provenance.kind ~= "distinction")
            or provenance.cluster
                ~= document_cluster[query.expected[1]] then
            fail("query " .. query.id
                .. " needs provenance origin, kind paraphrase or"
                .. " distinction, and the cluster of its expected"
                .. " document")
        end
    end
    corpus.raw_bytes = raw
    corpus.document_min_chars = min_chars
    corpus.document_max_chars = max_chars
    return corpus
end

local function sha256_hex(data)
    local transport = require("aither.transport.native")
    return (transport.sha256(data):gsub(".", function(byte)
        return string.format("%02x", string.byte(byte))
    end))
end

-- Metrics over one deduplicated source ranking truncated to the evaluated
-- depth. ranked_ids is the ordered list of distinct source document ids;
-- expected is the relevant set. Returns recall per k and the reciprocal
-- rank of the first relevant hit.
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

-- Deduplicate a raw result list by source document, keeping the best
-- rank and that entry's score, then truncate to the evaluated depth.
-- Returns the truncated ids and scores plus the distinct count before
-- truncation, so callers can prove the depth was actually reached.
local function deduplicate(results, source_id_of)
    local ranked_ids = {}
    local ranked_scores = {}
    local seen = {}
    for _, result in ipairs(results) do
        local id = source_id_of(result.document)
        if not seen[id] then
            seen[id] = true
            ranked_ids[#ranked_ids + 1] = id
            ranked_scores[#ranked_scores + 1] = result.score
        end
    end
    local distinct = #ranked_ids
    while #ranked_ids > EVALUATED_DEPTH do
        ranked_ids[#ranked_ids] = nil
        ranked_scores[#ranked_scores] = nil
    end
    return ranked_ids, ranked_scores, distinct
end

-- Wilson score interval for a binomial proportion. Recall@k on this
-- corpus is hits out of n queries with one relevant document each, so
-- the interval is over queries, not over documents.
local function wilson_interval(hits, n)
    local p = hits / n
    local z2 = WILSON_Z * WILSON_Z
    local denominator = 1 + z2 / n
    local centre = (p + z2 / (2 * n)) / denominator
    local margin = WILSON_Z
        * math.sqrt(p * (1 - p) / n + z2 / (4 * n * n)) / denominator
    return math.max(0, centre - margin), math.min(1, centre + margin)
end

-- Percentile bootstrap interval for the mean of per-query values, with a
-- fixed-seed LCG so every run over the same values reports the same
-- interval.
local function bootstrap_mean_interval(values)
    local n = #values
    local state = BOOTSTRAP_SEED
    local function next_index()
        state = (1664525 * state + 1013904223) & 0xffffffff
        -- High bits only: the low bits of this LCG cycle with a short
        -- period, and state % n at n = 32 would draw every index
        -- exactly once per resample, collapsing the interval to the
        -- mean.
        return math.floor(state / 4294967296 * n) + 1
    end
    local means = {}
    for resample = 1, BOOTSTRAP_RESAMPLES do
        local total = 0
        for _ = 1, n do
            total = total + values[next_index()]
        end
        means[resample] = total / n
    end
    table.sort(means)
    local low = means[math.max(1, math.floor(0.025 * BOOTSTRAP_RESAMPLES))]
    local high = means[math.min(BOOTSTRAP_RESAMPLES,
        math.ceil(0.975 * BOOTSTRAP_RESAMPLES))]
    return low, high
end

local function gate_verdict(corpus, options, summary)
    -- The recorded protocol includes the in-memory store; the same
    -- model on another store is a different measurement and the gate
    -- is reported as not applicable there instead of silently applied.
    local applicable = corpus.version == GATE.corpus_version
        and options.model == GATE.model
        and (options.store or "memory") == "memory"
        and options.document_prefix == NOMIC_DOCUMENT_PREFIX
        and options.query_prefix == NOMIC_QUERY_PREFIX
    if not applicable then
        return "not_applicable"
    end
    if summary.recall_at_1 >= GATE.recall_at_1_min
        and summary.recall_at_3 >= GATE.recall_at_3_min
        and summary.mrr >= GATE.mrr_min then
        return "pass"
    end
    return "fail"
end

-- Wraps the Ollama embedding provider and prepends the current task
-- prefix to every embedding input, so each indexed chunk carries the
-- document prefix and each query carries the query prefix. The harness
-- sets the prefix explicitly before the indexing phase and before the
-- query phase; embedding with no prefix set is an error, never a silent
-- unprefixed input.
local function prefixing_provider(inner, options)
    local provider = {
        supports_worker_transport = inner.supports_worker_transport,
        model = inner.model,
        current_prefix = nil
    }
    local function prefixed(input)
        if provider.current_prefix == nil then
            error("task prefix not set before embedding", 2)
        end
        return provider.current_prefix .. input
    end
    local function prefixed_many(inputs)
        local prefixed_inputs = {}
        for index, input in ipairs(inputs) do
            prefixed_inputs[index] = prefixed(input)
        end
        return prefixed_inputs
    end
    function provider:embed(input, embed_options)
        return inner:embed(prefixed(input), embed_options)
    end
    function provider:embed_many(inputs, embed_options)
        return inner:embed_many(prefixed_many(inputs), embed_options)
    end
    function provider:embed_async(input, embed_options)
        return inner:embed_async(prefixed(input), embed_options)
    end
    function provider:embed_many_async(inputs, embed_options)
        return inner:embed_many_async(
            prefixed_many(inputs), embed_options)
    end
    function provider:ready_async(ready_options)
        return inner:ready_async(ready_options)
    end
    provider.document_prefix = options.document_prefix
    provider.query_prefix = options.query_prefix
    return provider
end

local function self_test()
    -- Hand-checked rankings: the arithmetic under test is the metric
    -- definition, not an embedding stand-in.
    for _, k in ipairs(RECALL_KS) do
        assert(k <= EVALUATED_DEPTH,
            "recall k beyond the evaluated depth would be mislabeled")
    end
    local recall, rr = query_metrics({ "a", "b", "c" }, { "a" })
    assert(recall[1] == 1 and recall[3] == 1 and rr == 1)
    recall, rr = query_metrics({ "x", "y", "a", "b" }, { "a", "b" })
    assert(recall[1] == 0 and recall[3] == 0.5 and recall[5] == 1)
    assert(math.abs(rr - 1 / 3) < 1e-12)
    recall, rr = query_metrics({ "x", "y" }, { "a" })
    assert(recall[10] == 0 and rr == 0)
    recall, rr = query_metrics({}, { "a" })
    assert(recall[1] == 0 and rr == 0)

    -- Deduplication happens before truncation: raw entries dominated by
    -- chunks of one document still yield a full distinct depth, and the
    -- kept score is the best chunk score for each source.
    local raw = {}
    for index = 1, 15 do
        raw[index] = {
            document = { id = "a#" .. index, source = "a" },
            score = 1 - index / 100
        }
    end
    for index = 1, 12 do
        local id = string.char(98 + index)
        raw[#raw + 1] = {
            document = { id = id, source = id },
            score = 0.5 - index / 100
        }
    end
    local ranked_ids, ranked_scores, distinct = deduplicate(raw,
        function(document) return document.source end)
    assert(distinct == 13)
    assert(#ranked_ids == EVALUATED_DEPTH)
    assert(ranked_ids[1] == "a" and ranked_ids[2] == "c")
    assert(math.abs(ranked_scores[1] - 0.99) < 1e-12)

    -- Wilson intervals against independently computed values at n = 32.
    local low, high = wilson_interval(31, 32)
    assert(math.abs(low - 0.842557) < 1e-6)
    assert(math.abs(high - 0.994462) < 1e-6)
    low, high = wilson_interval(32, 32)
    assert(math.abs(low - 0.892821) < 1e-6 and high == 1)
    low, high = wilson_interval(0, 32)
    assert(low == 0 and math.abs(high - 0.107179) < 1e-6)

    -- The bootstrap interval is deterministic and brackets the mean of
    -- a skewed sample without leaving [0, 1].
    local values = {}
    for index = 1, 31 do
        values[index] = 1
    end
    values[32] = 0.5
    local boot_low, boot_high = bootstrap_mean_interval(values)
    local again_low, again_high = bootstrap_mean_interval(values)
    assert(boot_low == again_low and boot_high == again_high)
    -- Strictly bracketing: a resampling bug that draws every index
    -- once per resample collapses both ends onto the mean, which a
    -- non-strict assertion would pass.
    assert(boot_low < 31.5 / 32 and boot_high > 31.5 / 32)
    assert(boot_low >= 0 and boot_high <= 1)

    -- The prefix wrapper prefixes every input and refuses to embed
    -- before a task prefix is set.
    local seen_inputs = {}
    local inner = {
        supports_worker_transport = true,
        model = "fake",
        embed = function(_, input)
            seen_inputs[#seen_inputs + 1] = input
            return { vector = { 1 }, model = "fake" }
        end,
        embed_many = function(_, inputs)
            for _, input in ipairs(inputs) do
                seen_inputs[#seen_inputs + 1] = input
            end
            return {}
        end
    }
    local provider = prefixing_provider(inner, {
        document_prefix = "search_document: ",
        query_prefix = "search_query: "
    })
    assert(not pcall(function() provider:embed("x") end))
    provider.current_prefix = provider.document_prefix
    provider:embed_many({ "one", "two" })
    provider.current_prefix = provider.query_prefix
    provider:embed("question")
    assert(seen_inputs[1] == "search_document: one")
    assert(seen_inputs[2] == "search_document: two")
    assert(seen_inputs[3] == "search_query: question")

    -- The gate only applies to the recorded protocol.
    local summary = { recall_at_1 = 1, recall_at_3 = 1, mrr = 1 }
    local recorded = {
        model = DEFAULT_MODEL,
        document_prefix = NOMIC_DOCUMENT_PREFIX,
        query_prefix = NOMIC_QUERY_PREFIX
    }
    assert(gate_verdict({ version = 2 }, recorded, summary) == "pass")
    summary.recall_at_3 = 0.5
    assert(gate_verdict({ version = 2 }, recorded, summary) == "fail")
    recorded.model = "other-model:latest"
    assert(gate_verdict({ version = 2 }, recorded, summary)
        == "not_applicable")
    -- The previous corpus version no longer carries the gate: its
    -- numbers belong to the superseded recorded run.
    recorded.model = DEFAULT_MODEL
    summary.recall_at_3 = 1
    assert(gate_verdict({ version = 1 }, recorded, summary)
        == "not_applicable")
    -- The gate belongs to the recorded in-memory protocol; the same
    -- model and prefixes on Qdrant do not inherit it.
    recorded.store = "qdrant"
    assert(gate_verdict({ version = 2 }, recorded, summary)
        == "not_applicable")
    recorded.store = "memory"
    assert(gate_verdict({ version = 2 }, recorded, summary) == "pass")

    -- Default prefixes follow the model card: nomic prefixes both
    -- sides, mxbai prefixes queries only, unknown models neither.
    local document_prefix, query_prefix =
        default_prefixes("nomic-embed-text:latest")
    assert(document_prefix == NOMIC_DOCUMENT_PREFIX
        and query_prefix == NOMIC_QUERY_PREFIX)
    document_prefix, query_prefix =
        default_prefixes("mxbai-embed-large:latest")
    assert(document_prefix == "" and query_prefix == MXBAI_QUERY_PREFIX)
    document_prefix, query_prefix = default_prefixes("other-model:latest")
    assert(document_prefix == "" and query_prefix == "")

    -- Qdrant collection names are run-scoped and configuration-scoped,
    -- with hyphens normalized to the collection name alphabet.
    assert(collection_name("aither_retrieval_eval", "20261225",
        "chunk-280-40")
        == "aither_retrieval_eval_20261225_chunk_280_40")

    print("retrieval evaluation self-test passed")
end

local function parse_args()
    local options = {
        model = DEFAULT_MODEL,
        base_url = "http://127.0.0.1:11434",
        corpus = script_dir .. "/corpus.json",
        output = nil,
        document_prefix = nil,
        query_prefix = nil,
        store = "memory",
        qdrant_url = nil,
        collection_prefix = nil,
        run_id = nil,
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
        elseif flag == "--document-prefix" then
            options.document_prefix = value()
        elseif flag == "--query-prefix" then
            options.query_prefix = value()
        elseif flag == "--corpus" then
            options.corpus = value()
        elseif flag == "--output" then
            options.output = value()
        elseif flag == "--store" then
            options.store = value()
        elseif flag == "--qdrant-url" then
            options.qdrant_url = value()
        elseif flag == "--collection-prefix" then
            options.collection_prefix = value()
        elseif flag == "--run-id" then
            options.run_id = value()
        elseif flag == "--self-test" then
            options.self_test = true
        elseif flag == "--validate-corpus" then
            options.validate_corpus = true
        else
            fail("unknown argument " .. tostring(flag))
        end
        index = index + 1
    end
    if options.store ~= "memory" and options.store ~= "qdrant" then
        fail("--store must be memory or qdrant, got "
            .. tostring(options.store))
    end
    if options.store == "qdrant" then
        options.qdrant_url = (options.qdrant_url
            or "http://127.0.0.1:6333"):gsub("/+$", "")
        options.collection_prefix = options.collection_prefix
            or "aither_retrieval_eval"
        options.run_id = options.run_id or tostring(os.time())
        if not options.collection_prefix:match("^[A-Za-z0-9_-]+$") then
            fail("--collection-prefix must contain only letters, digits,"
                .. " underscores, and hyphens")
        end
        if not options.run_id:match("^[A-Za-z0-9_-]+$") then
            fail("--run-id must contain only letters, digits,"
                .. " underscores, and hyphens")
        end
    elseif options.qdrant_url ~= nil
        or options.collection_prefix ~= nil
        or options.run_id ~= nil then
        -- A Qdrant option without --store qdrant would otherwise be
        -- silently ignored while the run measured the memory store.
        fail("--qdrant-url, --collection-prefix, and --run-id require"
            .. " --store qdrant")
    end
    -- Default prefixes follow the model card (see default_prefixes);
    -- explicit flags override either side, and the report records the
    -- exact strings either way.
    local default_document, default_query =
        default_prefixes(options.model)
    if options.document_prefix == nil then
        options.document_prefix = default_document
    end
    if options.query_prefix == nil then
        options.query_prefix = default_query
    end
    return options
end

-- Provenance the embedding response itself does not carry: the full
-- model digest and the Ollama server version, read from the same server
-- that will embed. A run that cannot read them fails instead of
-- reporting numbers without provenance.
local function model_provenance(options)
    local Ollama = require("aither.providers.ollama.common")
    local ProviderHTTP = require("aither.providers.commons.provider_http")
    local config = Ollama.configure({
        model = options.model,
        base_url = options.base_url
    }, "Ollama embedding provider")
    local tags = ProviderHTTP.request_json(
        config, "GET", "/api/tags", nil, { timeout = 30 },
        "Ollama embedding provider")
    local digest = nil
    local details = nil
    for _, entry in ipairs(tags.models or {}) do
        if entry.name == options.model then
            digest = entry.digest
            details = entry.details
        end
    end
    if type(digest) ~= "string" or digest == "" then
        fail("model " .. options.model
            .. " not found in /api/tags at " .. options.base_url
            .. " (is it pulled?)")
    end
    local version = ProviderHTTP.request_json(
        config, "GET", "/api/version", nil, { timeout = 30 },
        "Ollama embedding provider")
    return {
        digest = digest,
        details = details or JSON.null,
        ollama_version = version.version or JSON.null
    }
end

-- Direct Qdrant HTTP for the three things the VectorStore contract
-- deliberately does not expose: reading the server version for
-- provenance, proving a run-scoped collection does not exist yet, and
-- deleting that collection after the configuration measured it.
local function qdrant_request(options, method, path, soft)
    local HTTP = require("aither.protocols.http")
    local transport = require("aither.transport.native")
    local ok, response = pcall(HTTP.request, transport,
        options.qdrant_url .. path, method,
        { ["Content-Type"] = "application/json" }, "",
        { timeout_ms = 30000, total_timeout_ms = 30000 })
    if not ok then
        if soft then
            return nil, tostring(response)
        end
        fail("Qdrant " .. method .. " " .. path .. " failed: "
            .. tostring(response) .. " (is Qdrant running at "
            .. options.qdrant_url .. "?)")
    end
    return response
end

-- Best-effort collection cleanup for success and failure paths alike:
-- returns "deleted" or a failure label the caller records or warns
-- about, never raises, so cleanup cannot mask the measured result or
-- the original configuration error.
local function delete_qdrant_collection(options, collection)
    local deleted, transport_error = qdrant_request(options, "DELETE",
        "/collections/" .. collection, true)
    if deleted == nil then
        return "failed_transport: " .. tostring(transport_error)
    end
    if deleted.status >= 200 and deleted.status < 300 then
        return "deleted"
    end
    return "failed_http_" .. deleted.status
end

local function qdrant_provenance(options)
    local response = qdrant_request(options, "GET", "/")
    if response.status < 200 or response.status >= 300 then
        fail("Qdrant GET / returned HTTP " .. response.status
            .. " at " .. options.qdrant_url)
    end
    local decoded_ok, decoded = pcall(JSON.decode, response.body)
    if not decoded_ok or type(decoded) ~= "table"
        or type(decoded.version) ~= "string"
        or decoded.version == "" then
        fail("Qdrant server version cannot be read from "
            .. options.qdrant_url .. "/; refusing to report numbers"
            .. " without store provenance")
    end
    return {
        kind = "qdrant",
        base_url = options.qdrant_url,
        server_version = decoded.version,
        distance = "Cosine",
        exact_search = true,
        collection_prefix = options.collection_prefix,
        run_id = options.run_id
    }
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

    local inner = OllamaEmbeddings.new({
        model = options.model,
        base_url = options.base_url
    })
    local provider = prefixing_provider(inner, options)

    -- Probe the embedding space through the same provider so the report
    -- logs the dimensions the model actually returned. The probe runs
    -- before indexing because a fixed-dimension store (Qdrant) needs
    -- the dimension count at construction; the probe text is never
    -- indexed or queried, so its timing cannot affect any ranking.
    provider.current_prefix = provider.query_prefix
    local probe = provider:embed("dimension probe", { timeout = 120 })

    local store
    local collection = nil
    if options.store == "qdrant" then
        local QdrantVectorStore =
            require("aither.providers.qdrant.vector_store")
        collection = collection_name(options.collection_prefix,
            options.run_id, configuration.name)
        local existing = qdrant_request(options, "GET",
            "/collections/" .. collection)
        if existing.status ~= 404 then
            fail("Qdrant collection " .. collection .. " already exists"
                .. " (HTTP " .. existing.status .. "); refusing to"
                .. " measure into a collection this run did not create"
                .. " empty, pick another --run-id")
        end
        store = QdrantVectorStore.new({
            base_url = options.qdrant_url,
            collection = collection,
            dimensions = #probe.vector,
            exact_search = true
        })
    else
        store = MemoryVectorStore.new({ similarity = "cosine" })
    end
    local runtime = Aither.new({
        timeout = 120,
        total_timeout = 300,
        embedding_provider = provider,
        vector_store = store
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
    provider.current_prefix = provider.document_prefix
    local indexed = runtime:index_documents(documents, index_options)
    provider.current_prefix = provider.query_prefix

    local totals = { mrr = 0 }
    local hits = {}
    for _, k in ipairs(RECALL_KS) do
        totals[k] = 0
        hits[k] = 0
    end
    local reciprocal_ranks = {}
    local per_query = {}
    for _, query in ipairs(corpus.queries) do
        -- Retrieve every indexed entry, deduplicate by source, then
        -- truncate to the evaluated depth. Requesting a raw top-k here
        -- would make the distinct depth depend on how many chunks of
        -- one document fill the raw list, which is exactly what made
        -- series 1 chunked recall@10 incomparable.
        local results = runtime:retrieve(query.text, {
            limit = indexed
        })
        -- error(), not fail(): main catches configuration errors,
        -- deletes the run-scoped Qdrant collection, and only then
        -- exits, so a failed configuration leaves no litter.
        if #results ~= indexed then
            error("configuration " .. configuration.name .. " query "
                .. query.id .. " returned " .. #results
                .. " raw results for " .. indexed .. " indexed entries", 0)
        end
        local ranked_ids, ranked_scores, distinct =
            deduplicate(results, source_id)
        if distinct ~= #corpus.documents then
            error("configuration " .. configuration.name .. " query "
                .. query.id .. " deduplicated to " .. distinct
                .. " sources for " .. #corpus.documents .. " documents", 0)
        end
        local raw_ids = {}
        for _, result in ipairs(results) do
            raw_ids[#raw_ids + 1] = result.document.id
        end
        local recall, reciprocal_rank =
            query_metrics(ranked_ids, query.expected)
        for _, k in ipairs(RECALL_KS) do
            totals[k] = totals[k] + recall[k]
            if recall[k] > 0 then
                hits[k] = hits[k] + 1
            end
        end
        totals.mrr = totals.mrr + reciprocal_rank
        reciprocal_ranks[#reciprocal_ranks + 1] = reciprocal_rank
        local recall_by_k = {}
        for _, k in ipairs(RECALL_KS) do
            recall_by_k["recall_at_" .. k] = recall[k]
        end
        per_query[#per_query + 1] = {
            query_id = query.id,
            expected = query.expected,
            ranked_source_ids = ranked_ids,
            ranked_source_scores = ranked_scores,
            distinct_source_count = distinct,
            raw_result_count = #results,
            -- Margin over the best chunk of a different source document.
            source_top1_margin = ranked_scores[2]
                and (ranked_scores[1] - ranked_scores[2]) or JSON.null,
            -- Margin over the second raw entry, which may be another
            -- chunk of the same source document.
            raw_top1_margin = results[2]
                and (results[1].score - results[2].score) or JSON.null,
            raw_result_ids = raw_ids,
            reciprocal_rank = reciprocal_rank,
            recall = recall_by_k
        }
    end
    runtime:stop()

    -- Delete the run-scoped collection this configuration created. A
    -- cleanup failure does not invalidate the measured ranking, but it
    -- is recorded and warned about instead of leaving silent litter on
    -- the server.
    local collection_cleanup = JSON.null
    if collection ~= nil then
        collection_cleanup =
            delete_qdrant_collection(options, collection)
        if collection_cleanup ~= "deleted" then
            io.stderr:write("warning: Qdrant collection " .. collection
                .. " cleanup " .. collection_cleanup
                .. "; delete it manually\n")
        end
    end

    local query_count = #corpus.queries
    local function margin_summary(field)
        local total, minimum, count = 0, nil, 0
        for _, entry in ipairs(per_query) do
            if type(entry[field]) == "number" then
                total = total + entry[field]
                count = count + 1
                if not minimum or entry[field] < minimum then
                    minimum = entry[field]
                end
            end
        end
        return count > 0 and total / count or JSON.null,
            minimum or JSON.null
    end
    local mean_source_margin, min_source_margin =
        margin_summary("source_top1_margin")
    local mean_raw_margin, min_raw_margin =
        margin_summary("raw_top1_margin")
    local mrr_low, mrr_high = bootstrap_mean_interval(reciprocal_ranks)
    local summary = {
        mrr = totals.mrr / query_count,
        mrr_ci95 = { low = mrr_low, high = mrr_high },
        mean_source_top1_margin = mean_source_margin,
        min_source_top1_margin = min_source_margin,
        mean_raw_top1_margin = mean_raw_margin,
        min_raw_top1_margin = min_raw_margin
    }
    for _, k in ipairs(RECALL_KS) do
        local low, high = wilson_interval(hits[k], query_count)
        summary["recall_at_" .. k] = totals[k] / query_count
        summary["recall_at_" .. k .. "_hits"] = hits[k]
        summary["recall_at_" .. k .. "_ci95"] = { low = low, high = high }
    end
    return {
        name = configuration.name,
        chunking = configuration.chunking or JSON.null,
        indexed_entries = indexed,
        raw_fetch_limit = indexed,
        dimensions = #probe.vector,
        model = probe.model,
        collection = collection or JSON.null,
        collection_cleanup = collection_cleanup,
        summary = summary,
        gate = gate_verdict(corpus, options, summary),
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
        local origins = {}
        for _, document in ipairs(corpus.documents) do
            origins[document.provenance.origin] = true
        end
        local origin_count = 0
        for _ in pairs(origins) do
            origin_count = origin_count + 1
        end
        print(string.format(
            "corpus v%d valid: %d documents (%d to %d chars), %d queries,"
                .. " provenance origin %s across %d item origins",
            corpus.version, #corpus.documents,
            corpus.document_min_chars, corpus.document_max_chars,
            #corpus.queries, corpus.provenance.origin, origin_count))
        return
    end

    local provenance = model_provenance(options)
    local store_provenance
    if options.store == "qdrant" then
        store_provenance = qdrant_provenance(options)
    else
        store_provenance = {
            kind = "memory",
            similarity = "cosine",
            exact_search = true
        }
    end
    local started = os.time()
    local configurations = {}
    for _, configuration in ipairs(CONFIGURATIONS) do
        io.stderr:write("running configuration "
            .. configuration.name .. "\n")
        local ok, result = pcall(
            run_configuration, corpus, options, configuration)
        if not ok then
            if options.store == "qdrant" then
                -- The failed configuration may have created its
                -- collection before failing; remove it so a failed run
                -- leaves no litter behind either.
                local collection = collection_name(
                    options.collection_prefix, options.run_id,
                    configuration.name)
                local cleanup =
                    delete_qdrant_collection(options, collection)
                if cleanup ~= "deleted" then
                    io.stderr:write("warning: Qdrant collection "
                        .. collection .. " cleanup " .. cleanup
                        .. "; delete it manually\n")
                end
            end
            fail("configuration " .. configuration.name
                .. " failed: " .. tostring(result)
                .. " (is Ollama running at " .. options.base_url
                .. " with model " .. options.model .. " pulled"
                .. (options.store == "qdrant"
                    and ", and Qdrant at " .. options.qdrant_url or "")
                .. "?)")
        end
        configurations[#configurations + 1] = result
    end

    local report = {
        protocol_series = PROTOCOL_SERIES,
        corpus_version = corpus.version,
        corpus_path = options.corpus,
        corpus_sha256 = sha256_hex(corpus.raw_bytes),
        corpus_bytes = #corpus.raw_bytes,
        document_count = #corpus.documents,
        document_min_chars = corpus.document_min_chars,
        document_max_chars = corpus.document_max_chars,
        query_count = #corpus.queries,
        corpus_provenance = corpus.provenance,
        model = options.model,
        model_digest = provenance.digest,
        model_details = provenance.details,
        ollama_version = provenance.ollama_version,
        base_url = options.base_url,
        vector_store = options.store == "qdrant"
            and "qdrant (cosine, exact search)" or "memory (cosine)",
        store_provenance = store_provenance,
        document_prefix = options.document_prefix,
        query_prefix = options.query_prefix,
        evaluated_depth_distinct_sources = EVALUATED_DEPTH,
        ranking = "retrieve every indexed entry, deduplicate by source"
            .. " document id keeping the best rank, then truncate to the"
            .. " evaluated depth",
        intervals = "recall@k: Wilson 95% over queries; mrr: percentile"
            .. " bootstrap 95% over per-query reciprocal ranks, seed "
            .. BOOTSTRAP_SEED .. ", " .. BOOTSTRAP_RESAMPLES
            .. " resamples",
        gate = {
            applies_to = "corpus v" .. GATE.corpus_version .. ", model "
                .. GATE.model .. ", nomic task prefixes, memory store",
            recall_at_1_min = GATE.recall_at_1_min,
            recall_at_3_min = GATE.recall_at_3_min,
            mrr_min = GATE.mrr_min,
            scope = "gross-breakage floor for this corpus and protocol"
                .. " only; not a general retrieval quality claim"
        },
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
        "protocol series %d, corpus v%d: %d documents, %d queries, "
            .. "model %s (digest %s), depth %d distinct sources, "
            .. "store %s",
        PROTOCOL_SERIES, corpus.version, #corpus.documents,
        #corpus.queries, options.model, provenance.digest,
        EVALUATED_DEPTH, report.vector_store))
    local gate_failed = false
    for _, configuration in ipairs(configurations) do
        local summary = configuration.summary
        local function margin_text(value)
            if type(value) ~= "number" then
                return "n/a"
            end
            return string.format("%.4f", value)
        end
        print(string.format(
            "%s: indexed=%d dimensions=%d "
                .. "recall@1=%.4f (%d/%d, 95%% CI %.4f-%.4f) "
                .. "recall@3=%.4f (%d/%d, 95%% CI %.4f-%.4f) "
                .. "recall@5=%.4f recall@10=%.4f "
                .. "mrr=%.4f (95%% CI %.4f-%.4f) "
                .. "mean_source_top1_margin=%s "
                .. "min_source_top1_margin=%s "
                .. "mean_raw_top1_margin=%s gate=%s",
            configuration.name, configuration.indexed_entries,
            configuration.dimensions,
            summary.recall_at_1, summary.recall_at_1_hits,
            #corpus.queries,
            summary.recall_at_1_ci95.low, summary.recall_at_1_ci95.high,
            summary.recall_at_3, summary.recall_at_3_hits,
            #corpus.queries,
            summary.recall_at_3_ci95.low, summary.recall_at_3_ci95.high,
            summary.recall_at_5, summary.recall_at_10,
            summary.mrr, summary.mrr_ci95.low, summary.mrr_ci95.high,
            margin_text(summary.mean_source_top1_margin),
            margin_text(summary.min_source_top1_margin),
            margin_text(summary.mean_raw_top1_margin),
            configuration.gate))
        if configuration.gate == "fail" then
            gate_failed = true
        end
    end
    if gate_failed then
        fail("minimum gate failed for the recorded protocol; "
            .. "see the per-configuration summaries above")
    end
end

main()
