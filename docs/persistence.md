# Persistence contracts

Aither keeps Aitheron conversation sessions separate from RAG vector
documents. Configure each capability independently: `session_store` stores
conversation history, while `vector_store` stores documents and embeddings.
Choosing one does not select or enable the other.

> The first-party PostgreSQL and Qdrant stores work from a clean Java or
> JavaScript SDK install with no external Lua packages: PostgreSQL speaks
> its wire protocol itself in Lua over the bundled native transport, and
> Qdrant point IDs are UUIDv5 values derived in Lua. See
> [First-party SQL decision](#first-party-sql-decision) for the client
> route and its rationale.

## Aitheron sessions

The host supplies a stable `session_id` when creating an Aitheron backed by a
SessionStore. The Runtime's integer Aitheron ID is only a resident-object
handle; destroying that object does not delete its stored session.

```lua
local runtime = HostBootstrap({
    aitherons_enabled = true,
    session_store = { provider = "memory" },
    vector_store = { provider = "memory" }
})

runtime:start()
local aitheron_id = runtime:create_aitheron({
    name = "assistant",
    session_id = "conversation-123"
})

runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "Remember this conversation."
})

runtime:destroy_aitheron(aitheron_id)
runtime:delete_aitheron_session("conversation-123")
runtime:stop()
```

`max_aitheron_history_turns` bounds retained complete user/assistant turns.
Successful non-streaming chats append a turn. A streamed turn is appended only
after its completion event; failed or cancelled streams do not update history.
`clear_aitheron_history(id)` removes turns but keeps the session addressable.
`delete_aitheron_session(session_id)` deletes the session and rejects deletion
while an Aitheron using it is active.

The built-in `memory` SessionStore is volatile and scoped to one Runtime
instance. It can be selected independently of the VectorStore. If a
SessionStore is configured, `create_aitheron` requires a non-empty
host-provided `session_id`; there is no fallback to transient history when
that store reports a failure.

## Adapter contract

A provider module returns a table with `new(options)`, which creates a store
implementing:

- `load(session_id, options)`: return chronological, complete user/assistant
  message pairs, or raise an error. The Runtime passes the configured turn
  limit and timeouts in `options`.
- `append_turn(session_id, user_message, assistant_message, options)`: append
  one complete turn atomically. Return `false, reason` if the write failed;
  otherwise return normally. When `options.idempotency_key` is provided,
  repeated writes with that key must not append the same turn again.
- `clear(session_id, options)`: remove all turns while retaining the session
  and idempotency keys, so a replayed append cannot resurrect a cleared turn.
- `delete(session_id, options)`: remove the session and its turns.
- Optional `close()`: release adapter resources when the Runtime stops.

The Runtime validates loaded history and surfaces adapter failures. Session
store calls are synchronous, including the append performed when a chat stream
completes. `timeout` and `total_timeout` are in seconds; adapters must enforce
both and must not silently retry. This contract has no asynchronous store
methods and no cancellation token. Cancelling a stream before completion
prevents the append; once the synchronous append begins, Runtime cancellation
cannot interrupt it, and a cancellation that lands during the append is
reported with the structured `cancelled` error declaring
`history_committed` instead of returning the turn as a success. Adapter
failures are surfaced, with no local fallback.

## Write policy and durable outbox

SessionStore and VectorStore write policies are configured independently.
`fail_fast` is the default and preserves direct adapter behavior. To acknowledge
writes locally and retry delivery to a remote provider, configure
`write_policy = "outbox"` on that store:

```lua
session_store = {
    provider = "custom",
    module_path = "/path/to/remote_session_store.lua",
    write_policy = "outbox",
    outbox = {
        path = "/var/lib/my-app/session-outbox.json",
        max_bytes = 16 * 1024 * 1024,
        retry_base_delay = 1,
        retry_max_delay = 60,
        max_batch = 16
    }
}

vector_store = {
    provider = "custom",
    module_path = "/path/to/remote_vector_store.lua",
    write_policy = "outbox",
    outbox = {
        path = "/var/lib/my-app/vector-outbox.json"
    }
}
```

Each configured path is a state file in an existing writable directory; the
outbox does not create parent directories. The Runtime takes an exclusive OS
lock for each file, so a second process cannot open the same outbox. The
serialized state is atomically replaced and bounded by `max_bytes` (16 MiB by
default; maximum 1 GiB). A full or unwritable outbox returns an error before
acknowledging a new write. On POSIX, the state file is created with owner-only
permissions; on Windows it inherits the directory ACL. The state contains
session messages or vector entries, so hosts must choose a protected location
and apply their data-retention policy.

In outbox mode, each mutation is persisted locally before it is acknowledged;
the remote write is then attempted immediately. Failed deliveries remain
pending and use exponential backoff capped by `retry_max_delay`. Session
appends carry a stable persisted idempotency key; vector upserts, deletes,
and `delete_matching` operations are replayed in order. `Runtime:start()`
attempts to recover due work after a restart. Hosts should call `Runtime:retry_persistence()` periodically to keep
retrying while idle; the core does not create a background thread. Retry
results and pending/failure state are available through
`Runtime:retry_persistence()` and `Runtime:persistence_status()`. Both return
a table keyed by capability (`vector_store`, `session_store`). A status entry
carries `pending`, `failed`, `bytes`, and the optional
`oldest_pending_sequence`, `last_error`, and `max_bytes`. A retry entry
carries `attempted`, `delivered`, `remaining`, and the optional `last_error`;
optional fields are absent when they have no value. The Java and JavaScript
SDKs expose the same fields as typed `PersistenceStatus` and
`PersistenceRetryResult` values.

The outbox is not a local read fallback. Session loads still go to the
configured remote store and fail while that session has undelivered writes.
Vector searches always go to the remote VectorStore; pending vectors are never
searched locally. A queued vector deletion or `delete_matching` returns zero
until a remote deletion count is confirmed, so chunked indexing and deleting
a chunked source keep working through the outbox, in queue order.
`index_documents` counts documents accepted by the configured store, which in outbox mode means durably accepted locally,
not necessarily delivered remotely yet. `clear` and `delete` session mutations
are also queued and delivered in order.

Host configuration can load a trusted custom provider module using the same
`module_path` mechanism as other providers:

```lua
session_store = {
    provider = "acme-sessions",
    module_path = "/path/to/acme_session_store.lua",
    table_name = "aitheron_sessions"
}
```

`module_path` is removed before the remaining adapter options are passed to
`new`. Provider modules are executable trusted Lua code. They can be shipped
alongside an application's extensions and configured explicitly; the generic
Extension loader does not automatically register storage providers.

## Vector documents

The VectorStore contract is documented in [retrieval.md](retrieval.md). Its
entries include the source document, dense vector, embedding model, and vector
dimensionality. Vector search remains the responsibility of the configured
VectorStore; the SessionStore does not participate in retrieval.

## First-party vector service

Qdrant is the first-party remote VectorStore. Configure one collection per
embedding dimension; a missing collection is created with cosine distance,
while an existing collection with a different vector configuration is
rejected. The adapter stores document text, metadata, model, and dimensions in
the payload. It maps arbitrary Aither document IDs to stable UUIDv5 point IDs,
derived in Lua with no optional dependency.

```lua
vector_store = {
    provider = "qdrant",
    base_url = os.getenv("AITHER_QDRANT_URL") or "http://127.0.0.1:6333",
    api_key = os.getenv("AITHER_QDRANT_API_KEY"),
    collection = "knowledge",
    dimensions = 768
}
```

An API key is sent using Qdrant's `api-key` header and requires HTTPS except
for loopback URLs. Keep credentials in host-managed secrets. The reproducible
Qdrant 1.20.3 integration setup is in
[examples/runtime/persistence/qdrant](../examples/runtime/persistence/qdrant/README.md).

Search uses Qdrant's approximate HNSW index by default. Setting
`exact_search = true` in the adapter options sends Qdrant's
`params.exact`, so every search scores all points the filter admits
instead of traversing the index. Exact search costs a full scan per
query; it fits small collections and measurements that need a
reproducible ranking rather than an ANN approximation. The default
keeps existing configurations on approximate search unchanged.

## First-party SQL decision

PostgreSQL with pgvector 0.8.7 is the first-party SQL target for M3, tested
with PostgreSQL 17.12. It supports both session records and vector documents
in one transactional database, with exact search, HNSW/IVFFlat approximate
indexes, vector distance operators, and SQL filtering. It can be run locally
or hosted remotely; it is a server database, not an embedded/offline
replacement for the volatile memory mode.

SQLite with sqlite-vec is deferred as a first-party adapter: it is attractive
for embedded local persistence, but sqlite-vec 0.1.9 is still pre-v1 and would
add a second native database-extension packaging surface. A local Windows
SQLite 3.53.4 / sqlite-vec 0.1.9 KNN check succeeded; custom SQLite providers
remain possible through `module_path`. The reproducible PostgreSQL schema,
retention, vector-ranking, and delete PoC is in
[examples/runtime/persistence/postgres](../examples/runtime/persistence/postgres/README.md).

This decision selects an engine, not a generic SQL compatibility layer. The
PostgreSQL providers use a first-party wire protocol client written in Lua
on top of the native transport. The route decision is to own this client
instead of embedding pgmoon, LuaSocket, and LuaSec: embedding them would
add a second TLS and socket stack next to the native transport and a
native Lua dependency to build and ship per platform, while the protocol
surface the stores need (startup, authentication, simple and extended
queries, transactions) is small and fully testable against a fake server.
TCP and TLS therefore go through the same native transport as provider
traffic. When `ssl = true`, the client sends an SSLRequest, requires the
server to accept TLS, and upgrades the channel with certificate-chain and
server-hostname verification enabled by default; `ssl_verify = false` is
an explicit opt-out for controlled environments, and `ssl_ca_file` adds a
custom CA bundle. TLS is opt-in: `ssl` defaults to `false`, so plaintext
setups keep working, but the authentication policy guards the password.
Cleartext and MD5 password authentication are refused on a plaintext
connection, before any password material is sent, because a server or
anything impersonating one could otherwise collect the password or an
offline-attackable MD5 response; both work over TLS. SASL
SCRAM-SHA-256 works with or without TLS and the SCRAM server signature
is always verified, but without TLS there is no confidentiality for the
session data and no server authentication beyond that signature. When
TLS is active and the server offers `SCRAM-SHA-256-PLUS`, the client
prefers it with RFC 5929 `tls-server-end-point` channel binding from
the peer certificate; when the server offers only `SCRAM-SHA-256` over
TLS, it falls back to plain SCRAM without channel binding. There is no
plaintext password escape hatch: a server that only offers cleartext or
MD5 requires `ssl = true`. No Lua packages need to be installed for either
store.

Configure the two stores independently:

```lua
local password = assert(os.getenv("AITHER_PG_PASSWORD"))
local host = os.getenv("AITHER_PG_HOST") or "127.0.0.1"

local runtime = HostBootstrap({
    session_store = {
        provider = "postgres",
        host = host,
        port = 5432,
        database = "aither",
        user = "aither",
        password = password,
        schema = "aither",
        ssl = false
    },
    vector_store = {
        provider = "postgres",
        host = host,
        port = 5432,
        database = "aither",
        user = "aither",
        password = password,
        schema = "aither",
        table_name = "vector_documents_768",
        dimensions = 768,
        ssl = false
    }
})
```

The vector provider requires a collection dimension from 1 through 2000, the
pgvector HNSW limit for the indexed `vector` type. Use a distinct table for
each dimension. Changing the embedding model orphans entries indexed with
the old model because search filters by model and dimensions; see
[Changing the embedding model](retrieval.md#changing-the-embedding-model)
for `embedding_index_status`, in-place reindexing at the same dimensions,
and source-to-target migration into a new table or collection when the
dimensions change. The in-memory store has no fixed dimensions and accepts
entries from different embedding spaces, so it can always reindex in place. Search filters by the query embedding's model and dimensions,
then ranks the complete matching set exactly; this avoids approximate HNSW
filtering returning fewer than the requested number of results. A B-tree index
supports the model/dimension filter, while HNSW is retained for future
unfiltered approximate queries. Both providers create and version their schema
on first use; the database role needs permission to create the schema objects,
and the vector provider also needs permission to install pgvector when it is
not already enabled.

Keep passwords in host-managed secrets such as environment variables, not
source-controlled configuration.

## Test coverage: unit versus live integration

Adapter behavior is covered at two levels:

- **Unit (deterministic fakes):** SQL construction, payload shapes,
  metadata-filter translation, error handling, timeouts, and contract
  validation run in the fast Lua suite
  (`tests/runtime/lua/persistence/`) without any service.
- **Live integration (real services):** CI provisions pinned,
  disposable PostgreSQL/pgvector (`pgvector/pgvector:0.8.7-pg17`) and
  Qdrant (`qdrant/qdrant:v1.20.3`) services and runs
  `tests/integration/lua/live_persistence_integration_test.lua`
  whenever retrieval, persistence providers, or workflows change.
  It exercises vector upsert, ranked search, metadata filtering,
  `min_score` thresholds,
  `delete_matching` reindex cleanup, delete, and the PostgreSQL
  session-store round trip against the real APIs and schemas.

To run the live tests locally, start the documented examples and
point the test at them:

```sh
export AITHER_PG_PASSWORD=choose-a-local-password
docker compose -f examples/runtime/persistence/postgres/compose.yaml up -d --wait
docker compose -f examples/runtime/persistence/qdrant/compose.yaml up -d

AITHER_PG_HOST=127.0.0.1 AITHER_PG_PORT=55439 \
AITHER_PG_DATABASE=aither_poc AITHER_PG_USER=aither \
AITHER_QDRANT_URL=http://127.0.0.1:6334 \
lua tests/integration/lua/live_persistence_integration_test.lua

docker compose -f examples/runtime/persistence/postgres/compose.yaml down
docker compose -f examples/runtime/persistence/qdrant/compose.yaml down
```

Each store is skipped with a clear message when its connection
environment is absent. CI sets `AITHER_REQUIRE_LIVE_INTEGRATION=1`,
which turns a missing service into a failure instead of a skip. The
live tests run with no Lua packages installed for either store.
