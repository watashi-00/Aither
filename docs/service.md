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
`127.0.0.1` only. M2 does not provide TLS, authentication, remote exposure, or
a chat endpoint; do not expose the service directly to an untrusted network.

The default VectorStore is in memory. Indexed documents are lost when the
service process or container restarts. A persistent store is not included.

## HTTP contract

All API requests and responses use JSON and HTTP/1.1. The server closes each
connection after one response. API routes are versioned under `/v1`.

### `GET /healthz`

Returns `200` when the Runtime is started:

```json
{"status":"ok"}
```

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

The service responds with `400` for malformed JSON or invalid fields, `404`
for unknown routes, `405` for unsupported methods, `408` when reading a request
times out, `413` when the request body exceeds 1 MiB, `415` for a non-JSON
content type, `431` when request headers exceed 16 KiB, and `500` for Runtime,
provider, or VectorStore failures. The default per-request timeout is 30
seconds. Oversized batches and result limits are rejected as `400`.

## Configuration and lifecycle

`AITHER_SERVICE_DEPLOYMENT` defaults to `VM`. The VM service binds to
`127.0.0.1` and port `8080`; `AITHER_SERVICE_HOST` can select `127.0.0.1` or
`::1`, but not a wildcard address. The Docker image sets deployment to
`DOCKER` and binds to `0.0.0.0` only inside the container; Compose publishes
the host port on loopback.

Configure the default Ollama embedding provider with `AITHER_EMBEDDING_MODEL`; optionally set
`AITHER_EMBEDDING_BASE_URL` (default `http://127.0.0.1:11434`) and
`AITHER_EMBEDDING_PROVIDER` (default `ollama`). Set
`AITHER_SERVICE_OPERATION_TIMEOUT_SECONDS` (default `30`) to configure
Runtime operations.

The service also reads `AITHER_SERVICE_PORT`,
`AITHER_SERVICE_REQUEST_TIMEOUT_MS` (default `30000`),
`AITHER_SERVICE_MAX_REQUEST_BYTES` (maximum `1048576`),
`AITHER_SERVICE_MAX_BATCH_SIZE` (maximum `64`), and
`AITHER_SERVICE_MAX_RESULTS` (maximum `100`). A trusted Lua configuration
module can be selected with `AITHER_SERVICE_CONFIG`; it must return a table
with deployment, host, port, and Runtime settings. This allows the host to
configure a custom embedding provider and VectorStore. If no VectorStore is
provided, the service uses the built-in in-memory implementation.

The host starts the Runtime before accepting requests and stops it during
graceful shutdown. A startup failure is reported to standard error and the
process exits without reporting readiness.

After building the native runtime, start the default VM process from the
repository root:

```powershell
$env:AITHER_EMBEDDING_MODEL = "nomic-embed-text:latest"
lua .\scripts\aither-service.lua
```

The host can stop the VM process with `Ctrl+C` or `SIGTERM`. To use the
optional Docker deployment, set `AITHER_EMBEDDING_MODEL` and run
`docker compose -f deploy/docker/compose.yaml up --build`. Compose publishes
the host port only on `127.0.0.1`; Docker is not invoked by the SDK.
