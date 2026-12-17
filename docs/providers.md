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

## Provider resilience

Chat and embedding provider configurations can declare an ordered fallback
chain and a per-provider resilience policy. Nothing is enabled by default:
without `resilience`, `fallbacks`, or a per-provider `timeout`, the Runtime
uses the configured provider exactly as before.

```lua
local runtime = HostBootstrap({
    timeout = 30,
    total_timeout = 60,
    chat = {
        provider = "openai",
        model = "primary-model",
        api_key = "...",
        timeout = 20,
        resilience = {
            retry = {
                max_attempts = 3,
                base_delay = 1,
                max_delay = 30,
                jitter = 0.2
            },
            circuit_breaker = {
                failure_threshold = 5,
                reset_timeout = 30,
                half_open_max_calls = 1
            },
            rate_limit = {
                requests_per_second = 10,
                burst = 20
            }
        },
        fallbacks = {
            {
                provider = "ollama",
                model = "fallback-model",
                timeout = 10
            }
        }
    }
})
```

Each fallback is a complete provider configuration for the same capability
and may declare its own `timeout` and `resilience`; nested `fallbacks` are
not allowed. At most 8 fallbacks may be configured. The same shape is
available in the Java SDK through `ProviderResilience` plus
`ChatProviderConfig`/`EmbeddingProviderConfig` `resilience(...)`,
`fallback(...)`, and `timeoutSeconds(...)`, and in TypeScript through
`ProviderResilienceOptions` on `ProviderConfiguration`.

Semantics:

- **Retry** applies only to retryable failures (for example HTTP 429/5xx,
  transport timeouts, and busy errors). Backoff is exponential
  (`base_delay * 2^(attempt-1)`), capped at `max_delay`, with symmetric
  jitter when configured. A provider `Retry-After` value is honored exactly
  up to the cap and is not jittered. Defaults inside a `retry` table are
  3 attempts, 1 second base delay, 30 second cap, and 0.2 jitter.
- **Fallback** is tried in order after a provider exhausts its retries, its
  circuit is open, or its local rate limit rejects the attempt.
  Non-retryable failures such as authentication or invalid-request errors
  surface immediately and never fall back.
- **Circuit breaker** state is per configured provider. Consecutive
  retryable failures open it at `failure_threshold`; after `reset_timeout`
  seconds it becomes half-open and admits `half_open_max_calls` probes. A
  successful probe closes it; a retryable probe failure opens it again.
- **Rate limit** is a per-provider token bucket charged once per attempt.
  It fails fast with a retryable `rate_limited` error carrying
  `retry_after` instead of blocking the Runtime owner thread waiting for a
  token. With a fallback configured, the next provider is tried.
- **Timeouts:** a provider configuration `timeout` is that provider's total
  attempt budget, including its retries. The call `total_timeout` still
  bounds the whole chain. Without a per-provider timeout, an early provider
  may consume the whole call budget, so set one when fallback latency
  matters.
- **Streaming** retries and falls back only before the first event. Once a
  delta has been delivered, a later failure is reported from that provider;
  providers are never switched mid-stream. An already-executed tool is
  never retried.
- **Errors:** a structured final error preserves its `kind`, `status`, and
  message, and gains `provider`, `attempt_count`, and an `attempts` history
  with one record per provider considered. Local circuit/rate-limit
  rejections appear with `attempts = 0` and `outcome = "rejected"`.
- **Capabilities** advertised by a chain are the intersection of its
  providers: tools, structured output, worker transport, neutral chat
  options, and service options are only exposed when every provider in the
  chain supports them.

Per-call retry options still work without a configured policy and override
the configured retry fields for that call:

| Option | Type | Default | Notes |
|--------|------|---------|-------|
| `retry_max_attempts` | integer | 1 | Maximum attempts including the first |
| `retry_base_delay` | number | 1 | Base delay in seconds |
| `retry_max_delay` | number | 30 | Maximum delay in seconds |
| `retry_jitter` | number | 0 | Symmetric jitter ratio from 0 to 1 |

## Named chat providers

The `chat` configuration is the Runtime-level default chat provider. A
Runtime may also declare additional named chat providers under
`chat_providers`, keyed by a host-selected name. Each entry is a complete
chat provider configuration with the same shape as `chat`, including
`resilience`, ordered `fallbacks`, a per-provider `timeout`, `module_path`
custom providers, and `record`. Named providers are instantiated through
the same provider factory as the default, so their retry, circuit-breaker,
rate-limit, and fallback behavior is the mechanism described above, with
state kept per declared provider.

```lua
local runtime = HostBootstrap({
    timeout = 30,
    total_timeout = 60,
    aitherons_enabled = true,
    chat = {
        provider = "ollama",
        model = "llama3.2:latest"
    },
    chat_providers = {
        fast = {
            provider = "ollama",
            model = "llama3.2:1b"
        },
        smart = {
            provider = "openai",
            model = "primary-model",
            api_key = os.getenv("OPENAI_API_KEY"),
            fallbacks = {
                { provider = "ollama", model = "fallback-model" }
            }
        }
    }
})
runtime:start()

local agent = runtime:create_aitheron({
    name = "reviewer",
    instructions = "Review carefully.",
    provider = "smart"
})
```

Semantics:

- An Aitheron selects a named provider through its `provider` field. The
  name is resolved to the declared instance when the Aitheron is created;
  its chat, streaming, tool loop, and scheduled executions run on that
  instance. An Aitheron without a name uses the Runtime-level `chat`
  provider, exactly as before.
- A name that is not declared fails Aitheron creation with an
  `Unknown provider` error. A bundled provider type name such as `ollama`
  is not an instance and does not resolve on its own; declare it under
  `chat_providers` first if that is the instance the Aitheron should use.
- A named provider works without a Runtime-level default. Runtime-level
  `chat` calls and Aitherons without a name still require the default.
- `provider_options` on the Aitheron keep merging over the call options
  for whichever provider the Aitheron resolved.
- A named provider that does not support tools is rejected at Aitheron
  creation when the Aitheron would be offered tools (its explicit subset,
  or every Runtime-allowed tool when it declares none).
- Scheduled Aitheron executions check worker-transport support on the
  resolved provider and queue under the declared name, so
  `concurrency.provider_limits` can bound a named provider separately
  from the default (`chat`).
- Direct Lua embedding may declare an already constructed instance instead
  of a configuration table: `chat_providers = { fast = OllamaChat.new({...}) }`.
- At most 64 named chat providers may be declared; names are non-empty
  strings of at most 64 bytes. `runtime:list_named_chat_providers()`
  returns the declared names, sorted.
- The Java SDK declares named providers with
  `AitherRuntimeBuilder.namedChatProvider(name, configuration)`; the
  JavaScript SDK takes the same `chat_providers` map in the host
  configuration. The standalone HTTP service does not expose Aitherons
  and does not accept named provider selection.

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
