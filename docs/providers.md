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
| OpenAI-compatible | Yes | Yes | Yes | Chat Completions and Embeddings APIs at a configurable `base_url` |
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
being silently ignored. On Anthropic and OpenAI-compatible,
`max_output_tokens` and the provider-specific `max_tokens` name the same
payload field: pass one of them, or the same value for both. Differing
values fail explicitly instead of one silently winning.

Provider-specific generation options live under the `options` sub-table (each
provider's `GENERATION_OPTIONS`). For example, Ollama generation options such as
`num_ctx`, `top_k`, and `repeat_penalty` are passed as
`{ options = { num_ctx = 4096 } }`. Options that are payload fields rather
than generation options are declared by each provider in `top_level_options`
and stay at the top level of the call in plain chat, streaming, and the tool
loop alike: Ollama `think`, `keep_alive`, and `format`; Anthropic `thinking`
and `max_tokens`; OpenAI `reasoning`, `parallel_tool_calls`, and
`tool_choice`; OpenAI-compatible `reasoning_effort`, `max_tokens`,
`parallel_tool_calls`, and `tool_choice`. Pass them at the top level
(`{ think = true }`); the nested form (`{ options = { thinking = ... } }`)
is hoisted to the same place. Custom providers declare their own
`top_level_options` the same way.

## Multimodal and reasoning content

Chat message `content` is either a plain string (the original text-only
form, unchanged) or an array of provider-neutral typed parts:

```lua
{ role = "user", content = {
    { type = "text", text = "What is in this image?" },
    { type = "image", media_type = "image/png", data = "<base64>" }
} }
```

| Part | Fields | Roles |
| --- | --- | --- |
| `text` | `text` | any |
| `image` | `media_type` + base64 `data`, or https `url` | user |
| `audio` | `media_type` (`audio/wav`, `audio/x-wav`, `audio/mpeg`, or `audio/mp3`) + base64 `data` | user |
| `reasoning` | `text?`, `provider?`, `provider_state?` | assistant |

Inline media is at most 5 MiB decoded per part and 32 parts per
message. Malformed parts fail with `invalid_content`, oversize media
with `content_too_large`, and a part a provider cannot represent with
`unsupported_content`; all three are structured errors whose kind is the
stable code, raised before or instead of silently dropping content.
Each bundled provider declares `supported_content_types`; a fallback
chain exposes the intersection, like tools and neutral options. Custom
Lua providers that declare nothing keep validating for themselves.

| Provider | Image | Audio | Reasoning |
| --- | --- | --- | --- |
| OpenAI (Responses) | inline data URL or https URL | no | reasoning items; `provider_state` carries `id` and `encrypted_content`, requested via `include` when the `reasoning` option is set or state is replayed |
| Anthropic | base64 or https URL source | no | thinking and redacted-thinking blocks; `provider_state` carries `signature` or `redacted_data`; enable with the `thinking` option |
| Ollama | inline base64 only | no | `thinking` text; enable with the `think` provider option |
| OpenAI-compatible | `image_url` (data URL or https) | `input_audio` for wav/mp3 | `reasoning_content` text |
| Fake | yes | yes | scripted `reasoning` / `reasoning_deltas` / `provider_state` |

Reasoning is never user-visible text. A response carrying reasoning
keeps typed part content (text-only responses stay plain strings),
streaming reasoning arrives as distinct `reasoning_delta` events, and
reasoning parts stay in the transcript so tool flows can continue:
`provider_state` is opaque, bounded, JSON-compatible state issued by one
provider and replayed only to that same provider. Replaying it to a
different provider fails with `unsupported_content`. Session history
persists typed parts as JSON, so persisted reasoning and media survive
Aitheron recreation; histories written before typed content (plain
strings) load unchanged.

Reasoning text, provider state, and inline media data are excluded
from observability event payloads even when payload capture is opted
in, and from recorded fixtures (see [testing](testing.md)). They are
also excluded from compaction summaries and memory queries. The
standalone HTTP service accepts text, image, and audio parts within
its request limits, refuses reasoning parts explicitly with
`unsupported_content`, and strips reasoning from its responses and
SSE stream; see [service.md](service.md).

Java hosts build parts with `ContentPart` factories and read them with
`ChatMessage.parts()` / `textContent()`; JavaScript hosts use the
`ContentPart` type plus `contentParts()` / `textContent()` helpers.
Both SDKs expose `reasoning_delta` stream events.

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
- **Cancellation** is never retryable and never falls back. When the call
  carries a cancellation signal (for example a JavaScript `AbortSignal` or a
  cancelled Java future), cancelling closes the in-flight provider socket,
  interrupts retry backoff, and prevents any further attempt. Retry backoff
  inside asynchronous worker-pool executions and standalone service calls
  observes the execution or disconnect predicate between sleep slices, so
  cancellation there also stops the backoff instead of waiting it out. A
  custom provider that ignores its options cannot be interrupted mid-call;
  a result it produces after cancellation or the total deadline is
  discarded with an explicit `cancelled` or `timeout` error, never
  returned as a late success and never retried or fallen back. Embedding
  calls carry the same signal, and VectorStore operations receive the
  reserved cancellation options plus, for adapters declaring
  `supports_worker_transport`, the worker transport; see the
  [retrieval guide](retrieval.md#cancellation).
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
`options`, `format`, `tools`, `keep_alive`, and `think`. Image parts map to
the message `images` array (inline base64 only) and thinking maps to
reasoning parts and `reasoning_delta` stream events.

## OpenAI

The OpenAI chat adapter uses the Responses API and supports streaming, Runtime
function tools, structured output, image input, and reasoning items with
encrypted-content round trips. The embedding adapter uses the Embeddings API
and restores batch results to input order. OpenAI-hosted built-in tools are
not exposed.

Supply API credentials from the host:

```lua
local OpenAIChat = require("aither.providers.openai.chat")

local provider = OpenAIChat.new({
    model = "your-chat-model",
    api_key = api_key
})
```

## OpenAI-compatible

The `openai_compatible` provider speaks the Chat Completions and
Embeddings APIs and is separate from the OpenAI Responses adapter above.
Point `base_url` at any compatible endpoint (hosted gateways, local
servers such as llama.cpp or vLLM); it defaults to
`https://api.openai.com/v1`. `api_key` is optional and is sent as a
bearer token when configured; keys over HTTP are allowed only for
loopback URLs.

```lua
local CompatibleChat = require("aither.providers.openai_compatible.chat")

local provider = CompatibleChat.new({
    model = "your-chat-model",
    base_url = "http://127.0.0.1:8080/v1"
    -- api_key = "..." -- optional
})
```

Supported chat subset: text, image, and wav/mp3 audio messages,
reasoning content, streaming SSE with fragmented tool-call deltas,
Runtime function tools, token usage (streaming requests ask for the
final usage chunk via `stream_options.include_usage`), and structured
output through `response_format` JSON Schema (`strict = false`).
Servers that do not implement part of this subset fail explicitly at
request time.

Embeddings use the same provider name and configuration shape, through
`POST /embeddings` under `base_url`:

```lua
local runtime = HostBootstrap({
    embedding = {
        provider = "openai_compatible",
        model = "your-embedding-model",
        base_url = "http://127.0.0.1:8080/v1"
        -- api_key = "...", -- optional
        -- dimensions = 768 -- optional, only when the server honors it
    }
})
```

The embedding adapter is tolerant of local compatible servers, which do
not all return the full OpenAI envelope: a missing, empty, or `null`
response `model` falls back to the configured model, and a missing or
`null` per-item `index` means the items answer in input order (items
that do carry `index` are restored to input order). The request omits
`encoding_format`, since float is the Embeddings API default and strict
local servers reject fields they do not implement, and sends
`dimensions` only when the host configured it; a response whose vector
size differs from the configured `dimensions` fails explicitly instead
of silently indexing a different space. There is no client-side batch
cap: the server enforces its own limit. Readiness checks the model list
(`GET /models`) for the configured model, because local servers
commonly implement the list without `GET /models/{id}`. Malformed
responses (wrong count, duplicate or incomplete indexes, inconsistent
dimensions, non-vector items, an error payload) still fail explicitly.
The OpenAI adapter above keeps requiring the complete envelope from
`api.openai.com`; point it at OpenAI and this provider at compatible
servers.

## Anthropic

The Anthropic adapter uses the versioned Messages API for text and image
chat, thinking blocks, streaming, Runtime function tools, and JSON Schema
output on supported models. It defaults
to `max_tokens = 1024`; pass a larger value when needed, either as the
provider-neutral `max_output_tokens` or as Anthropic `max_tokens` (the
same value for both when both are set). This API version does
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
These are separate from the model providers described above. The
PostgreSQL stores use a first-party wire protocol client over the native
transport and need no external Lua packages; TLS verification is on by
default with `ssl = true` (`ssl_verify = false` opts out), and
SCRAM-SHA-256 and MD5 password authentication are supported. The Qdrant
store derives its UUIDv5 point IDs in Lua and also needs no external Lua
packages.

See [persistence](persistence.md) for configuration and dependencies, and
[retrieval](retrieval.md) for the VectorStore contract.
