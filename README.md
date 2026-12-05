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
providers can be added without changing the runtime. HTTP/1.1 framing and JSON
encoding/decoding are separate Lua modules; the native layer only supplies a
byte channel.

```lua
local Aither = require("aither")
local OllamaEmbeddings = require("aither.providers.ollama_embeddings")

local runtime = Aither.new({
    max_agents = 10,
    debug = false,
    timeout = 30,
    embedding_provider = OllamaEmbeddings.new({
        mode = "local",
        model = "nomic-embed-text:latest"
    })
})

runtime:start()
local result = runtime:embed("Text to embed")
print(result.model, result.dimensions)
runtime:stop()
```

The host can inject a transport implementing `open_tcp(host, port, timeout_ms)`
and returning a channel with `send(bytes)`, `receive(capacity, timeout_ms)`,
and `close()`. If omitted, the adapter uses the native TCP transport. The
adapter supports two modes:

- `mode = "local"` (default) uses `http://127.0.0.1:11434`.
- `mode = "cloud"` uses `https://ollama.com` and requires an API key.

Both modes accept an optional `base_url` override and `api_key`. When provided,
the key is sent as `Authorization: Bearer ...`; this also supports authenticated
local Ollama-compatible endpoints. A key over HTTP is allowed only for a
loopback URL; remote endpoints must use HTTPS. Keep keys out of source control.
For Cloud, load the key from the environment, for example with
`os.getenv("OLLAMA_API_KEY")`.

The native transport currently supports plain TCP only. Cloud mode requires a
transport that implements TLS through `open_tls`; using the native transport
with an HTTPS endpoint fails explicitly until a TLS transport is added.

## Native byte transport

The native transport API is protocol-agnostic: Lua supplies connection
parameters and byte buffers; the native layer only opens a TCP channel and
provides `send`, `receive`, and `close` operations. It does not interpret
models, providers, HTTP, or gRPC. The HTTP protocol and JSON codec are Lua
modules, so their behavior can change without recompiling the native module.
The initial driver supports plain TCP; TLS is not implemented yet.

The C module is exposed to Lua as `aither.transport.native`. `receive` returns
one byte chunk or `nil` at EOF. The model remains host configuration: the
Ollama provider requires a model name and Lua puts it in the protocol payload;
the native transport never selects or embeds a model.

Building requires CMake, Ninja, a C compiler, Lua 5.5.1, and LLVM's
`llvm-readobj` and `llvm-dlltool` utilities. On Windows, prepare the Lua
development headers and import library, then configure and build:

```powershell
.\native\scripts\setup_lua_dev.ps1
cmake -S .\native -B .\build\native -G Ninja `
  -DCMAKE_C_COMPILER=clang-cl `
  -DLUA_INCLUDE_DIR="$PWD\native\.deps\lua-5.5.1\include" `
  -DLUA_LIBRARIES="$PWD\native\.deps\lua-5.5.1\lua55.lib"
cmake --build .\build\native
$env:LUA_CPATH = ".\build\native\lua\?.dll;;"
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
lua .\examples\native_transport_ollama.lua nomic-embed-text:latest
```

The setup script downloads the official Lua source archive and verifies its
SHA-256 before copying public headers. It uses the installed `lua55.dll` to
generate a local import library; generated dependencies are ignored by Git.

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
