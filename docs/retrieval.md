# Retrieval contracts

M1 adds a host-supplied VectorStore contract so the Runtime can connect its
existing embedding capability to retrieval without depending on a database.
Lua and Java expose indexing and retrieval operations through their Runtime
APIs.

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

`score` is a finite, adapter-defined number; its scale and direction are not
portable across stores. Consumers rely on the returned ordering, not on
cross-provider score comparisons. Adapter and validation failures are raised to
the host rather than converted to empty results.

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
adds metadata without constructing a map. Existing map-based overloads remain
available for compatibility and advanced integration.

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
`limit` must be a positive integer. Missing capabilities, malformed documents
or results, inconsistent embedding dimensions, and adapter failures are
reported as errors; the Runtime does not substitute empty results.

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
