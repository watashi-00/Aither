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
| OpenAI-compatible | Yes | Yes | No | Chat Completions API at a configurable `base_url` |
| Fake | Yes | Yes | Yes | Deterministic scripted provider for tests; no network. See [testing](testing.md) |

Streaming support and request features are provider-specific. Unsupported
operations fail explicitly rather than returning an empty response. See the
[public API contract](sdk-contract.md) for stream event and error behavior.

## Cross-provider chat options

The Runtime defines a small set of provider-neutral chat options that work
across the bundled chat providers:

| Option | Ollama | OpenAI | Anthropic | OpenAI-compatible | Notes |
|--------|--------|--------|-----------|-------------------|-------|
| `temperature` | Yes | Yes | No | Yes | Sampling temperature |
| `top_p` | Yes | Yes | No | Yes | Nucleus sampling |
| `max_output_tokens` | No (use `num_predict`) | Yes | Yes (as `max_tokens`) | Yes (as `max_tokens`) | Max tokens to generate |
| `seed` | Yes | No | No | Yes | Deterministic sampling seed |
| `stop` | Yes | No | No | Yes | Stop sequences |

Each provider declares which neutral options it supports via
`supported_chat_options`. Requesting a neutral option the provider does not
support fails explicitly with `Unsupported chat option: <name>` rather than
being silently ignored.

Provider-specific options continue to live under the `options` sub-table (each
provider's `GENERATION_OPTIONS`). For example, Ollama generation options such as
`num_ctx`, `top_k`, and `repeat_penalty` are passed as
`{ options = { num_ctx = 4096 } }`.

## Retry policy

The Runtime supports a bounded retry policy for transient provider failures
(HTTP 429, 503, transport timeouts, and busy errors). Retry is configured per
chat call via options:

| Option | Type | Default | Notes |
|--------|------|---------|-------|
| `retry_max_attempts` | integer | 1 | Maximum attempts including the first |
| `retry_base_delay` | number | 1 | Base delay in seconds |
| `retry_max_delay` | number | 30 | Maximum delay in seconds |

Retry uses exponential backoff (`base_delay * 2^(attempt-1)`, capped at
`max_delay`) and honors the `Retry-After` header when present. Streaming retries
only before the first delta; once a stream has started, transient failures are
reported as errors. A tool that has already been executed is never retried.
Attempt count is included in final diagnostics.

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

## OpenAI-compatible

The `openai_compatible` provider speaks the Chat Completions API and is
separate from the OpenAI Responses adapter above. Point `base_url` at any
compatible endpoint (hosted gateways, local servers such as llama.cpp or
vLLM); it defaults to `https://api.openai.com/v1`. `api_key` is optional
and is sent as a bearer token when configured; keys over HTTP are allowed
only for loopback URLs.

```lua
local CompatibleChat = require("aither.providers.openai_compatible.chat")

local provider = CompatibleChat.new({
    model = "your-chat-model",
    base_url = "http://127.0.0.1:8080/v1"
    -- api_key = "..." -- optional
})
```

Supported subset: text messages, streaming SSE with fragmented tool-call
deltas, Runtime function tools, token usage (streaming requests ask for
the final usage chunk via `stream_options.include_usage`), and structured
output through `response_format` JSON Schema (`strict = false`). Servers
that do not implement part of this subset fail explicitly at request time.
Embeddings are not exposed by this provider; use the OpenAI or Ollama
embedding adapters, or a host provider.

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
