# Retrieval contracts

M1 adds a host-supplied VectorStore contract so the Runtime can connect its
existing embedding capability to retrieval without depending on a database.
Lua, Java, and JavaScript expose indexing and retrieval operations through
their Runtime APIs.

## Documents and entries

A document has a non-empty string `id`, non-empty string `text`, and optional
`metadata` table. Metadata keys starting with `aither_` are reserved for the
Runtime (chunk stamps such as `aither_source_id`, the Aitheron memory
namespace) and indexing input that sets one is rejected: chunking would
otherwise silently overwrite the caller's value, and an unchunked document
carrying a spoofed `aither_source_id` would be removed by that source's
reindex cleanup. Stored documents read back from a store keep their reserved
metadata, and metadata filters may still match on it. An indexed entry pairs
one document with its dense numeric embedding vector, the model that generated it, and its dimension count:

```lua
{
    document = {
        id = "doc-1",
        text = "Aither is a pluggable AI runtime.",
        metadata = { source = "intro" }
    },
    vector = { 0.1, 0.2, 0.3 },
    model = "example-model",
    dimensions = 3
}
```

## VectorStore adapter

A custom adapter module follows the existing trusted Lua module convention and
returns a table with `new(options)`. The created store implements:

- `upsert(entries, options)`: insert or replace entries by document ID. Each
  entry has a non-empty model name and a positive `dimensions` value matching
  the dense vector length. A duplicate ID within one input batch is invalid.
  Raise an error or return `false, reason` to report a failed write; otherwise
  the batch is accepted.
- `search(vector, options)`: search by a dense query vector. `options.limit` is
  a positive integer. The Runtime also supplies `options.model` and
  `options.dimensions` to identify the embedding space; providers should use
  them to avoid ranking vectors from a different model or dimensionality.
  Return at most that many `{ document, score }` results in the store's
  relevance order.
- Optional `delete(document_ids, options)`: delete documents by ID and return
  the number actually removed. Missing IDs are ignored in the count, making
  repeated deletion idempotent, but the built-in stores still record a
  tombstone for every requested ID, present or not, so a later source
  migration does not re-add it; an explicit `upsert` (or `index_documents`)
  of the ID clears the tombstone. `Runtime:delete_documents` requires this
  capability;
  older adapters without it remain usable for indexing and search.
  With the durable outbox policy, a queued deletion returns zero until a
  remote deletion count is confirmed; inspect
  `Runtime:persistence_status()` for pending writes.
  `Runtime:delete_documents` deletes each requested ID in every form it was
  indexed: the plain entry under the ID and, when the store implements
  `delete_matching`, every chunk stamped with that ID as `aither_source_id`.
  Its return value counts requested IDs that had something removed, never
  chunks.
- `supports_metadata_filter = true` declares that `search` honors
  `options.filter`, a metadata equality filter (every key must match; values
  are strings, finite numbers, or booleans; keys match `[A-Za-z0-9_-]+`).
  When a caller supplies a filter and the store does not declare support,
  retrieval fails explicitly; a filter is never silently ignored, so tenant
  isolation cannot be lost by accident.
- `supports_min_score = true` declares that `search` honors
  `options.min_score`, an inclusive minimum score in the store's own score
  scale: results scoring below it are excluded, a result scoring exactly
  `min_score` is kept, and the threshold applies before `options.limit` so
  below-threshold entries never consume a result slot. When a caller
  supplies `min_score` and the store does not declare support, retrieval
  fails explicitly before any embedding call; the threshold is never
  silently ignored and never applied by post-filtering in the Runtime,
  because only the store knows its scale and can push the condition into
  its own search. A store that declares support but still returns a result
  below `min_score` violates the contract and retrieval fails naming both
  scores.
- Optional `delete_matching(filter, options)`: delete documents whose metadata
  matches the equality filter, honoring `options.exclude_ids` (a set of IDs
  to keep), and return the number removed. The built-in stores record a
  tombstone for every document removed this way. Chunked indexing requires
  this capability so stale chunks are removed when a document is reindexed. The
  durable outbox wrapper queues `delete_matching` like `delete`, preserving
  its order behind queued upserts, and returns zero while queued.
