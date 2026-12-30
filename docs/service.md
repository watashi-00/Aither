# Standalone HTTP service

The standalone service exposes the existing Aither Runtime over local HTTP.
Its request handling and routes are implemented in Lua. The existing native
transport provides the small TCP listen/accept primitive required by Lua; no
additional Lua socket package is required.

The route dispatcher maps each path to method-specific handler functions.
Health, embeddings, document indexing and deletion, retrieval, chat, and
persistence status have separate handlers under `src/aither/service/handlers`;
shared request and value validation helpers live in `src/aither/service/utils.lua`.

## Deployment and client modes

Service deployment and SDK transport are independent choices:

| Concern | Options | Meaning |
| --- | --- | --- |
| Service deployment | `VM` (default), `DOCKER` | Run the service as a normal host process, or use the supplied Docker/Compose artifacts. |
| SDK client mode | `SERVICE_ONLY`, `EMBEDDED_ONLY`, `AUTO` | Select HTTP only, the native C Shim only, or prefer the Shim and use HTTP when it is unavailable. |

The host owns the service lifecycle. The Java SDK is a client: it does not
start or stop the service and never invokes Docker or creates containers.
`SERVICE_ONLY` can connect to a service deployed on either a VM or Docker.
Docker/Compose configuration is declarative and must be run by the user.

`AitherServiceDeployment` is a typed, data-only Java builder for host
configuration. It defaults to disabled, `VM`, and port `8080`; selecting
`DOCKER` does not run Docker or generate containers. The host can inspect the
deployment target and use `serviceEnvironment()` when it chooses to launch the
standalone process or apply the supplied Compose file.

The supplied image runs as UID/GID `10001`, uses a digest-pinned Debian base
and timestamped Debian package snapshot, and includes only the runtime OpenSSL
libraries. Compose makes the root filesystem read-only, provides a small
non-executable `/tmp`, drops Linux capabilities, and enables
`no-new-privileges`. Update the base-image digest and snapshot together when
refreshing the container's pinned build inputs.

With the supplied Compose file, `AITHER_SERVICE_PORT` sets both the service's
container listen port and the loopback-published host port; both default to
`8080`.

`AUTO` falls back to HTTP only when starting the embedded Runtime fails with a
`LinkageError` (for example, because the native Shim cannot be loaded) and a
service URI is configured. It does not fall back for unavailable operations or
capabilities, or for provider, model, embedding, and VectorStore errors; those
propagate to the caller without a second request through another transport.

## Local-only networking and storage

The VM service binds to `127.0.0.1` by default. Docker may bind inside its
container, but the supplied Compose configuration publishes the host port on
`127.0.0.1` only. Requests must use a `Host` value of `localhost`,
`127.0.0.1`, or `[::1]` with the exact service port. The service listener
remains plain HTTP and is not intended for direct remote exposure; do not
expose it directly to an untrusted network. Stateless chat routes are available
only when a worker-transport-capable chat provider is configured.

The VM deployment accepts an optional bearer token configured through
`AITHER_SERVICE_TOKEN` or `AITHER_SERVICE_TOKEN_FILE` (set exactly one).
Docker deployment requires one unless `AITHER_SERVICE_ALLOW_NO_AUTH=1` is
explicitly set. The token must be between 32 and 1024 bytes; generate at
least 32 random bytes, for example with `openssl rand -hex 32`, because a
shorter token is rejected at startup. `/healthz` and `/readyz` remain public
for health checks; all other routes require
`Authorization: Bearer <token>` when a token is configured.

Tokens carry scopes. The legacy `AITHER_SERVICE_TOKEN` carries every
scope and stays valid for compatibility; prefer scoped tokens so a
leaked credential reaches only its routes:

| Scope | Routes |
| --- | --- |
| `observe` | `GET /metrics`, `GET /v1/persistence` |
| `data` | `POST /v1/chat`, `POST /v1/chat/stream`, `POST /v1/agent/run`, `POST /v1/embeddings`, `POST /v1/documents/*`, `POST /v1/retrieve` |
| `tools` | chat and agent routes, and additionally required when a request names tools to execute |
| `admin` | `POST /v1/persistence/retry` and future operational routes |

