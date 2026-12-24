# Qdrant VectorStore adapter

This example runs a disposable Qdrant instance and exercises Aither's
first-party VectorStore adapter. It binds only to loopback and has no
persistent volume.

## Run

The adapter itself needs no Lua packages. This example's own socket
transport uses LuaSocket, plus LuaSec for HTTPS targets:

```text
luarocks install luasocket
luarocks install luasec
```

PowerShell:

```powershell
docker compose -f examples\runtime\persistence\qdrant\compose.yaml up -d
lua .\examples\runtime\persistence\qdrant\adapter_integration.lua
docker compose -f examples\runtime\persistence\qdrant\compose.yaml down
```

Bash:

```bash
docker compose -f examples/runtime/persistence/qdrant/compose.yaml up -d
lua examples/runtime/persistence/qdrant/adapter_integration.lua
docker compose -f examples/runtime/persistence/qdrant/compose.yaml down
```

The integration script uses a temporary collection and removes it after the
checks. Set `AITHER_QDRANT_URL` and `AITHER_QDRANT_API_KEY` to target a
different service. API keys require HTTPS except for loopback URLs.

## Configuration

```lua
local runtime = HostBootstrap({
    vector_store = {
        provider = "qdrant",
        base_url = os.getenv("AITHER_QDRANT_URL") or "http://127.0.0.1:6333",
        api_key = os.getenv("AITHER_QDRANT_API_KEY"),
        collection = "knowledge",
        dimensions = 768
    }
})
```

The provider creates a missing collection using cosine distance and checks
that an existing collection has the configured dimension. Arbitrary Aither
document IDs are mapped to deterministic UUIDv5 point IDs and stored in the
Qdrant payload with their text, metadata, model, and dimensions. The
SHA-1 behind this standard UUID mapping is implemented in the adapter, so
no optional Lua package is required; the API key is sent in Qdrant's
`api-key` header and is never logged.