- Optional `scan_entries(options)`: page through every stored entry without
  its vector, for embedding migration. `options.limit` bounds the page and
  `options.cursor` is the opaque `next_cursor` from the previous page. Return
  `{ entries = { { document, model, dimensions }, ... },
  tombstoned_ids = { ... }, next_cursor = ... }`, with `next_cursor` absent
  on the last page. `tombstoned_ids` lists IDs deleted from the store and
  not present as entries; entries plus tombstoned IDs stay within the page
  limit and share the cursor, and a custom store without tombstones omits
  the field. Pages must not repeat document IDs across entries and
  tombstones and the cursor must always make progress. Scanning is a read:
  the built-in PostgreSQL and Qdrant stores fail explicitly when the table or
  collection does not exist instead of creating it. The one exception is
  the target snapshot of a source migration, which passes
  `allow_missing = true` so a fresh target table or collection scans as
  empty, still without being created; the first upsert creates it.
- Every operation receives the configured `timeout` and `total_timeout`
  in its options, plus the reserved cancellation keys described under
  Cancellation below. An adapter that can run its requests on the
  worker transport (the standalone service and scheduled executions)
  declares `supports_worker_transport = true` and receives that
  transport as `options._aither_transport`; the built-in Qdrant store
  does, while PostgreSQL cannot, because its wire protocol needs
  several request rounds on one channel.
- Optional `prune_tombstones(options)`: remove tombstones older than the
  retention window and return `{ pruned, backfilled }`. The built-in stores
  record a deletion time on every tombstone, keep them for
  `tombstone_retention_seconds` (default 30 days, configurable per store),
  and prune expired ones automatically on writes, throttled to once an hour
  per store instance. `options.retention_seconds` overrides the window for
  one call (zero prunes every timestamped tombstone) and
  `options.now_epoch_seconds` pins the clock. A tombstone recorded before
  timestamps existed has no deletion time; pruning backfills it with the
  current time and counts it in `backfilled` instead of dropping it, so
  upgrading never reopens a resurrection. `Runtime:prune_tombstones` is the
  explicit operator path and fails explicitly on a store without it.
- Optional `dimensions`: the fixed vector dimension the backend enforces
  (PostgreSQL table, Qdrant collection), when it enforces one. Stores that
  accept any dimensions, like the in-memory store, leave it absent.

`score` is a finite, adapter-defined number; its scale and direction are not
portable across stores. Consumers rely on the returned ordering, not on
cross-provider score comparisons. Built-in adapters return higher-is-better
similarity: in-memory uses dot product by default or cosine similarity with
`similarity = "cosine"`; PostgreSQL returns cosine similarity
(`1 - cosine distance`); Qdrant returns the collection's cosine similarity,
from its approximate HNSW index by default or from exact search over every
admitted point with the adapter option `exact_search = true` (see
[persistence.md](persistence.md)).
Adapter and validation failures are raised to the host rather than converted
to empty results.

Lua hosts configure the adapter through `vector_store`:

```lua
local HostBootstrap = require("aither.host.bootstrap")

local runtime = HostBootstrap({
    vector_store = {
        provider = "acme-store",
        module_path = "/path/to/acme_vector_store.lua",
        -- Adapter-specific options follow.
        collection = "documents"
    }
})
```

The Java builder maps a host-supplied adapter to the same `vector_store`
capability:

```java
import io.aither.sdk.embedding.EmbeddingProviderConfig;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.VectorStoreConfig;
import io.aither.sdk.runtime.AitherRuntime;

try (AitherRuntime runtime = AitherRuntime.builder()
    .embeddingProvider(EmbeddingProviderConfig.builder("ollama")
        .model("nomic-embed-text:latest")
        .build())
    .vectorStore(VectorStoreConfig.builder("acme-store")
        .modulePath("/path/to/acme_vector_store.lua")
        .option("collection", "documents")
        .build())
    .build()
    .start()) {
    // Index and retrieve documents.
}
```