Issue one token per scope with `AITHER_SERVICE_OBSERVE_TOKEN`,
`AITHER_SERVICE_DATA_TOKEN`, `AITHER_SERVICE_TOOLS_TOKEN`, and
`AITHER_SERVICE_ADMIN_TOKEN`, each with the usual `_FILE` form, or
declare `service_tokens = { { token = ..., scopes = { "data" } } }` in
the trusted config module (keep token values in secret files or the
environment, not in the repository). A token with several scopes is
the same value issued under each scope, or one `service_tokens` entry
listing them. A valid token without the route scope receives `403`
with code `insufficient_scope`; a missing or invalid token receives
`401`. With no token configured on loopback, every scope is allowed,
matching the local-trust deployment.
A query string does not change routing or authentication, so probes such as
`/healthz?probe=1` reach the same public route.
The Java service client sends a bearer token only over HTTPS or loopback HTTP.
It supports HTTPS with the JVM's standard certificate and hostname
verification. Supply an `SSLContext` to trust private certificate roots and
optional `SSLParameters` to tune TLS; hostname verification remains enabled.
Bearer tokens are rejected for remote plaintext HTTP endpoints.
The Compose file mounts a Docker secret at `/run/secrets/aither_service_token`.
Set `AITHER_SERVICE_SECRET_FILE` on the host to the path of a file containing
the token; ensure the file is readable by container UID `10001`. Do not put
tokens in the repository or service config module. The Java HTTP client can
send the token with `AitherClient.builder().bearerToken(token)`.

### TLS through a reverse proxy

`deploy/docker/compose.proxy.yaml` adds a Caddy reverse proxy to the base
Compose deployment. Caddy reaches the service over the private Compose network
and explicitly rewrites `Host` to `127.0.0.1:<service-port>`, the loopback
address and exact backend port required by the service. The base Compose file
publishes the backend port on host loopback only; the proxy adds its HTTPS
port. The service requires a file-backed token.

Start the example with:

```bash
docker compose \
  -f deploy/docker/compose.yaml \
  -f deploy/docker/compose.proxy.yaml \
  up --build
```

By default, the proxy is published on `127.0.0.1:8443` and uses Caddy's
internal CA for `localhost`. The Java client can connect to
`https://localhost:8443`; configure its `SSLContext` to trust that CA. For
remote clients, set `AITHER_PROXY_HOST` to the service's DNS name and
`AITHER_PROXY_BIND` to the intended interface, then replace `tls internal` in
`deploy/docker/Caddyfile` with production certificate configuration or
distribute and trust the private CA. Do not publish the backend port beyond
host loopback; keep the service token enabled.

The service writes one request log line with a request ID, a bounded route
label, an HTTP status, and a duration. `AITHER_LOG_FORMAT=json` (the default)
emits JSON; `AITHER_LOG_FORMAT=keyvalue` emits `key=value` fields.

The server keeps one Lua Runtime and VectorStore owner. It yields while reading
slow client connections and while supported chat and embedding providers
perform network I/O, so health requests can progress independently. The default
limit is 128 active requests with 4 native network workers. Requests beyond the
active limit receive `503 service_busy`; the in-memory VectorStore is never
accessed concurrently from worker threads.

The default VectorStore is in memory. Indexed documents are lost when the
service process or container restarts. It retains up to 10,000 unique documents
by default. At capacity, new document IDs are rejected atomically; upserting an
existing ID remains allowed. Set `runtime.vector_store.max_documents` in the
trusted service config module to change the limit. The in-memory store pins its
vector dimension on the first successful upsert; changing to a model with a
different dimension requires rebuilding the store. A persistent VectorStore can
be selected independently through the same trusted config module.

The in-memory store ranks by dot product by default and does not normalize
vectors. Set `runtime.vector_store.similarity = "cosine"` to normalize vectors
on upsert and queries and rank by cosine similarity; zero vectors receive a
score of zero. Equal scores are ordered by document ID. Other VectorStore
providers keep their own similarity behavior.

## HTTP contract

All API requests and responses use JSON and HTTP/1.1. The server closes each
connection after one response. API routes are versioned under `/v1`.

### `GET /healthz`

Returns `200` when the Runtime is started, even while embedding requests are
waiting on provider I/O. This is a liveness check:

```json
{"status":"ok"}
```

### `GET /readyz`

Returns `200` only when the Runtime is running, the embedding provider is
ready, and the configured chat provider (if any) is ready. Probe failures and
configured providers without a readiness probe return `503`; all probes share
an async worker transport and a maximum two-second deadline. Because the
route is public and each call probes the providers, readiness checks are
rate limited globally to a burst of 60 with one refill per second; beyond
that the route returns `429` with `Retry-After: 1` and code
`rate_limited` without probing the providers. `/healthz` is not rate
limited, since it answers from local state only:

```json
{"status":"ready"}
```

Custom embedding and chat providers used by the standalone service should
implement `ready_async(self, options)` and return `true` when ready to accept
their operations. The `options._aither_transport` field must be used for
network I/O. The built-in Ollama chat and embedding providers verify the
configured model with `/api/show`; an absent probe is reported as
`readiness_unavailable`.

### `GET /metrics`

Returns Prometheus text-format counters for requests by normalized route and
status, active requests, and overload rejections. Metrics labels use a fixed
route set; unknown paths are grouped as `unmatched`. This endpoint carries
only fixed HTTP counters: token usage, cost, and trace metrics are not part
of the service surface and belong to the host or an extension consuming
Runtime observability events (see [observability](observability.md)). In loopback VM mode the
endpoint is available without a token unless service authentication is
configured. Externally bound services require a bearer token.

```text
aither_http_requests_total{route="/v1/embeddings",status="200"} 12
aither_chat_operations_total{route="/v1/chat",result="success"} 4
aither_http_in_flight 1
aither_http_rejected_busy_total 0
```

### `GET /v1/persistence`

Returns pending outbox counts and bounded storage usage for configured stores.
Provider error text and credentials are intentionally omitted:

```json
{
  "stores": {
    "vector_store": {
      "pending": 2,
      "failed": 1,
      "oldest_pending_sequence": 8,
      "bytes": 4096,
      "max_bytes": 16777216
    }
  }
}
```

Stores without an outbox are omitted. An empty `stores` object means no
configured store currently exposes outbox status. This route requires
the `observe` scope.

### `POST /v1/persistence/retry`

Triggers one outbox retry pass now instead of waiting for
`AITHER_SERVICE_PERSISTENCE_RETRY_INTERVAL_MS`. Requires the `admin`
scope. The optional body is `{"force":true}` to retry operations
before their backoff is due; unknown fields fail with `400`. The
response carries per-store `attempted`, `delivered`, and `remaining`
counts under `stores`, without provider error text. Stores without an
outbox are omitted.

### `POST /v1/embeddings`

Provide exactly one of `input` or `inputs`. `input` is a non-empty string.
`inputs` is an array of strings and may contain at most 64 items; an empty
array returns an empty result.

Single input:

```json
{"input":"Aither provides a shared AI runtime."}
```

```json
{"embedding":{"model":"example-model","dimensions":3,"vector":[0.1,0.2,0.3]}}
```

### `POST /v1/chat`

