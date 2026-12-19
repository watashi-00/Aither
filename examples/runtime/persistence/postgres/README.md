# PostgreSQL + pgvector persistence PoC

This reproducible PoC exercises both persistence domains on one SQL engine:

- session turns are appended atomically, capped to a configured turn count,
  deduplicated by `turn_id`, and deleted independently;
- vector documents are upserted by ID, checked against their model dimension,
  ranked by cosine distance through an HNSW index, and deleted by ID.

The test uses PostgreSQL 17 and pgvector 0.8.7. It binds only to loopback and
uses a disposable container without a persistent volume. Do not reuse the
throwaway password or compose settings for production.

## Run

PowerShell:

```powershell
$env:AITHER_PG_PASSWORD = [guid]::NewGuid().ToString("N")
docker compose -f examples/runtime/persistence/postgres/compose.yaml up -d --wait
docker compose -f examples/runtime/persistence/postgres/compose.yaml logs db
docker compose -f examples/runtime/persistence/postgres/compose.yaml down
Remove-Item Env:AITHER_PG_PASSWORD
```

Bash:

```bash
export AITHER_PG_PASSWORD="$(python -c 'import secrets; print(secrets.token_urlsafe(24))')"
docker compose -f examples/runtime/persistence/postgres/compose.yaml up -d --wait
docker compose -f examples/runtime/persistence/postgres/compose.yaml logs db
docker compose -f examples/runtime/persistence/postgres/compose.yaml down
unset AITHER_PG_PASSWORD
```

The SQL initialization script fails startup if any session-retention,
idempotency, vector-ranking, or deletion assertion fails. It is safe to rerun
by recreating the disposable container.

## Exercise the Lua adapters

The adapters use Aither's own PostgreSQL wire protocol client over the
native transport, so no Lua packages need to be installed. TLS is verified
by default when `ssl = true` (`ssl_verify = false` opts out), and
SCRAM-SHA-256 and MD5 password authentication are supported.

With the disposable database running, set the source and native module paths
and run the adapter integration checks.

PowerShell:

```powershell
$env:LUA_PATH = "$PWD\src\?.lua;$PWD\src\?\init.lua;;"
$env:LUA_CPATH = "$PWD\build\native\lua\?.dll;;"
lua .\examples\runtime\persistence\postgres\adapter_integration.lua
```

Bash:

```bash
export LUA_PATH="./src/?.lua;./src/?/init.lua;;"
export LUA_CPATH="./build/native/lua/?.so;;"
lua examples/runtime/persistence/postgres/adapter_integration.lua
```

The integration script checks that session turns survive a new provider
instance, retries are idempotent even after clear, and vector entries survive
a reconnect and can be searched and deleted.

## Decision

PostgreSQL with pgvector is the first-party SQL target for M3. It can persist
both sessions and vectors in one ACID database, supports exact and approximate
nearest-neighbor search (HNSW and IVFFlat), and has mature filtering,
transaction, backup, and hosted-service workflows. The PoC uses pgvector's
cosine operator and HNSW index. Production schema dimension should be
configured per collection; the sample fixes it at three for a small,
deterministic test.

SQLite with sqlite-vec remains a plausible later local-persistence adapter:
it is embedded, written in C, and supports KNN queries without a database
server. It is not selected as the M3 SQL baseline because sqlite-vec is still
pre-v1, SQLite does not provide a remote database service, and shipping and
testing a second native database extension would expand the cross-platform
runtime dependency surface. The built-in in-memory stores remain the
zero-service volatile mode; Qdrant remains the purpose-built vector service.

The SQL engine decision does not add a generic SQL abstraction. The
adapter remains a concrete Lua provider module; its client is the
first-party wire protocol implementation over the native transport,
chosen over embedding pgmoon, LuaSocket, and LuaSec to avoid a second TLS
and socket stack and a native Lua dependency per platform.

## Evidence

- [pgvector](https://github.com/pgvector/pgvector): v0.8.7 documents exact
  search, HNSW and IVFFlat, cosine/L2/inner-product operators, filtering,
  upsert, and delete.
- [PostgreSQL version policy](https://www.postgresql.org/support/versioning/):
  major versions receive five years of support; target a currently supported
  PostgreSQL release rather than the older minimum accepted by pgvector.
- [sqlite-vec](https://github.com/asg017/sqlite-vec) and its
  [KNN documentation](https://alexgarcia.xyz/sqlite-vec/features/knn.html):
  v0.1.9 is pre-v1, pure C, and supports local `vec0` KNN tables.