`ChatProviderConfig` uses the same builder style. `ChatOptions.builder().option(...)`
configures provider-specific generation settings, while `Document.builder()`
adds metadata without constructing a map.

The built-in in-memory adapter is used by service tests and is the standalone
service's default VectorStore. It is also available to embedded hosts as
`provider = "memory"`. Data is volatile and is lost when the service or Runtime
restarts. Persistent backends remain host-provided.

## Runtime operations

Configure both an embedding provider and a VectorStore, then use
`index_documents` to embed and upsert a dense batch of documents. An empty
document batch is a no-op and returns `0`; otherwise the method returns the
number of indexed documents only after the store accepts the batch.

`retrieve(query, { limit = n })` embeds the non-empty query and calls
`VectorStore:search` with the query vector, result limit, and configured
timeout. It returns validated results in the order supplied by the store.
`limit` must be a positive integer. An optional `filter` table restricts
results by metadata equality, and an optional finite `min_score` keeps only
results scoring at least that much in the store's own scale, as described
above. The built-in stores push the threshold into their search: the
in-memory store skips below-threshold entries before its limit heap,
PostgreSQL adds the inclusive score condition inside the filtered query
before `LIMIT`, and Qdrant sends it as `score_threshold`. Retrieve options
are a closed set (`limit`, `filter`, `min_score`): an unknown option, such
as `hybrid` or a typo, fails explicitly instead of being ignored, before
any embedding call. Missing capabilities, malformed documents or results,
inconsistent embedding dimensions, and adapter failures are reported as
errors; the Runtime does not substitute empty results. One embedding batch
is one embedding space: a provider that answers part of a batch with a
different model or dimension count fails the batch before anything is
written, and a zero embedding vector is rejected at the provider boundary,
matching the built-in stores, which all reject zero vectors on upsert and
search in every similarity mode.

Indexing accepts optional chunking and bounded embedding batches:

```lua
local indexed = runtime:index_documents(documents, {
    chunking = { max_chars = 1000, overlap_chars = 100 },
    embedding_batch_size = 32
})
local matches = runtime:retrieve("query", {
    limit = 5,
    filter = { tenant = "acme" },
    min_score = 0.5
})
```

Chunking is opt-in. Each chunk gets the stable ID `<document id>#chunk-<n>`
(1-based) and inherits the document metadata plus `aither_source_id`,
`aither_chunk_index`, `aither_chunk_count`, and byte offsets
`aither_chunk_start`/`aither_chunk_end`. Boundaries prefer the last whitespace
in the second half of the window and never split a UTF-8 character;
`max_chars` is measured in bytes, and a window smaller than the first
character still emits that whole character, so a chunk can exceed
`max_chars` by the rest of one character but is never a partial character.
The overlap start likewise advances to a character boundary. `index_documents` returns the number of
indexed chunks when chunking is enabled. Reindexing a document replaces its
chunks: after the new chunks are upserted, stale chunks of the same source are
deleted through `delete_matching`, which is why chunked indexing requires that
capability. Embedding and upsert run in batches of at most
`embedding_batch_size` inputs (default 32); if a later batch fails, earlier
batches remain indexed and the error propagates, so a failed call is not
atomic across batches and stale-chunk cleanup does not run.

The JavaScript SDK exposes chunking, metadata filters, and `min_score`
through `indexDocuments(documents, options)` and
`retrieve(query, { limit, filter, min_score })`; its `RetrieveOptions`
type is closed and `limit` is required, so unknown options and a missing
limit fail at compile time in TypeScript and at runtime in JavaScript. The typed Java API exposes the same contract
through `indexDocuments(documents, IndexDocumentsOptions)` with
`ChunkingOptions`, and `retrieve(query, RetrieveOptions)` with a metadata
filter map and an optional inclusive `minScore`; the Java service client
sends the same options to the standalone service or the embedded Runtime.
The standalone HTTP service accepts the same `options` object on
`POST /v1/documents/index` and `filter` plus `min_score` fields on
`POST /v1/retrieve`; unknown fields, invalid options, and unsupported
filters or thresholds fail explicitly on every surface.

