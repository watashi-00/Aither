# Aither

## An embeddable AI runtime for applications

[![CI](https://github.com/watashi-00/Aither/actions/workflows/sdk-orchestrator.yaml/badge.svg?branch=main)](https://github.com/watashi-00/Aither/actions/workflows/sdk-orchestrator.yaml)
[![Latest release](https://img.shields.io/github/v/release/watashi-00/Aither)](https://github.com/watashi-00/Aither/releases)

Aither is a runtime embedded into host applications to make it easier to
integrate AI models through a shared core. The host configures the provider and
model, while Aither provides a consistent runtime API for capabilities such as
chat and embeddings. Logical agents add independent, in-memory chat histories.

**Today, Aither provides:**

- A shared runtime for working with AI models through configured providers.
- Chat and logical agents with independent, in-memory conversation histories.
- Pull-based chat streaming.
- An embedding API with normalized provider results.
- A local-only standalone HTTP service for chat, embeddings, indexing, and retrieval.
- Ollama and OpenAI adapters for chat and embeddings, plus Anthropic chat.
- Trusted Lua extensions that can be loaded at runtime without extension-specific
  native changes.
- Lua access and a native C host binding to the same runtime.

See the [Aither Extensions guide](docs/extensions.md) to create and load a
custom Lua extension.

Aither is a runtime, not a model provider or a vector database. It integrates
with Ollama, OpenAI, and Anthropic, and can also use a provider supplied by the
host.
The same runtime can be used directly from Lua or through native host bindings:

```text
Lua application ───────────────────────────────┐
Host application ────── C Shim / binding ──────┴─> Aither Runtime
                                                    │
                                             Provider adapter
                                                    │
                                             Model provider
```

## SDKs and host bindings

Aither keeps provider, chat, embedding, and retrieval behavior in a shared
runtime so host-language SDKs can expose it without reimplementing the core.
The [Java SDK](sdks/aither-java/README.md) and
[JavaScript/TypeScript SDK](sdks/aither-js/README.md) bundle the complete
native Runtime for their supported platforms. Consumers do not need to install
Lua, OpenSSL, a compiler, or separate Aither native libraries. See the
[public API and SDK contract](docs/sdk-contract.md) for the current surface
inventory and compatibility policy. The Java SDK also offers optional,
separately packaged Spring Boot and Spring AI integrations; these do not add
Spring dependencies to the base SDK.

## Licensing

Aither is distributed under the Apache License 2.0; see [LICENSE](LICENSE).
The bundled Lua runtime is separately licensed under MIT; its notice is in
[LUA-LICENSE.txt](LUA-LICENSE.txt). SDK artifacts also include the applicable
third-party notices alongside their bundled native libraries.

## Community

- [Contributing guide](CONTRIBUTING.md)
- [Report a bug](https://github.com/watashi-00/Aither/issues/new?template=bug_report.yml)
- [Request a feature](https://github.com/watashi-00/Aither/issues/new?template=feature_request.yml)
- [Getting help](SUPPORT.md)
- [Security policy](SECURITY.md)
- [Code of Conduct](CODE_OF_CONDUCT.md)

**Project status:** Aither is in early development. The standalone service
reuses the embeddable Runtime and exposes chat when configured, embeddings,
indexing, and retrieval over local HTTP. The default service VectorStore is in
memory and loses data when the process restarts. Aither does not bundle model
weights.

## Embeddings

One initial MVP capability lets a host application use the Lua runtime as a
library and provide its own embedding provider. Aither validates and normalizes
the provider's response; it does not bundle model weights. The `Runtime` is the
public facade and owns the lifecycle; embedding behavior is implemented in a
separate core module.

```lua
local Aither = require("aither")

local runtime = Aither.new({
    debug = false,
    timeout = 5,
    embedding_provider = {
        embed = function(_, text, options)
            -- Replace this with the host's chosen embedding provider or model.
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

`runtime:embed_many(inputs)` preserves input order. Providers may implement
`embed_many(inputs, options)` for native batching; otherwise the Runtime calls
`embed` sequentially. An empty input list returns an empty list, and a failure
for any input fails the whole operation rather than returning partial results.

The example uses an illustrative vector, not a real semantic embedding. A real
provider can call an API or a local model. See
[docs/service.md](docs/service.md) for the standalone HTTP service and its
local-only networking and storage limits.

## Chat models

Chat generation is a separate capability from embeddings. Embeddings turn input
into vectors for semantic search and retrieval; chat models generate assistant
messages. The host calls the Runtime API directly, while the configured provider
communicates with its model service over the provider's wire protocol.

The low-level `runtime:chat(messages, options)` API is stateless and
non-streaming: the host supplies conversation history on each call. The
Runtime's logical Aitheron API can keep an in-memory history per Aitheron, without
persisting messages across Runtime lifecycles. The chat contract and provider
are separate from the Runtime facade, so providers can evolve independently.

```lua
local Aither = require("aither")
local OllamaChat = require("aither.providers.ollama.chat")

local runtime = Aither.new({
    debug = false,
    timeout = 30,
    chat_provider = OllamaChat.new({
        mode = "local",
        model = "qwen3:latest"
    })
})

runtime:start()
local result = runtime:chat({
    { role = "system", content = "Be concise." },
    { role = "user", content = "What is Aither?" }
})

print(result.message.content)
print(result.model, result.finish_reason)
runtime:stop()
```

For a local native-transport smoke test, build the native module as described
below, then run `lua .\examples\runtime\providers\ollama\native_chat_ollama.lua llama3.2:latest`.

`runtime:chat(messages, options)` accepts a dense message array with `system`,
`user`, `assistant`, or `tool` roles. Messages are passed through to the
provider, allowing provider-supported message fields to be added without
changing the Runtime API. The response contains an assistant `message`, the
model name, and optional finish reason and token usage. The Ollama adapter
supports request options such as `options` (generation settings), `format`,
`tools`, `keep_alive`, and `think`. Providers that implement `chat_stream`
support pull-based streaming; the Ollama adapter streams its newline-delimited
JSON response.

```lua
local stream = runtime:chat_stream({
    { role = "user", content = "What is Aither?" }
})

while true do
    local event = stream:next()
    if event == nil then
        break
    elseif event.type == "delta" then
        io.write(event.content)
    elseif event.type == "completed" then
        print("\nModel:", event.response.model)
    end
end
```

`next()` blocks while waiting for provider output. Events are content `delta`s
followed by a `completed` event containing the normalized response. Aitherons
use `runtime:aitheron_chat_stream(aitheron_id, message, options)`; their history
is updated only when the stream completes. Call `close()` when stopping early. It releases
the transport, interrupts an in-progress native TCP read, and discards an
incomplete Aitheron turn. `timeout` remains the limit for an individual transport
operation; `total_timeout` limits the entire provider request, including
non-streaming embedding requests, and defaults to the configured `timeout`.
The current Ollama streaming contract is text-only; returned tool calls,
thinking content, or image content produce an explicit unsupported-feature
error rather than being silently dropped.

A custom chat provider enables streaming by implementing
`chat_stream(messages, options)` and returning an object with `next()` and
`close()` methods. `next()` yields `{ type = "delta", content = "..." }`
events, then one `{ type = "completed", response = ... }` event, and returns
`nil` afterward. Provider failures are raised to the caller.

## Aitherons (resident logical agents)

Aitherons are long-lived logical actors with their own instructions and
optional chat history. They are distinct from stateless chat requests and
embedding operations. Set `aitherons_enabled = true` when constructing the
Runtime to enable Aitheron management; without it, no manager is created and
Aitheron APIs fail explicitly. Even when enabled, no Aitheron exists until the
host calls `create_aitheron()`. `max_resident_aitherons` limits resident logical
Aitherons; it does not create a thread or load model weights per Aitheron. In
the Lua API, creation returns an opaque identifier:

```lua
local runtime = Aither.new({
    aitherons_enabled = true,
    max_resident_aitherons = 10,
    debug = false,
    timeout = 30,
    chat_provider = chat_provider
})
runtime:start()

local aitheron_id = runtime:create_aitheron({
    name = "assistant",
    instructions = "You are a helpful assistant."
})

local response = runtime:aitheron_chat(aitheron_id, {
    role = "user",
    content = "What is Aither?"
})
print(response.message.content)

runtime:clear_aitheron_history(aitheron_id)
runtime:destroy_aitheron(aitheron_id)
```

Stateless `runtime.chat(...)` does not require Aitheron management. Aitheron
history is cleared explicitly through the Runtime API, when the Aitheron is
destroyed, or when the Runtime stops. Task scheduling, cancellation, and
persistent memory remain future capabilities.

## Provider capabilities

| Capability | Core contract | Bundled adapters |
| --- | --- | --- |
| Chat | `chat` is required; `chat_stream` is optional. | Ollama supports completion, pull streaming, and worker transport. OpenAI supports Responses API streaming, function tools, structured output, and worker transport. Anthropic supports Messages API streaming, function tools, and model-supported structured output. |
| Embeddings | `embed` is required; `embed_many` is optional. The Runtime falls back to ordered sequential calls when native batching is absent. | Ollama and OpenAI support single and native batch embeddings; OpenAI results are restored to input order. Anthropic embeddings are not supported. |
| Aitherons | Opt-in Runtime feature built on a chat provider; it is not a separate provider or model. | Uses the configured chat provider's supported chat and streaming capabilities. |

Streaming callers can close a request and configure operation and total
deadlines. Prompt cancellation depends on the active transport honoring the
cancellation token. Asynchronous worker execution is available only for chat
providers that advertise native worker transport support. Custom adapters
implement only the capabilities they support; unsupported optional operations
fail explicitly.

## OpenAI provider

The OpenAI adapters use the Responses API for text chat and the Embeddings API
for vectors. Chat supports streaming, Runtime function tools, and structured
output. Pass API credentials from the host rather than embedding them in source:

```lua
local Aither = require("aither")
local OpenAIChat = require("aither.providers.openai.chat")
local OpenAIEmbeddings = require("aither.providers.openai.embeddings")

-- api_key is supplied by the host's secret manager.
local runtime = Aither.new({
    debug = false,
    chat_provider = OpenAIChat.new({
        model = "your-chat-model",
        api_key = api_key
    }),
    embedding_provider = OpenAIEmbeddings.new({
        model = "your-embedding-model",
        api_key = api_key
    })
})
```

The initial chat adapter accepts text messages only; multimodal inputs and
OpenAI-hosted built-in tools are not currently exposed.

## Anthropic provider

The Anthropic adapter uses the versioned Messages API for text chat, streaming,
Runtime function tools, and JSON Schema output on supported models. It defaults
to `max_tokens = 1024`; pass an explicit value in provider options or per-request
generation options for longer outputs. This API version does not accept
`temperature`, `top_p`, or `top_k`. Anthropic embeddings are not supported.

## Ollama provider

Aither includes adapters for Ollama's `POST /api/embed` and `POST /api/chat`
endpoints. HTTP/1.1 framing and JSON encoding/decoding are separate Lua
modules; the native layer only supplies a byte channel.

```lua
local Aither = require("aither")
local OllamaEmbeddings = require("aither.providers.ollama.embeddings")

local runtime = Aither.new({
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

The host can inject a transport implementing
`open_tcp(host, port, timeout_ms, total_timeout_ms, cancel_token, max_response_bytes)`
and returning a channel with `send(bytes, timeout_ms)`,
`receive(capacity, timeout_ms)`, and `close()`. All provider requests pass an
overall `total_timeout_ms`; stream calls may also pass an opaque `cancel_token`.
Transports must provide a monotonic `monotonic_ms()` clock.
To support prompt cancellation, a transport receiving a cancellation token
must advertise `supports_cancellation = true` and use that token to interrupt
its active I/O. If omitted, the adapter uses the native TCP transport. The
native total deadline includes connect, request, response headers, and body;
system DNS resolution itself cannot be interrupted and is checked immediately
after the resolver returns. The adapter supports two modes:

- `mode = "local"` (default) uses `http://127.0.0.1:11434`.
- `mode = "cloud"` uses `https://ollama.com` and requires an API key.

Both modes accept an optional `base_url` override and `api_key`. When provided,
the key is sent as `Authorization: Bearer ...`; this also supports authenticated
local Ollama-compatible endpoints. A key over HTTP is allowed only for a
loopback URL; remote endpoints must use HTTPS. Keep keys out of source control.
For Cloud, load the key from the environment, for example with
`os.getenv("OLLAMA_API_KEY")`.

The native transport implements HTTPS through `open_tls`, with certificate and
hostname verification. The asynchronous worker pool supports TLS too, so both
embedded streaming and the standalone service can use Ollama Cloud. Native
builds require OpenSSL 1.1.1 or newer. If the OpenSSL default trust paths are
unavailable, set `SSL_CERT_FILE` to a PEM CA bundle.

### Custom provider modules

Hosts can select a custom trusted Lua provider module through `module_path`.
The module is loaded from the host filesystem and must return a table with a
`new(options)` function. The returned object implements `chat` or `embed`;
`chat_stream` is optional. For example, a host bootstrap configuration can
select a custom chat adapter:

```lua
local HostBootstrap = require("aither.host.bootstrap")

local runtime = HostBootstrap({
    debug = false,
    timeout = 30,
    chat = {
        provider = "acme-chat",
        module_path = "/opt/my-app/providers/acme_chat.lua",
        model = "my-model"
    }
})
```

`module_path` is removed before the remaining provider options are passed to
`new`. Relative paths are resolved from the host process's working directory.
Provider modules execute as trusted Lua code and are not sandboxed. Built-in
provider names such as `ollama` continue to use their bundled adapters and
cannot be combined with `module_path`.

The M1 VectorStore adapter contract is documented in
[docs/retrieval.md](docs/retrieval.md); Runtime indexing and retrieval
are available through the Lua Runtime and host bindings.
The separate Aitheron session and vector persistence contracts are described
in [docs/persistence.md](docs/persistence.md).

## Standalone HTTP service

The local-only service reuses the same Runtime for stateless chat, single and
batch embeddings, document indexing, and retrieval. Chat is enabled only when
the host configures a worker-transport-capable chat provider. The VM process is
the default deployment. Optional Docker/Compose files are declarative and must
be run by the user. The service and its clients are independent of deployment
target. See
[docs/service.md](docs/service.md) for the HTTP contract, local-only network
restrictions, startup configuration, and volatile in-memory store behavior.

## Native byte transport

The native transport API is protocol-agnostic: Lua supplies connection
parameters and byte buffers; the native layer opens outbound TCP/TLS channels
and provides a TCP listener for the standalone service. It does not interpret
models, providers, HTTP, or gRPC. HTTP parsing and routing and the JSON codec
remain in Lua. TLS verifies the peer certificate and the requested hostname
against the OpenSSL default trust paths or the configured `SSL_CERT_FILE`.

The C module is exposed to Lua as `aither.transport.native`. Channel
`receive` returns one byte chunk or `nil` at EOF. The model remains host
configuration: the Ollama provider requires a model name and Lua puts it in
the protocol payload; the native transport never selects or embeds a model.

Prepare the Lua development headers and import library, then configure and
build. See [Build from source](#build-from-source) at the end for the complete
dependency list:

```powershell
.\native\scripts\setup_lua_dev.ps1
cmake -S .\native -B .\build\native -G Ninja `
  -DCMAKE_C_COMPILER=clang-cl `
  -DLUA_INCLUDE_DIR="$PWD\native\.deps\lua-5.5.1\include" `
  -DLUA_LIBRARIES="$PWD\native\.deps\lua-5.5.1\lua55.lib"
cmake --build .\build\native
$env:PATH = ".\build\native;$env:PATH"
$env:LUA_CPATH = ".\build\native\lua\?.dll;;"
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
lua .\examples\runtime\providers\ollama\native_transport_ollama.lua nomic-embed-text:latest
```

The setup script downloads the official Lua source archive and verifies its
SHA-256 before copying public headers. It uses the installed `lua55.dll` to
generate a local import library; generated dependencies are ignored by Git.

## Native C Shim

The host-facing Shim embeds Lua and forwards generic method calls to a Runtime
created by a trusted Lua bootstrap factory. The host passes provider names,
models, and provider options through a typed value tree; the factory receives
that tree as a Lua table and constructs the Runtime:

```text
Host → C Shim → Runtime Lua → provider/protocol Lua → native transport → model
```

The Shim does not know about lifecycle operations, chat, embeddings, providers,
or models. It exposes one generic `aither_shim_invoke` function: the host
supplies a Runtime method name and an array of arguments, and the Shim converts
between typed C values and Lua values. Supported values are null, booleans,
finite numbers, UTF-8 strings, arrays, and string-keyed objects.
`src/aither/host/bootstrap.lua` is the shared factory used by the C host and
forwards provider configuration to Runtime. Runtime delegates provider
construction to `src/aither/providers/factory.lua`; dynamic provider
registration remains in `src/aither/registry.lua`. The C host example passes
model names through host configuration and invokes Runtime methods without
any model-specific C API. This boundary is an in-process C ABI, not a
host/runtime network protocol. Calls on one Shim handle must be serialized by
the host; invoke `stop` before destroying a started Runtime.

The public API is in `native/include/aither/shim.h`. Input values are borrowed;
returned values and errors are owned by the caller and released with
`aither_shim_value_clear` and `aither_shim_error_clear`. Initialize result and
error structs to `{0}` before first use.

After building the native targets, the C host example can be run from the
repository root:

```powershell
$luaDirectory = Split-Path (Get-Command lua.exe).Source
$env:PATH = "$luaDirectory;$env:PATH"
.\build\native\aither_shim_host_example.exe "Say hello briefly."
.\build\native\aither_shim_host_example.exe embed "Text to embed"
```

The first invocation exercises chat; the second exercises embeddings. The
bootstrap Lua file, provider names, models, and both Lua module search paths
are configured in the example host.

## Build from source

Build this repository when developing the Lua Runtime, native C transport/C
Shim, or language bindings. The following instructions cover the source build
and repository test suite.

### Build the native Runtime

The native project requires Lua 5.5 or newer and OpenSSL 1.1.1 or newer. The
helpers below prepare Lua 5.5.1 development files if they are not already
available.

Windows (PowerShell):

```powershell
.\native\scripts\setup_lua_dev.ps1
cmake -S .\native -B .\build\native -G Ninja `
  -DCMAKE_C_COMPILER=clang-cl `
  -DLUA_INCLUDE_DIR="$PWD\native\.deps\lua-5.5.1\include" `
  -DLUA_LIBRARIES="$PWD\native\.deps\lua-5.5.1\lua55.lib"
cmake --build .\build\native
```

Linux (Bash):

```bash
bash native/scripts/setup_lua_linux.sh
export PATH="$PWD/native/.deps/lua-5.5.1:$PATH"
cmake -S native -B build/native -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DLUA_INCLUDE_DIR:PATH="$PWD/native/.deps/lua-5.5.1/include" \
  -DLUA_LIBRARY:FILEPATH="$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0" \
  -DAITHER_LUA_RUNTIME_LIBRARY:FILEPATH="$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0"
cmake --build build/native --parallel
```

### Run Lua from the source tree

Configure the module paths from the repository root.

Windows (PowerShell):

```powershell
$env:PATH = "$PWD\build\native;$env:PATH"
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
$env:LUA_CPATH = ".\build\native\lua\?.dll;;"
lua -e "local Aither = require('aither'); print('Aither loaded successfully')"
```

Linux (Bash):

```bash
export LUA_PATH="$PWD/src/?.lua;$PWD/src/?/init.lua;;"
export LUA_CPATH="$PWD/build/native/lua/?.so;;"
export LD_LIBRARY_PATH="$PWD/build/native${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
lua -e "local Aither = require('aither'); print('Aither loaded successfully')"
```

### Run the full test suite

The test scripts remove and recreate only `build/native`,
`build/embedding-benchmark`, and the Java SDK's Maven `target` directories.
They preserve benchmark
results and cached Lua/vcpkg development files in `native/.deps/`. On first
run, they bootstrap the repository-pinned vcpkg checkout and install OpenSSL;
subsequent runs reuse that cache.

Windows (PowerShell):

```powershell
.\scripts\test-all.ps1
```

Linux (Bash):

```bash
bash ./scripts/test-all.sh
```

Both scripts build the native runtime and language bindings, build benchmark
hosts, and run Lua, native, service/client, and binding integration tests. The
Windows script also runs GPU-free benchmark integration tests; the Linux script
skips them because their native helper expects Windows DLLs. Neither script
runs GPU-backed benchmark workloads.

### Dependencies

Required to build the native Runtime:

- CMake 3.20 or newer and Ninja (the documented build and test commands use
  Ninja).
- Git and network access on the first full-suite run so the scripts can
  bootstrap the pinned vcpkg checkout and OpenSSL dependency in
  `native/.deps/vcpkg`.
- A C99-compatible compiler (for example, MSVC/Clang on Windows or GCC/Clang
  on Linux) and the platform thread libraries. The Windows full-suite script
  initializes the Visual Studio x64 developer environment and uses MSVC; the
  manual native build command above uses `clang-cl`.
- Lua 5.5.1 development headers and runtime library. On Windows,
  `setup_lua_dev.ps1` also needs `lua.exe` with `lua55.dll` and LLVM's
  `llvm-readobj` and `llvm-dlltool`. On Linux, the Lua setup script uses
  `curl`, `sha256sum`, `tar`, `make`, and `ar`.
- Visual Studio 2022 C++ x64 Build Tools on Windows. The full-suite script
  locates and initializes them automatically.
- OpenSSL 1.1.1 or newer development libraries for manual native builds. The
  full-suite scripts install OpenSSL through the pinned vcpkg checkout.

To run the full repository test suite, also install JDK 17 or newer, Maven,
Python 3, and pip (the Windows script uses pip to create a temporary
environment for benchmark integration tests). Docker/Compose is only needed
for container workflows and service validation. Ollama is only needed for
live-provider examples; model selection is supplied explicitly by the host or
standalone-service configuration.