Runs one stateless chat request using the chat provider configured by the
service operator. The request supplies the complete message history for that
call; the service does not retain it. Roles are `system`, `user`,
`assistant`, and `tool`. Content is plain text or an array of typed
`text`, `image`, and `audio` parts in the provider-neutral shape from
the [provider guide](providers.md#multimodal-and-reasoning-content);
assistant messages may carry `tool_calls` and tool messages carry
`tool_call_id` with text or structured JSON content. Reasoning parts
are refused with `400` `unsupported_content`: the service neither
replays provider state nor returns reasoning. Requests may contain at
most 128 messages, 256 KiB of aggregate text, and 768 KiB of
aggregate inline media, inside the 1 MiB request body limit. A
provider that cannot represent a part fails with `unsupported_content`
before it is contacted.

```json
{
  "messages": [
    {"role":"system","content":"Be concise."},
    {"role":"user","content":"What is Aither?"}
  ],
  "options": {"temperature":0.2}
}
```

The optional `options` object is restricted to the configured provider's
`service_option_allowlist`. Provider, model, base URL, credentials, and
`_aither_*` keys cannot be selected by the request. Two top-level
fields extend the request:

- `tools`: an array of names of Lua tools the operator registered and
  allowlisted through `runtime.tools.allow` in the trusted service
  config. The Runtime executes named tools in its tool loop and the
  response is the final assistant message. Naming a tool requires the
  `tools` token scope; with no `tools` field no tool is offered to the
  provider. Client-defined tool definitions fail with
  `tool_definitions_unsupported`, an unregistered or unallowlisted name
  with `tool_not_available`, and a host tool with
  `host_tool_unsupported`, because the service has no host dispatch
  channel.
- `response_format` with `type` `json_schema` and a `schema`, plus
  optional `max_repairs` (0 to 8, default 1 here). The provider must
  support structured output, otherwise the request fails with
  `structured_output_unsupported` before the provider is contacted.
  The validated value is returned as `parsed` beside the assistant
  message. Repairs run as further streaming provider calls with a
  repair instruction appended; exhausted repairs fail with `502`
  `invalid_structured_output`. The bundled Ollama provider currently allows `temperature`,
`top_p`, `top_k`, `seed`, `num_predict`, and `stop`. The normalized response
contains the assistant `message` and selected `model`, with `finish_reason` and
`usage` when supplied:

```json
{
  "message":{"role":"assistant","content":"Aither is an embeddable AI runtime."},
  "model":"configured-model",
  "finish_reason":"stop",
  "usage":{"prompt_tokens":12,"completion_tokens":9,"total_tokens":21}
}
```

### `POST /v1/chat/stream`

Accepts the same request shape and limits as `/v1/chat`, except
structured output does not repair while streaming: `max_repairs` must
be 0, and a schema mismatch ends the stream with an `error` event
carrying code `invalid_structured_output`. Returns Server-Sent Events
with `Content-Type: text/event-stream`. Each content delta is an
`event: delta` with a JSON `content` field. Tool execution emits
`event: tool_call_started` and `event: tool_call_finished` with the
call `id`, tool `name`, and on finish `ok` and `error_code`; tool
arguments and results are not sent. Reasoning deltas are not sent. A
successful response ends with one `event: completed` containing the
normalized final response:

```text
event: delta
data: {"content":"Aither is an "}

event: completed
data: {"message":{"role":"assistant","content":"Aither is an embeddable AI runtime."},"model":"configured-model","finish_reason":"stop"}
```

If provider setup fails before the response starts, the service returns a
normal JSON error. A provider failure or deadline after SSE begins is emitted
as a terminal `event: error` with a redacted error object. Closing the response
or disconnecting the client closes the Runtime chat stream and requests
transport cancellation. The same applies to non-streaming `/v1/chat`: when
the client disconnects while the provider call is still in flight, the
service cancels that call (closing the provider socket) instead of waiting
for the response, records the operation as `cancelled` in metrics, and does
not retry it. A client half-close (write side shut down) counts as a
disconnect. The same disconnect contract covers the embedding,
retrieval, document indexing and deletion, and embedding migration
routes: an in-flight provider request is cancelled, synchronous
VectorStore stages are checked at their boundaries, and batches an
indexing or reindexing call already persisted stay persisted.

### `POST /v1/agent/run`

Runs one stateless agent run: the Runtime agent loop over the
streaming provider transport, so provider calls yield on the worker
transport and health checks progress during a run. The request takes
the `/v1/chat` fields plus agent policy: `max_steps` (1 to 32,
default 8), `max_tool_calls` (0 to 64, default the Runtime
`max_tool_steps`), `max_total_tokens`, `max_duration_ms` (1 to
300000, never extending the configured total timeout), and
`tool_retries` mapping a named tool to 0 to 10 retries. Structured
output repairs default to 1 as in `/v1/chat`. A batch that does not
fit the remaining tool budget executes nothing, tool failures return
to the model as structured errors, and a token budget fails
explicitly when the provider does not report usage.

The response is the terminal result, always with HTTP `200` once the
run starts:

```json
{
  "stop_reason":"completed",
  "steps":2,
  "tool_calls":1,
  "tool_events":[
    {"type":"tool_call_started","step":1,"id":"call-1","name":"get_time","attempt":1},
    {"type":"tool_call_finished","step":1,"id":"call-1","name":"get_time","attempt":1,"ok":true}
  ],
  "usage":{"prompt_tokens":4,"completion_tokens":2,"total_tokens":6},
  "response":{"message":{"role":"assistant","content":"12:00 UTC"},"model":"configured-model","finish_reason":"stop"}
}
```

Stop reasons are the Runtime set: `completed`, `max_steps`,
`tool_budget_exhausted`, `token_budget_exhausted`,
`deadline_exceeded`, `cancelled`, and `provider_error`, with an
`error` object whose provider detail is redacted like the chat
routes. This surface is deliberately narrower than the embedded
agent loop: only operator-allowlisted Lua tools named by the request
execute (under the `tools` scope), and there is no Aitheron history,
no approval channel, no host tool dispatch, no `on_event` callback,
no agent stream, and no transcript or tool results in the response.
Naming `approval` or `on_event` fails with `400`
`unsupported_agent_option` instead of being ignored. Client
disconnect cancels the run like the chat routes.

Batch input:

```json
{"inputs":["first text","second text"]}
```

```json
{"embeddings":[
  {"model":"example-model","dimensions":3,"vector":[0.1,0.2,0.3]},
  {"model":"example-model","dimensions":3,"vector":[0.4,0.5,0.6]}
]}
```

Batch results preserve input order. A failure in any item fails the whole
request.

### `POST /v1/documents/index`

Accepts up to 64 documents. Each document has a non-empty `id`, non-empty
`text`, and optional object-valued `metadata`. Metadata keys starting with
`aither_` are reserved for the Runtime; sending one fails with `400`
`invalid_request`.

```json
{"documents":[
  {"id":"doc-1","text":"Aither provides a shared AI runtime.","metadata":{"source":"guide"}}
]}
```

An optional `options` object enables chunking and bounded embedding
batches: `{"options":{"chunking":{"max_chars":1000,"overlap_chars":100},
"embedding_batch_size":32}}`. Unknown or invalid options fail with `400`;
chunked indexing requires a VectorStore with `delete_matching` support and
returns the number of indexed chunks.

```json
{"indexed":1}
```

### `POST /v1/documents/delete`

Deletes documents by ID from the configured VectorStore. Requests accept up to
64 unique, non-empty IDs. The returned count is the number of deletions
confirmed by the store; stores that defer deletion may report zero until it is
confirmed.

```json
{"ids":["doc-1","doc-2"]}
```

```json
{"deleted":2}
```

### `POST /v1/documents/embedding-index-status` and `POST /v1/documents/reindex`

After an embedding model change, stored entries keep the old model and
search stops matching them. The status endpoint reports how many entries
are current and how many are stale, grouped by old model; the reindex
endpoint re-embeds stale entries in place from their stored text and
metadata. Both accept an optional `options` object with `batch_size`
(capped at the service batch limit, 64 by default), and `model` plus
`dimensions` as an assertion verified against the embedding provider:

```json
{"options":{"batch_size":64}}
```

```json
{"model":"example-model","dimensions":3,"total":10,"matching":4,"stale":6,
 "tombstones":2,
 "stale_models":[{"model":"old-model","dimensions":3,"count":6}],
 "target_accepts_dimensions":true}
```

```json
{"model":"example-model","dimensions":3,"scanned":10,"reindexed":6,
 "skipped_matching":4,"skipped_tombstoned":0,"deleted_stale":0}
```

Migration from a source store is not exposed over HTTP, because a source
configuration carries credentials and module paths; use the embedded
Runtime for a dimension change that needs a new table or collection. A
reindex into a fixed-dimension store with other dimensions fails with
`409` `vector_dimension_mismatch` and guidance instead of writing partial
batches. Scanning a PostgreSQL table or Qdrant collection that does not
exist fails explicitly; the scan never creates it.

### `POST /v1/documents/prune-tombstones`

Prunes tombstones older than the configured store retention window
(`tombstone_retention_seconds`, default 30 days; built-in stores also
prune automatically on writes). An optional `options` object overrides
the window for this call with `retention_seconds` (zero prunes every
timestamped tombstone) and may pin `now_epoch_seconds`. Tombstones
recorded before timestamps existed gain a deletion time and count as
`backfilled` instead of being dropped. A store without tombstone
pruning fails with `400` `tombstone_prune_unsupported`.

```json
{"options":{"retention_seconds":2592000}}
```

```json
{"pruned":2,"backfilled":0}
```

### `POST /v1/retrieve`

Accepts a non-empty `query` and a `limit` integer from 1 to 100. An optional
`filter` object restricts results by metadata equality (string, finite
number, or boolean values); invalid filters fail with `400`, and a store
without metadata-filter support fails explicitly with
`metadata_filter_unsupported` instead of ignoring the filter. An optional
finite `min_score` keeps only results scoring at least that much in the
store's own score scale (inclusive); a store without declared min-score
support fails with `400` `min_score_unsupported`. Unknown fields are
rejected with `400` instead of being ignored. A query whose
embedding dimensions do not match the store fails with `409`
`vector_dimension_mismatch`, naming the status and reindex endpoints as
the repair path after an embedding model change. Results retain
the configured VectorStore's relevance order and include the document metadata
and adapter-defined score.

```json
{"query":"What does Aither provide?","limit":5,"filter":{"source":"guide"},"min_score":0.5}
```

```json
{"results":[
  {"document":{"id":"doc-1","text":"Aither provides a shared AI runtime.","metadata":{"source":"guide"}},"score":0.91}
]}
```

### Errors and limits

Errors use this JSON shape:

```json
{"error":{"code":"invalid_request","message":"..."}}
```

The service responds with `400` for malformed JSON, invalid fields, or an
untrusted `Host`; `401` for a missing or invalid bearer token when
authentication is enabled; `403` with code `insufficient_scope` for a
valid token without the route scope; `404` for unknown routes; `405` for unsupported
methods; `408` when reading headers or a request body times out or a provider
operation exceeds its deadline; `409` when indexed embeddings do not match a
fixed-dimension VectorStore, the in-memory store has reached its document
capacity, or an embedding migration cannot proceed as configured; `413` when the request body exceeds 1 MiB; `415` for a
non-JSON content type; `431` when request headers exceed 16 KiB; `502` for chat
or embedding-provider errors; `503` when a provider is unavailable, readiness
fails, a worker queue is full, or the active request limit is reached; and
`500` for Runtime or VectorStore failures. Internal error responses contain a
generic message and a `request_id`; chat prompts, responses, and provider error
details are not written to the service log. Responses include the same
`X-Request-ID` header for correlation. Streaming provider errors after the SSE
response starts use a terminal `error` event instead of an HTTP error status. The
default total request timeout is 30 seconds. Headers have a separate 5-second
timeout by default; the total timeout still bounds the complete request. The
service admits up to 128 requests by default while keeping provider work on a
bounded worker pool. When that limit is reached, two short-lived admission
slots are reserved for `GET /healthz` and `GET /readyz`; other requests are
rejected with `503`. Overload responses do not wait to drain the request body.
The listener backlog defaults to `512` pending connections. Oversized batches
and result limits are rejected as `400`.

An in-memory capacity rejection uses the error code
`vector_store_capacity_exceeded`; the rejected batch does not partially update
the store.

## Configuration and lifecycle

`AITHER_SERVICE_DEPLOYMENT` defaults to `VM`. The VM service binds to
`127.0.0.1` and port `8080`; `AITHER_SERVICE_HOST` can select `127.0.0.1` or
`::1`, but not a wildcard address. The Docker image sets deployment to
`DOCKER` and binds to `0.0.0.0` only inside the container; Compose publishes
the host port on loopback.

The standalone service does not select an embedding model. Set
`AITHER_EMBEDDING_MODEL` explicitly to the model chosen by the host/operator.
When using the bundled Ollama provider, `AITHER_EMBEDDING_PROVIDER` defaults
to `ollama` and `AITHER_EMBEDDING_BASE_URL` defaults to
`http://127.0.0.1:11434`. These select the provider implementation and endpoint,
not a model. Configure `AITHER_EMBEDDING_API_KEY` or
`AITHER_EMBEDDING_API_KEY_FILE` for Ollama Cloud; setting both is an error.
The file form reads the secret from the named file and removes trailing newline
characters. An HTTPS base URL defaults the Ollama provider to cloud mode when
`mode` is not explicitly configured, and cloud mode requires an API key. Set
`AITHER_SERVICE_OPERATION_TIMEOUT_SECONDS` (default `30`) to configure
Runtime operations.

Set `AITHER_EMBEDDING_PROVIDER=openai` to use OpenAI embeddings. Its base URL
defaults to `https://api.openai.com/v1`; provide `AITHER_EMBEDDING_API_KEY` or
`AITHER_EMBEDDING_API_KEY_FILE`. The provider uses the OpenAI Embeddings API
and reorders batch results to match the input order. Set
`AITHER_EMBEDDING_PROVIDER=openai_compatible` with
`AITHER_EMBEDDING_BASE_URL` pointing at a compatible server (for example a
local llama.cpp or vLLM endpoint) to use its Embeddings API instead; the API
key is optional there and readiness checks the server's `GET /models` list.
See [providers](providers.md#openai-compatible) for the response shapes the
compatible adapter accepts.

Chat is optional. Set `AITHER_CHAT_MODEL` to enable it. When set,
`AITHER_CHAT_PROVIDER` defaults to `ollama` and `AITHER_CHAT_BASE_URL` defaults
to `http://127.0.0.1:11434`; these select the provider and endpoint, not the
model. Configure `AITHER_CHAT_API_KEY` or `AITHER_CHAT_API_KEY_FILE` for
providers that require a key; setting both is an error. `AITHER_CHAT_MODULE`
selects a trusted custom provider module when using a custom provider name.
An HTTPS base URL defaults the bundled Ollama provider to cloud mode when
`mode` is not explicitly configured. The chat and embedding providers may be
configured independently.

Set `AITHER_CHAT_PROVIDER=openai` to use OpenAI chat. Its base URL defaults to
`https://api.openai.com/v1`; provide `AITHER_CHAT_API_KEY` or
`AITHER_CHAT_API_KEY_FILE`. The provider uses the Responses API for text chat,
streaming, function tools, and JSON Schema output. Multimodal chat and
OpenAI-hosted built-in tools are not currently exposed by the Runtime adapter.

Set `AITHER_CHAT_PROVIDER=anthropic` to use Anthropic chat. Its base URL
defaults to `https://api.anthropic.com`; the same chat API key settings apply.
The Messages adapter uses API version `2026-10-21`, defaults to 1024 output
tokens, and supports streaming, Runtime function tools, and JSON Schema output
for models that support it. The API version no longer accepts `temperature`,
`top_p`, or `top_k`; those options are rejected rather than ignored.

The service also reads `AITHER_SERVICE_PORT`,
`AITHER_SERVICE_BACKLOG` (default `512`, maximum `1024`),
`AITHER_SERVICE_REQUEST_TIMEOUT_MS` (default `30000`),
`AITHER_SERVICE_HEADER_TIMEOUT_MS` (default `5000`),
`AITHER_SERVICE_MAX_REQUEST_BYTES` (maximum `1048576`),
`AITHER_SERVICE_MAX_BATCH_SIZE` (maximum `64`), and
`AITHER_SERVICE_MAX_RESULTS` (maximum `100`),
`AITHER_SERVICE_MAX_CONCURRENT_REQUESTS` (default `128`),
`AITHER_SERVICE_WORKER_COUNT` (default `4`, no greater than the active request
limit), and `AITHER_SERVICE_PERSISTENCE_RETRY_INTERVAL_MS` (default `1000`,
between `100` and `60000`). `AITHER_LOG_FORMAT` accepts `json` (default) or
`keyvalue`. A trusted Lua configuration module can be selected with
`AITHER_SERVICE_CONFIG`; it must return a table with deployment, host, port,
and Runtime settings. Nested settings override the defaults while preserving
unspecified Runtime/provider values. Unknown service, Runtime, and concurrency
keys are rejected; provider-specific options under `runtime.chat`,
`runtime.embedding`, `runtime.vector_store`, and `runtime.session_store` are
preserved. This allows the host to configure
`runtime.session_store` and `runtime.vector_store` independently, including
the first-party PostgreSQL and Qdrant adapters. If no
VectorStore is provided, the service uses the built-in in-memory implementation.
Optional Lua extensions can be configured at the top level with the same
`load_extensions` options used by the Runtime. Failures are reported to stderr
and do not prevent independent extensions from loading:

```lua
return {
    extensions = {
        sources = {
            { type = "local", path = "/var/lib/aither/extensions" },
            { type = "luarocks", tree = "/var/lib/aither/rocks" }
        },
        enabled = { "com.acme.search" }
    },
    runtime = {
        embedding = { provider = "ollama", model = "nomic-embed-text" }
    }
}
```

LuaRocks is not invoked by the service at runtime. Install packages into the
tree during deployment; the service loads them with its embedded Lua Runtime.
The core's built-in providers remain in core and do not require extension
packages.
The service's current HTTP routes use the VectorStore for document indexing and
retrieval. SessionStore is passed to the Runtime, but the current standalone
HTTP API does not expose Aitheron/session operations; hosts that manage
Aitherons through Runtime APIs can use `runtime.session_store` independently.
There is no admin, init, or extension hot-load route: loading an
extension over HTTP is remote code execution by design and stays
behind a separate design pass with its own admin credential and audit
logging, tracked in issue #206. The `admin` scope above is the
credential boundary that design will build on; it currently covers
only the persistence retry.
Connection options and credentials belong in host-managed environment
variables or secret files, never in the repository or logs.

For the service bearer token, set exactly one of `AITHER_SERVICE_TOKEN` or
`AITHER_SERVICE_TOKEN_FILE`, or issue scoped tokens as described under
local-only networking. To let chat and agent requests execute tools,
register the tools through an extension and allowlist them in the
trusted config module with `runtime = { tools = { allow = { "get_time" } } }`;
only `allow` is accepted, because host tools need an SDK dispatch
channel. A request still has to name a tool and carry the `tools`
scope before anything executes. Every token must be between 32 and 1024 bytes. A token file may end with a newline. In Docker,
the token is mandatory unless `AITHER_SERVICE_ALLOW_NO_AUTH=1` is explicitly
set; Compose uses a file-backed Docker secret:

```powershell
$env:AITHER_SERVICE_SECRET_FILE = "C:\secure\aither-service-token"
docker compose -f deploy/docker/compose.yaml up
```

Keep the token file outside the repository and readable by UID `10001` in the
container. Prefer the file option over putting the token value directly in an
environment variable.

For example, the service can use PostgreSQL for sessions and Qdrant for vectors:

```lua
local function required_environment(name)
    local value = os.getenv(name)
    if value == nil or value == "" then
        error(name .. " must be configured")
    end
    return value
end

return {
    runtime = {
        session_store = {
            provider = "postgres",
            host = required_environment("AITHER_PG_HOST"),
            database = required_environment("AITHER_PG_DATABASE"),
            user = required_environment("AITHER_PG_USER"),
            password = required_environment("AITHER_PG_PASSWORD"),
            ssl = true
        },
        vector_store = {
            provider = "qdrant",
            base_url = required_environment("AITHER_QDRANT_URL"),
            api_key = os.getenv("AITHER_QDRANT_API_KEY"),
            collection = "knowledge",
            dimensions = 768
        }
    }
}
```

`write_policy` defaults to `fail_fast` independently for each store. To enable
the durable local outbox, set `write_policy = "outbox"` and configure its state
file under a protected, writable directory. The service retries due operations
on its event loop at the configured interval when no HTTP request is active.
`GET /v1/persistence` reports pending counts and storage usage without
returning provider error strings or credentials. Vector search always goes to
the remote store; pending vectors are not served from the outbox. In Docker
Compose, `/var/lib/aither` is backed by a named volume so configured outbox
files survive container restarts. Mount a trusted config module read-only and
set `AITHER_SERVICE_CONFIG` to its container path:

```yaml
services:
  aither-service:
    environment:
      AITHER_SERVICE_CONFIG: /run/aither/service-config.lua
    volumes:
      - ./service-config.lua:/run/aither/service-config.lua:ro
```

The config module is executable Lua and must only be supplied by a trusted
operator. If no config module is set, the service retains its default in-memory
VectorStore.

Embedding providers used by the standalone service must set
`supports_worker_transport = true` and implement `embed_async`; they may also
implement `embed_many_async` to handle batches in one request. These methods
receive the service's transport in `options._aither_transport` and must use it
for network I/O so the Lua Runtime can continue serving other requests.
Synchronous-only custom providers remain usable through the embedded Runtime
API, but the standalone service rejects them at startup rather than silently
blocking its event loop.

When chat is configured, a custom chat provider must set
`supports_worker_transport = true` and implement `chat_stream(messages,
options)` using the supplied `options._aither_transport` for network I/O. It
may declare allowed client generation options in
`service_option_allowlist = { option_name = true }`; the request's `options`
object is passed to the provider as `options.options`. A custom provider may
also implement `ready_async(self, options)` for `/readyz`. Providers that do
not support worker-transport streaming are rejected at service startup rather
than being called synchronously on the Runtime owner thread.

The host starts the Runtime before accepting requests. On shutdown it stops
admitting new work, drains active requests for up to the configured request
timeout, and then stops the Runtime. A startup failure is reported to standard
error and the process exits without reporting readiness.

After configuring a model and building the native runtime, start the VM service
from the repository root. This example model name is illustrative:

```powershell
$env:AITHER_EMBEDDING_MODEL = "nomic-embed-text:latest"
lua .\scripts\aither-service.lua
```

The host can stop the VM process with `Ctrl+C` or `SIGTERM`. To use the
published Docker image, set `AITHER_EMBEDDING_MODEL` and run:

```powershell
docker compose -f deploy/docker/compose.yaml pull
docker compose -f deploy/docker/compose.yaml up
```

The Compose file defaults to `watashi00/aither:latest`; override it with
`AITHER_SERVICE_IMAGE` to select a version, for example
`watashi00/aither:0.1.0`. To build the image from the checked-out source instead,
run `docker compose -f deploy/docker/compose.yaml up --build`. Compose publishes
the host port only on `127.0.0.1`; Docker is not invoked by the SDK.

Git tags matching `v*.*.*` publish the `watashi00/aither` image with semantic
version tags (for example `0.1.0`, `0.1`, `0`) and `latest` for stable
releases. The GitHub repository must define the Actions secrets
`DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`; use a Docker Hub access token with
permission to push to the repository.