```lua
local indexed = runtime:index_documents({
    { id = "doc-1", text = "Aither is a pluggable AI runtime." },
    { id = "doc-2", text = "Retrieval connects embeddings to documents." }
})

local matches = runtime:retrieve("How does retrieval work?", { limit = 3 })
```

The Java API uses immutable `Document`, `VectorSearchResult`, and
`RetrieveOptions` values. `indexDocuments(documents)` returns
the number accepted by the store, and
`indexDocuments(documents, options)` returns the number of indexed chunks
when chunking is enabled; `retrieve(query, limit)` and
`retrieve(query, options)` return results in the adapter's ranking order,
the latter optionally restricted by a metadata equality filter and an
inclusive `minScore` threshold. See the
[Java SDK guide](../sdks/aither-java/README.md) for the typed retrieval API and the [persistence examples](../examples/runtime/persistence/)
for runnable PostgreSQL and Qdrant adapter checks.

## Cancellation

Embedding, retrieval, indexing, deletion, and embedding migration calls
carry the same cancellation as chat. JavaScript accepts an
`AbortSignal` on `embed`, `embedMany`, `indexDocuments`,
`deleteDocuments`, `retrieve`, `embeddingIndexStatus`,
`reindexEmbeddings`, and Aitheron `remember`; closing the Runtime
cancels in-flight calls in both SDKs, and the standalone service
cancels when the client disconnects. Synchronous Java calls have no
other cancellation handle, matching synchronous chat. Direct Lua and
C Shim calls have no public handle either; cancellation reaches them
only through a host-registered token.

Cancelling interrupts the in-flight provider or VectorStore socket
where the adapter runs on the native transport (the built-in embedding
providers, Qdrant, and PostgreSQL), interrupts embedding retry
backoff, and is checked between sequential embedding inputs, embedding
batches, scan pages, and VectorStore stages, so a cancelled call never
starts the next stage. A custom embedding provider or VectorStore
receives the reserved `_aither_cancel_token` and
`_aither_is_cancelled` options and may honor them inside its own work;
one that ignores them stops at the next Runtime stage boundary, and a
result produced after cancellation is discarded with the structured
`cancelled` error rather than returned. The same boundary applies to
the total deadline: an embedding result that only arrives after
`total_timeout` is an explicit `timeout` error, not a late success.
Retry backoff on the worker transport observes the execution or
disconnect predicate between sleep slices.
The in-memory store checks at entry, before mutating. With the durable
outbox, a call cancelled before enqueue queues nothing, the
synchronous first delivery attempt runs under the caller's
cancellation, and a write already queued is not retracted by a later
cancel.

Indexing and reindexing are not atomic across batches. When a call is
cancelled, batches already upserted stay indexed, stale-chunk cleanup
and stale-source deletion do not run, and the structured `cancelled`
error declares the confirmed partial state: `indexed_count` and
`total_count` with `cleanup_pending` for `index_documents`,
`reindexed_count` with `delete_stale_pending` for
`reindex_embeddings`, and `deleted_count` for `delete_documents`. A
batch whose write was in flight when cancellation landed is not
counted, because the store may or may not have applied it; rerunning
the call is safe, since upserts replace by document ID and reindexing
skips entries already on the target model. Aitheron memory retrieval
shares the chat turn cancellation and stops the turn instead of
degrading to a memory-less reply.

## Changing the embedding model

Search filters by the query embedding's model and dimensions, so changing
the embedding model orphans every entry indexed with the old model: the
entries stay in the store but never match again, and retrieval quietly
returns less. Run `embedding_index_status` after a model change to see the
damage, and `reindex_embeddings` to repair it from the document text and
metadata the store already keeps. Both require a store with `scan_entries`
(the built-in memory, PostgreSQL, and Qdrant stores implement it); a store
without it fails explicitly instead of reporting an empty index.

