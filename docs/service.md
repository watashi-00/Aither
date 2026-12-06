# Standalone HTTP service

The standalone service exposes the existing Aither Runtime over local HTTP.
Its request handling and routes are implemented in Lua. The existing native
transport provides the small TCP listen/accept primitive required by Lua; no
additional Lua socket package is required.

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

`AUTO` may fall back to HTTP only when the native Shim is unavailable or does
not provide the requested capability. Provider, model, embedding, and
VectorStore operation errors are returned to the caller and must not trigger a
second request through another transport.

## Local-only networking and storage

The VM service binds to `127.0.0.1` by default. Docker may bind inside its
container, but the supplied Compose configuration publishes the host port on
bom,`127.0.0.1` only. Requests must use a `Host` value of `localhost`,
`127.0.0.1`, or `[::1]` with the exact service port. M2 does not provide TLS,
authentication, remote exposure, or a chat endpoint; do not expose the service
directly to an untrusted network.

The server keeps one Lua Runtime and VectorStore owner. It yields while reading
slow client connections and while supported embedding providers perform
network I/O, so health requests can progress independently. The default limit
is 16 active requests with 4 native network workers. Requests beyond the
active limit receive `503 service_busy`; the in-memory VectorStore is never
accessed concurrently from worker threads.

The default VectorStore is in memory. Indexed documents are lost when the
service process or container restarts. A persistent store is not included.
It retains up to 10,000 unique documents by default. At capacity, new document
IDs are rejected atomically; upserting an existing ID remains allowed. Set
`runtime.vector_store.max_documents` in the trusted service config module to
change the limit. The in-memory store pins its vector dimension on the first
successful upsert; changing to a model with a different dimension requires
rebuilding the store.

The in-memory store ranks by dot product and does not normalize vectors.
Returned scores are dot products, not cosine similarity, unless the embedding
provider returns normalized vectors.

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

Returns `200` only when the Runtime is running and the embedding provider's
readiness probe succeeds. Probe failures and providers without a readiness
probe return `503`; probes use the async worker transport and a maximum
two-second deadline:

```json
{"status":"ready"}
```

Custom embedding providers used by the standalone service should implement
`ready_async(self, options)` and return `true` when they can accept embedding
requests. The `options._aither_transport` field must be used for network I/O.
An absent probe is reported as `readiness_unavailable`.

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
`text`, and optional object-valued `metadata`.

```json
{"documents":[
  {"id":"doc-1","text":"Aither provides a shared AI runtime.","metadata":{"source":"guide"}}
]}
```

```json
{"indexed":1}
```

### `POST /v1/retrieve`

Accepts a non-empty `query` and a `limit` integer from 1 to 100. Results retain
the configured VectorStore's relevance order and include the document metadata
and adapter-defined score.

```json
{"query":"What does Aither provide?","limit":5}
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
untrusted `Host`; `404` for unknown routes; `405` for unsupported methods;
`408` when reading a request times out; `409` when indexed embeddings do not
match the VectorStore's existing dimensions or the in-memory store has reached
its document capacity; `413` when the request body exceeds 1 MiB; `415` for a
non-JSON content type; `431` when request headers
exceed 16 KiB; `502` for embedding-provider errors; `503` when the provider is
unavailable, readiness fails, or the active request limit is reached; and
`500` for Runtime or VectorStore failures. Internal error responses contain a
generic message and a `request_id`; detailed errors are written to the service
log. Responses include the same `X-Request-ID` header for correlation. The
default per-request timeout is 30 seconds. Oversized batches and result limits
are rejected as `400`.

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
not a model. Set
`AITHER_SERVICE_OPERATION_TIMEOUT_SECONDS` (default `30`) to configure
Runtime operations.

The service also reads `AITHER_SERVICE_PORT`,
`AITHER_SERVICE_REQUEST_TIMEOUT_MS` (default `30000`),
`AITHER_SERVICE_MAX_REQUEST_BYTES` (maximum `1048576`),
`AITHER_SERVICE_MAX_BATCH_SIZE` (maximum `64`), and
`AITHER_SERVICE_MAX_RESULTS` (maximum `100`),
`AITHER_SERVICE_MAX_CONCURRENT_REQUESTS` (default `16`), and
`AITHER_SERVICE_WORKER_COUNT` (default `4`, no greater than the active request
limit). A trusted Lua configuration module can be selected with
`AITHER_SERVICE_CONFIG`; it must return a table with deployment, host, port,
and Runtime settings. Nested settings override the defaults while preserving
unspecified Runtime/provider values. This allows the host to configure a
custom embedding provider and VectorStore. If no VectorStore is provided, the
service uses the built-in in-memory implementation. Its `max_documents` option
sets the number of unique document IDs it retains; existing IDs can still be
updated when the store is full.

Embedding providers used by the standalone service must set
`supports_worker_transport = true` and implement `embed_async`; they may also
implement `embed_many_async` to handle batches in one request. These methods
receive the service's transport in `options._aither_transport` and must use it
for network I/O so the Lua Runtime can continue serving other requests.
Synchronous-only custom providers remain usable through the embedded Runtime
API, but the standalone service rejects them at startup rather than silently
blocking its event loop.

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
