# Retrieval contracts

M1 adds a host-supplied VectorStore contract so the Runtime can connect its
existing embedding capability to retrieval without depending on a database.
Lua, Java, and JavaScript expose indexing and retrieval operations through
their Runtime APIs.

## Documents and entries

A document has a non-empty string `id`, non-empty string `text`, and optional
`metadata` table. An indexed entry pairs one document with its dense numeric
embedding vector, the model that generated it, and its dimension count:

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
  the number actually removed. Missing IDs are ignored, making repeated
  deletion idempotent. `Runtime:delete_documents` requires this capability;
  older adapters without it remain usable for indexing and search.
  With the durable outbox policy, a queued deletion returns zero until a
  remote deletion count is confirmed; inspect
  `Runtime:persistence_status()` for pending writes.
- `supports_metadata_filter = true` declares that `search` honors
  `options.filter`, a metadata equality filter (every key must match; values
  are strings, finite numbers, or booleans; keys match `[A-Za-z0-9_-]+`).
  When a caller supplies a filter and the store does not declare support,
  retrieval fails explicitly; a filter is never silently ignored, so tenant
  isolation cannot be lost by accident.
- Optional `delete_matching(filter, options)`: delete documents whose metadata
  matches the equality filter, honoring `options.exclude_ids` (a set of IDs
  to keep), and return the number removed. Chunked indexing requires this
  capability so stale chunks are removed when a document is reindexed.

`score` is a finite, adapter-defined number; its scale and direction are not
portable across stores. Consumers rely on the returned ordering, not on
cross-provider score comparisons. Built-in adapters return higher-is-better
similarity: in-memory uses dot product by default or cosine similarity with
`similarity = "cosine"`; PostgreSQL returns cosine similarity
(`1 - cosine distance`); Qdrant returns the collection's cosine similarity.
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
results by metadata equality, as described above. Missing capabilities,
malformed documents or results, inconsistent embedding dimensions, and
adapter failures are reported as errors; the Runtime does not substitute
empty results.

Indexing accepts optional chunking and bounded embedding batches:

```lua
local indexed = runtime:index_documents(documents, {
    chunking = { max_chars = 1000, overlap_chars = 100 },
    embedding_batch_size = 32
})
local matches = runtime:retrieve("query", {
    limit = 5,
    filter = { tenant = "acme" }
})
```

Chunking is opt-in. Each chunk gets the stable ID `<document id>#chunk-<n>`
(1-based) and inherits the document metadata plus `aither_source_id`,
`aither_chunk_index`, `aither_chunk_count`, and byte offsets
`aither_chunk_start`/`aither_chunk_end`. Boundaries prefer the last whitespace
in the second half of the window and never split a UTF-8 continuation byte;
`max_chars` is measured in bytes. `index_documents` returns the number of
indexed chunks when chunking is enabled. Reindexing a document replaces its
chunks: after the new chunks are upserted, stale chunks of the same source are
deleted through `delete_matching`, which is why chunked indexing requires that
capability. Embedding and upsert run in batches of at most
`embedding_batch_size` inputs (default 32); if a later batch fails, earlier
batches remain indexed and the error propagates, so a failed call is not
atomic across batches and stale-chunk cleanup does not run.

The JavaScript SDK exposes chunking and metadata filters through
`indexDocuments(documents, options)` and `retrieve(query, { limit, filter })`.
The standalone HTTP service accepts the same `options` object on
`POST /v1/documents/index` and a `filter` object on `POST /v1/retrieve`;
invalid options and unsupported filters fail explicitly. The typed Java API
does not expose chunking or metadata filters yet and keeps the previous
unchunked, unfiltered behavior.

```lua
local indexed = runtime:index_documents({
    { id = "doc-1", text = "Aither is a pluggable AI runtime." },
    { id = "doc-2", text = "Retrieval connects embeddings to documents." }
})

local matches = runtime:retrieve("How does retrieval work?", { limit = 3 })
```

The Java API uses immutable `Document` and
`VectorSearchResult` values. `indexDocuments(documents)` returns
the number accepted by the store; `retrieve(query, limit)` returns results in
the adapter's ranking order. See the [Java SDK guide](../sdks/aither-java/README.md)
for the typed retrieval API and the [persistence examples](../examples/runtime/persistence/)
for runnable PostgreSQL and Qdrant adapter checks.

## Retrieval quality evaluation

`benchmarks/retrieval/` holds a minimum quality check: a versioned corpus
of 40 documents and 32 queries with one expected document each, indexed and
queried through the Runtime with a real Ollama embedding model, reporting
recall@k and MRR for unchunked and two chunking configurations under an
identical protocol. The recorded run and its limits are in
[benchmarks/retrieval/README.md](../benchmarks/retrieval/README.md). The
corpus is small enough to saturate, so it catches gross retrieval breakage;
it is not evidence of general RAG quality, and the harness produces no
numbers without a real embedding model.