```lua
local status = runtime:embedding_index_status()
-- status = { model, dimensions, total, matching, stale, tombstones,
--            stale_models = { { model, dimensions, count }, ... },
--            store_dimensions, target_accepts_dimensions }

local result = runtime:reindex_embeddings({ batch_size = 64 })
-- result = { model, dimensions, scanned, reindexed,
--            skipped_matching, skipped_tombstoned, deleted_stale }
```

The current model and dimensions come from one probe embedding. Passing
both `model` and `dimensions` asserts the expected pair; the Runtime still
probes the provider and fails before scanning or writing when the provider
returns a different model or dimensions, so a stale assertion cannot
classify entries against a model the provider no longer returns. Before
writing, a reindex preflights the whole source: stored entries, JSON
metadata, cursor progress, and, for source migration, target conflicts all
fail before the first batch lands. In-place reindexing replaces each stale
entry under the same document ID and skips entries already on the current
model, so rerunning after a failure resumes instead of restarting; a
failure mid-run leaves earlier batches migrated and searchable, and the
error declares that state with the confirmed counts instead of implying
nothing changed. If the embedding provider answers a batch with a
different model or dimensions than the probe (for example a fallback
provider), that batch is not written and the call fails naming both
models.

A dimension change cannot be reindexed into a fixed-dimension store: a
PostgreSQL table or Qdrant collection holds one vector size. Configure the
Runtime with a new store at the new dimensions (a new `table_name` or
`collection`) and pass the old store as `source`; every source entry is
embedded with the current model and upserted into the configured store:

```lua
local result = runtime:reindex_embeddings({
    source = {
        provider = "postgres",
        host = "127.0.0.1", port = 5432,
        database = "aither", user = "aither",
        password = os.getenv("AITHER_PG_PASSWORD"),
        table_name = "vector_documents_768",
        dimensions = 768
    },
    delete_stale = true
})
```

`source` is a VectorStore configuration (the shape Java and JavaScript can
pass) or, in Lua, a store instance. It is instantiated for the call and
closed afterwards. An outbox source configuration is rejected, migration
refuses to run while either store has pending outbox writes, and a write
an outbox instance only queues during the migration is declared as
`persistence_pending`, never counted as migrated or deleted, because a
queued write landing after the migration could overwrite a migrated
entry. Source migration also snapshots the target first, which requires
`scan_entries` there: a document ID already in the target with different
text or metadata aborts the migration before any write instead of being
overwritten by the older source copy, and an identical entry already on
the current model is skipped. An ID deleted only from the target while the
source still holds it carries a tombstone in the target (the built-in
memory, PostgreSQL, and Qdrant stores record one on `delete` and
`delete_matching`), so a rerun skips the source copy and counts it in
`skipped_tombstoned` instead of resurrecting it; explicitly indexing the ID
again clears the tombstone. Tombstones only exist for deletes made through
the store: an ID deleted before tombstones existed, deleted by direct
table or collection manipulation, or deleted from a custom target store
that reports no tombstones still looks never migrated and a rerun re-adds
it. Backfill those IDs by deleting them through the store once
(`delete_documents` records a tombstone even for an ID that is not
present), and `embedding_index_status` reports the recorded count in
`tombstones`. `delete_stale` leaves a tombstoned source copy alone, so
retiring it for good stays an explicit delete from the source. Tombstones
are never search results; PostgreSQL keeps them in a sibling
`<table_name>_tombstones` table with `deleted_at`, Qdrant as a tombstone
point under the same point ID carrying its deletion time, and memory as a
timestamped set. Each store prunes tombstones older than its
`tombstone_retention_seconds` window (default 30 days) automatically on
writes, and `prune_tombstones` (Lua, Java `pruneTombstones`, JavaScript
`pruneTombstones`, HTTP `POST /v1/documents/prune-tombstones`) runs the
same prune on demand. Inside the window a rerun still skips the ID; after
it the tombstone is gone by design and a rerun migrates the source copy
again, so size the window past your migration rerun horizon.
With `delete_stale = true`, migrated entries that are still on the old model in
the source are deleted only after every batch succeeds; entries already on
the current model in the source are left alone, and if source and target
turn out to be the same physical table or collection, the migrated entries
are recognized as current and not deleted. Dropping the old table or
collection afterwards remains an operator decision.

