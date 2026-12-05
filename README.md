# Aither
### Embeddable AI Runtime

## MVP: embedded embeddings

The first MVP flow lets a host application use the Lua runtime as a library and
provide its own embedding provider. Aither validates and normalizes the
provider's response; it does not include a model or make network requests.
The `Runtime` is the public facade and owns the lifecycle; feature behavior such
as embedding is implemented in separate core modules. Core components are
grouped under `src/aither/core/<component>/`, with `init.lua` as each module's
entry point.

```lua
local Aither = require("aither")

local runtime = Aither.new({
    max_agents = 10,
    debug = false,
    timeout = 5,
    embedding_provider = {
        embed = function(_, text, options)
            -- Replace this with the host's chosen embedding SDK or model.
            return {
                vector = { 0.12, -0.34, 0.56 },
                model = "example-model-v1"
            }
        end
    }
})

runtime:start()
local result = runtime:embed("Text to embed")
-- result: { vector = {...}, model = "example-model-v1", dimensions = 3 }
runtime:stop()
```

The provider must implement `embed(text, options)` and return a table with a
`vector` (a non-empty list of finite numbers) and `model` (a non-empty name).
`options.timeout` contains the configured timeout. Provider errors are
propagated to the host.

The example uses an illustrative vector, not a real semantic embedding. A real
provider can call an API or a local model. The HTTP service, batching, and vector
storage are outside this first MVP.

## Ollama provider

Aither includes an adapter for Ollama's `POST /api/embed` endpoint. It maps
Ollama's response to the same `{ vector, model }` provider contract, so other
providers can be added without changing the runtime.

The adapter does not bundle an HTTP or JSON library. The host injects an HTTP
client that implements `post_json(url, payload, options)` and returns
`{ status = number, body = decoded_json_table }`. It must apply any headers in
`options.headers`. On transport failure it may return `nil, error_message`;
HTTP and provider errors are surfaced to the host.

This injected HTTP client is a temporary seam in the Lua adapter. The native
transport is being developed as a byte-channel API and will replace this seam
when the Lua-to-native binding is in place.

```lua
local Aither = require("aither")
local OllamaEmbeddings = require("aither.providers.ollama_embeddings")
local http_client = require("your_host.http_client")

local runtime = Aither.new({
    max_agents = 10,
    debug = false,
    timeout = 30,
    embedding_provider = OllamaEmbeddings.new({
        mode = "local",
        model = "nomic-embed-text:latest",
        http_client = http_client
    })
})

runtime:start()
local result = runtime:embed("Text to embed")
print(result.model, result.dimensions)
runtime:stop()
```

The host's HTTP client receives the timeout in `options.timeout`. The adapter
supports two modes:

- `mode = "local"` (default) uses `http://127.0.0.1:11434`.
- `mode = "cloud"` uses `https://ollama.com` and requires an API key.

Both modes accept an optional `base_url` override and `api_key`. When provided,
the key is sent as `Authorization: Bearer ...`; this also supports authenticated
local Ollama-compatible endpoints. A key over HTTP is allowed only for a
loopback URL; remote endpoints must use HTTPS. Keep keys out of source control.
For Cloud, load the key from the environment, for example with
`os.getenv("OLLAMA_API_KEY")`.

## Native byte transport

The native transport API is protocol-agnostic: once the Lua binding is in
place, Lua will supply connection parameters and byte buffers; the native
layer will only open a TCP channel and provide `send`, `receive`, and `close`
operations. It does not interpret models, providers, HTTP, or gRPC. Protocol
adapters in Lua will encode and decode their own wire formats. The initial
driver supports plain TCP; TLS is not implemented yet.

The C module is exposed to Lua as `aither.transport.native`. `receive` returns
one byte chunk or `nil` at EOF. The model remains host configuration: the
Ollama provider requires a model name and Lua puts it in the protocol payload;
the native transport never selects or embeds a model.

Building requires CMake, Ninja, a C compiler, and Lua 5.5 development headers
and library:

```powershell
cmake -S .\native -B .\build\native -G Ninja -DCMAKE_C_COMPILER=clang-cl
cmake --build .\build\native
$env:LUA_CPATH = ".\build\native\lua\?.dll;;"
lua .\examples\native_transport_ollama.lua nomic-embed-text:latest
```

The Lua-to-native channel binding is in place. The Lua protocol adapter that
replaces the temporary injected HTTP client remains a separate step.

## Development environment

Configure the Lua module search path before running Aither.

### Windows (PowerShell)

```powershell
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
```

### Linux (Bash)

```bash
export LUA_PATH="./src/?.lua;./src/?/init.lua;;"
```

### Load the module

```bash
lua -e "local Aither = require('aither'); print('Aither loaded successfully')"
```

### Tests

```powershell
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
lua .\src\tests\runtime_test.lua
```

### Requirements

- Lua 5.5.1 or later
