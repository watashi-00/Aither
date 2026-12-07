# Providers

Aither separates provider configuration from the host-facing SDK. The host
selects each provider and model; Aither does not download model weights or
start a model server. Chat, embeddings, vector storage, and session storage are
independent capabilities.

## Bundled model providers

| Provider | Chat | Streaming | Embeddings | Notes |
| --- | --- | --- | --- | --- |
| Ollama | Yes | Yes | Yes | Local by default; optional Ollama Cloud |
| OpenAI | Yes | Yes | Yes | Responses API for chat; Embeddings API for vectors |
| Anthropic | Yes | Yes | No | Messages API; model-supported tools and structured output |

Streaming support and request features are provider-specific. Unsupported
operations fail explicitly rather than returning an empty response. See the
[public API contract](sdk-contract.md) for stream event and error behavior.

## Ollama

Ollama uses its `/api/chat` and `/api/embed` endpoints. The default local URL
is `http://127.0.0.1:11434`; choose model names in the host configuration.
Cloud mode uses `https://ollama.com` and requires an API key:

```lua
local OllamaChat = require("aither.providers.ollama.chat")

local provider = OllamaChat.new({
    mode = "cloud",
    model = "your-chat-model",
    api_key = assert(os.getenv("OLLAMA_API_KEY"))
})
```

An optional `base_url` can target an Ollama-compatible endpoint. API keys are
sent as bearer credentials; keys over HTTP are allowed only for loopback
URLs. Keep credentials in the host's secret manager, not in source control.
Native HTTPS verifies certificate and hostname against OpenSSL trust paths.
Set `SSL_CERT_FILE` when the system's default CA paths are unavailable.

The Ollama chat adapter accepts provider-supported options such as generation
`options`, `format`, `tools`, `keep_alive`, and `think`. The current streaming
contract returns text deltas; unsupported tool-call, thinking, or image stream
content is reported as an error.

## OpenAI

The OpenAI chat adapter uses the Responses API and supports streaming, Runtime
function tools, and structured output. The embedding adapter uses the
Embeddings API and restores batch results to input order. The initial chat
adapter accepts text messages; multimodal inputs and OpenAI-hosted built-in
tools are not exposed.

Supply API credentials from the host:

```lua
local OpenAIChat = require("aither.providers.openai.chat")

local provider = OpenAIChat.new({
    model = "your-chat-model",
    api_key = api_key
})
```

## Anthropic

The Anthropic adapter uses the versioned Messages API for text chat, streaming,
Runtime function tools, and JSON Schema output on supported models. It defaults
to `max_tokens = 1024`; pass a larger value when needed. This API version does
not accept `temperature`, `top_p`, or `top_k`. Anthropic embeddings are not
supported.

## Custom providers

Hosts can load a trusted Lua provider module with `module_path`. The module
returns a table with `new(options)`. The resulting object implements `chat`
for chat or `embed`/`embed_async` for embeddings; `chat_stream` is optional.
Provider modules execute as trusted code and are not sandboxed.

```lua
local HostBootstrap = require("aither.host.bootstrap")

local runtime = HostBootstrap({
    chat = {
        provider = "acme-chat",
        module_path = "/opt/my-app/providers/acme_chat.lua",
        model = "my-model"
    }
})
```

`module_path` is removed before the remaining options reach `new`. Relative
paths use the host process working directory. Built-in provider names cannot
be combined with `module_path`. The full factory and capability contracts are
in the [SDK contract](sdk-contract.md).

## Storage providers

The default in-memory VectorStore is volatile. First-party PostgreSQL and
Qdrant VectorStores are available; PostgreSQL also provides a SessionStore.
These are separate from the model providers described above.

See [persistence](persistence.md) for configuration and dependencies, and
[retrieval](retrieval.md) for the VectorStore contract.