Quiesce writers while migrating. Entries written concurrently with the old
model can be missed by the scan, and entries written with the new model
under an ID the migration also processes can be overwritten by the older
stored text. A status check after the migration shows whether anything is
still stale.

Java exposes `embeddingIndexStatus` and `reindexEmbeddings` with typed
`EmbeddingIndexStatus`, `ReindexEmbeddingsResult`, and
`EmbeddingMigrationOptions` values, on both the embedded Runtime and the
`AitherClient` service client; JavaScript exposes `embeddingIndexStatus`
and `reindexEmbeddings` with the same field names as the Lua results. The
standalone HTTP service offers in-place status and reindex only, with
`batch_size` capped at the service batch limit; a source configuration
carries credentials and module paths, so source migration stays an
embedded Runtime operation, and the service client rejects `source` and
`deleteStale` on the service transport.

## Retrieval quality evaluation

`benchmarks/retrieval/` holds a minimum quality check: a versioned corpus
of 120 documents and 96 queries with one expected document each and
per-item provenance, indexed and queried through the Runtime with a real
Ollama embedding model, reporting recall@k and MRR for unchunked and two
chunking configurations under an identical protocol (series 2:
deduplication by source document before truncating to the evaluated
depth, model task prefixes, Wilson and bootstrap intervals at n = 96,
model digest, corpus hash, and store provenance in the report, and a
declared minimum gate for the recorded protocol). Recorded runs cover
two embedding models (nomic-embed-text and mxbai-embed-large) and two
stores (in-memory and Qdrant with exact search), changed one variable
at a time; the intervals overlap between models, so the corpus does not
separate them. The recorded runs and their limits are in
[benchmarks/retrieval/README.md](../benchmarks/retrieval/README.md). It
catches gross retrieval breakage; it is not evidence of general RAG
quality, and the harness produces no numbers without a real embedding
model.

## Beyond dense retrieval: the host extension point

Hybrid search, sparse vectors, reranking, and query expansion are
deliberately outside the 1.0 retrieval contract. The contract stays one
dense embedding space per search, with `limit`, metadata `filter`, and
`min_score` as the only retrieve options, and unknown options fail
explicitly so a caller cannot mistake plain dense results for a hybrid or
reranked ranking. The decision and its revisit criteria are recorded in
issue #323, which also lists the criteria for revisiting it after 1.0.

Hosts that need those techniques today have two extension points, and
neither requires forking the Runtime:

- A host-supplied VectorStore adapter. The adapter owns its backend, so it
  can run hybrid or sparse search internally behind the existing
  `search(vector, options)` contract, declaring `supports_metadata_filter`
  and `supports_min_score` only when it honors them in its own score scale.
  The Runtime still embeds the query, validates results, and enforces the
  declared contract; the ranking strategy stays inside the adapter, where
  the backend's native hybrid support already lives.
- Host-side composition around `retrieve`. Query expansion (rewriting or
  multiplying the query before embedding), merging several `retrieve`
  calls, and reranking the returned documents with a host model or service
  all compose in host code, in any SDK language, without new Runtime
  options. A Lua extension can package the same composition as a declared
  capability for hosts that want it inside the Runtime.

What the Runtime will not do before a post-1.0 contract decision is grow
half-specified options (`hybrid`, `sparse`, `rerank`, `expand`) whose
semantics differ per backend: score fusion, sparse vocabularies, and
reranker identity are not portable across stores, and silently degrading
them to dense search would return plausible but wrong rankings.
