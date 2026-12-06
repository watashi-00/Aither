# Production Hardening Plan and Handoff

Updated: 2026-12-06

This file is the durable handoff for the two code reviews shared in this session.
Update the checkboxes and current branch/commit after each completed stage so
another contributor can resume without relying on chat history.

## Objective

Verify and address the reported production-readiness issues across the native
transport, Lua Runtime and standalone service, Java SDK/JNI, storage/history,
Docker deployment, documentation, tests, and CI. Preserve the existing
uncommitted work, organize changes into commits and stacked topic branches, and
do not merge anything into `main` or push without explicit approval.

## Decisions approved by the user

- Use **stacked branches**: each follow-up branch is based on the preceding
  topic branch, never directly merged into `main` as part of this work.
- Reproduce/classify findings first. Fix confirmed issues; document findings
  that cannot be reproduced or verified in this environment.
- Implement native TLS support for HTTPS/Ollama Cloud; assess and validate the
  OpenSSL dependency on supported platforms.
- Remove deprecated `Agent`/`agent_*` compatibility aliases before the API
  stabilizes at 1.0.
- Keep `/healthz` as liveness and add `/readyz` for provider readiness.
- The in-memory VectorStore default capacity is **10,000 documents**, and
  Aitheron history defaults to **100 turns**. Both limits must be configurable.
- When the memory store is full, reject new IDs atomically but allow updates to
  existing IDs. Aitheron history keeps the newest complete turns and evicts the
  oldest only after a successful response.
- Split the Java HTTP client/Jackson dependency into an optional module/artifact.

## Current checkpoint

- The work started at `1217af5` (M2 merge) on `refactor/m2-design-cleanup`.
  The service foundation is committed as `3424147`.
- The stack continues through `fix/storage-and-history-bounds`, based on
  `refactor/java-client-modules`, then `fix/service-readiness-and-errors` and
  `fix/runtime-deadline-and-lifecycle`,
  `feat/native-tls`, `fix/http-transport-reliability`, and the refactor branch.
  The service branch contains runtime lifecycle commits `b34ee5f`, `42ca031`,
  and `926dd1a`, and service commits `57c5d28` and `7d38d68`. The Java branch
  contains alias removal `a0ec9db`, lifecycle synchronization `6db7fd8`,
  optional HTTP module split `55181f5`, and the docs checkpoint `88aa7d7`.
- Storage/history fixes are committed on `fix/storage-and-history-bounds` as
  `47f1641`, with handoff checkpoint `09ecf7a`. The full Lua test suite,
  worker-pool integration, service-process test, Maven reactor build, Java
  HTTP-client smoke, and JNI smoke passed.
- The preceding branch `hardening/docker-and-native-ci`, based on
  `fix/storage-and-history-bounds`, contains native CTest coverage (`1c0e78e`),
  hardened Docker runtime and Compose configuration (`238424f`), and Linux
  sanitizer/Docker CI (`576d390`).
- Its initial validation passed: Windows CTest (2/2), Compose/workflow checks,
  Docker image build, and the read-only/non-root container API smoke test.
  Linux sanitizers, pinned manylinux packaging, and full CI were pending then;
  the later run below passed them.
- Active branch: `refactor/java-sdk-api-packages`, stacked on
  `refactor/java-runtime-types`. The user approved source-breaking Java API
  extraction and package reorganization. The preceding branch contains
  `499e4d8` (top-level Java API types and opaque cancellation handles),
  `4ff5671` (portable VS Code/CMake Lua configuration), and `053aec5`
  (manylinux OpenSSL linkage/dependency fixes).
- Validation inherited from the preceding branch: native build/CTest passed
  (2/2); fresh CMake configuration auto-detected the vendored Windows Lua SDK
  without platform-specific VS Code settings. All Lua tests, worker-pool
  integration, service-process integration, and native TLS integration passed
  (one platform-specific TLS test skipped).
- Current Java API package branch validation: Maven reactor `clean install`,
  Java examples compilation, JNI boundary smoke, and HTTP-client smoke passed
  after rebuilding the native DLLs.
- GitHub Actions run [47672562022](https://github.com/watashi-00/Aither/actions/runs/47672562022)
  completed successfully: pinned manylinux2014 native build/CTest, Lua runtime
  and TLS integration, Docker image/runtime smoke, ASan/UBSan, TSan, and Java
  compatibility/smoke tests on JDK 17, 21, and 25 all passed. Follow-up run
  [47673256458](https://github.com/watashi-00/Aither/actions/runs/47673256458)
  also completed successfully after TSan became blocking. Local TSan remains
  unable to start in this Docker host (`unexpected memory mapping`).
- The pinned manylinux2014 C core compiled against glibc 2.17 and CTest passed
  (2/2) with the static OpenSSL triplet. Static linking avoids runtime
  `libssl.so`/`libcrypto.so` files in the Java JAR. The workflows install Perl
  `Time::Piece` and no longer depend on a dynamic OpenSSL triplet or CentOS
  mirrors for the OpenSSL runtime. A later retry only hit the old dynamic
  package-manager path; dynamic bundling was removed.
- Docker Hub release publishing is configured in `e8bd8f8` for `watashi00/aither`
  and triggers on version tags. The existing `v0.1.0` GitHub release predates
  this workflow; no Docker image for the current MVP branch has been published.
  The Docker workflow is not yet on the default branch.
- The `v0.1.0` Java release validation jobs passed, but the Maven Central
  publish job was canceled. `aither-sdk:0.1.0` is available from Maven Central;
  `aither-service-client:0.1.0` is not. Do not retry the existing version.
- `refactor/java-runtime-types` is pushed to `origin` and its CI passed. The
  current `refactor/java-sdk-api-packages` branch is local and has not been
  pushed or merged. The user approved pushing it, opening a PR, merging after
  green CI, and publishing a new `v0.2.0` release.
- The first `service_http_test.lua` run had a transient fake-provider
  connection-refused failure; the immediate isolated rerun and subsequent full
  Lua rerun passed. The first TLS integration invocation lacked an OpenSSL CLI;
  rerunning with the existing vcpkg OpenSSL executable passed.
- Do not modify the stale local `main`; do not merge this branch.

### Live local Ollama validation

- Ollama `0.40.19` was reachable on `127.0.0.1:11434`; tested models were
  `nomic-embed-text:latest`, `qwen3.5:4b`, and `llama3.2:latest`.
- `nomic-embed-text` returned finite 768-dimensional vectors. Repeated identical
  inputs had cosine similarity `1.0`; sampled vector L2 norms were `1.0`, so
  the VectorStore's dot-product scores match cosine similarity for these
  outputs. A four-text initial batch took 3.9 s.
- The VM service ran on an ephemeral loopback port. `/healthz` and `/readyz`
  returned 200. Indexing a controlled seven-document corpus took 13.36 s.
  Five known-answer queries all ranked the expected document first (5/5).
  An unrelated query still returned a nearest document (score `0.3607`, versus
  `0.6162` for a relevant query); retrieval has no relevance threshold, so a
  caller must handle low-confidence context.
- Two independent clients each submitted a two-text embedding batch
  simultaneously. Both returned HTTP 200 with two 768-dimensional results in
  2.71/2.72 s; `/healthz` remained responsive and returned 200 in 47 ms.
- Retrieved context was passed manually to Ollama chat because the standalone
  Aither service has no chat route. `llama3.2:latest` answered the supported
  restart question correctly and abstained on an unsupported image-digest
  question. `qwen3.5:4b` initially used a 100-token generation budget for
  thinking and returned empty `content`; setting Ollama's `think: false`
  produced the correct answer and the expected abstention.
- The local image `aither-service:dockerhub-release-check` also passed a live
  Docker test: `/healthz`, `/readyz`, and a 768-dimensional embedding request
  succeeded through `host.docker.internal`. The container ran as UID/GID
  `10001:10001` with a read-only root filesystem and was stopped after testing.
- A second retrieval evaluation indexed 10 factual chunks from
  `docs/service.md` and used 10 paraphrased questions. `nomic-embed-text`
  ranked the expected chunk first for all 10 (Recall@3 10/10, MRR 1.0);
  indexing took 1.85 s and warm retrieval took 14-76 ms. These are curated
  questions against project documentation, not an independent user corpus.
- Compared three embedding models through the actual loopback VM service using
  12 curated passages from Aither docs and 24 manually labeled questions (12
  English, 12 Portuguese), with serial requests and the memory store's actual
  dot-product ranking:

  | Model | Dimensions | Top-1 | Recall@3 | MRR@3 | Warm query median |
  | --- | ---: | ---: | ---: | ---: | ---: |
  | `nomic-embed-text:latest` | 768 | 16/24 | 22/24 | 0.7847 | 31.1 ms |
  | `embeddinggemma:latest` | 768 | 22/24 | 24/24 | 0.9583 | 30.9 ms |
  | `bge-m3:latest` | 1024 | 20/24 | 24/24 | 0.9097 | 46.0 ms |

  Indexing the 12 passages after warmup took 320/323/286 ms respectively.
  Sampled vectors were finite and had L2 norm 1.0. EmbeddingGemma led this
  small curated set. These are evaluation results only: hosts and standalone
  service configuration explicitly select models; Aither has no model default.
  Rebuild the index when changing models, even when dimensions match.
- The Aither Ollama provider sends raw text and has no separate query/document
  prefixes. Official [Nomic](https://huggingface.co/nomic-ai/nomic-embed-text-v1.5)
  and [EmbeddingGemma](https://gemma.ai/models/embeddinggemma/model-card-v1/)
  guidance recommends task-specific prefixes. A separate direct-Ollama
  diagnostic using those prefixes and the same dot-product ranking scored
  Nomic at Top-1 17/24, Recall@3 22/24, MRR@3 0.7847, and EmbeddingGemma at
  20/24, 24/24, 0.9028. Prefix handling did not improve this sample; these
  diagnostic results are not the current Aither provider path.
- Models were downloaded sequentially and loaded one at a time on the
  GeForce RTX 4050 (6,141 MiB). Global GPU memory usage was about 1,291-1,393
  MiB at baseline and at most 2,036 MiB in sampled snapshots while a model was
  loaded; Ollama reported each model entirely on GPU. After each explicit
  unload, `ollama ps` was empty and GPU memory returned to baseline. No chat
  models or existing containers were changed.
- RAG generation with the retrieved concurrency passage was correct in both
  `qwen3.5:4b` (`think: false`) and `llama3.2:latest`: each reported the
  16-active-request limit and `503 service_busy` behavior in about 4 s.
- Load validation: 8 simultaneous one-item clients all returned 200 and
  `/healthz` returned 200 in 1 ms. At higher load, 20 simultaneous clients
  each submitted 32 inputs: 16 requests returned valid 768-dimensional batches
  (512 embeddings total), and 4 were rejected with `503 service_busy`.
  Successful request latency was 468/1,788/3,095 ms (min/median/max);
  `/healthz` remained 200 in 46 ms.
- The model comparison is a small curated project-document evaluation, not a
  user-provided application corpus or broad independent retrieval benchmark.
  Ollama Cloud was not tested. No existing containers were changed.

### Files included in the service foundation commit

- `docs/service.md`
- `native/src/tcp.c`
- `src/aither/core/config/init.lua`
- `src/aither/core/embeddings/init.lua`
- `src/aither/core/retrieval/init.lua`
- `src/aither/core/runtime/init.lua`
- `src/aither/providers/memory_vector_store.lua`
- `src/aither/providers/ollama/common.lua`
- `src/aither/providers/ollama_embeddings.lua`
- `src/aither/service/http_server.lua`
- `src/aither/service/main.lua`
- `src/aither/service/routes.lua`
- `src/tests/provider_conformance_test.lua`
- `src/tests/retrieval_test.lua`
- `src/tests/service_http_test.lua`
- `src/tests/service_process_test.py`
- `src/tests/transport_listener_test.lua`

### Service foundation implemented, verified, and committed as `3424147`

- The standalone service multiplexes client connections cooperatively instead
  of blocking the accept loop while a request or embedding provider is slow.
- It has bounded active request/worker capacity and returns `503` on overload.
- Service embedding/retrieval paths use async-capable providers; synchronous
  custom providers remain available to embedded Runtime callers.
- `Host` is restricted to loopback names with the exact service port.
- The in-memory VectorStore validates dimensions before mutation and rejects
  inconsistent vectors atomically.
- Native connect/listener readiness uses `poll`/`WSAPoll`, replacing
  `select`/`FD_SET` and removing the `FD_SETSIZE` descriptor limit.
- Tests/docs cover concurrency, overload, `Host`, dimension mismatch, and high
  socket descriptors.
- Shutdown drains active requests for a bounded interval.

### Validation already run for the service foundation

Command sequence: native build, Lua tests (`chat_stream`, provider conformance,
retrieval, Runtime, scheduler, service HTTP, transport listener), then Python
worker-pool and service-process integration tests.

Result: all listed checks passed on Windows with Lua 5.5.1. The native build
reported “no work to do”; the Lua and Python tests ran successfully. The service
HTTP tests intentionally log simulated provider/VectorStore failures to stderr.
`git diff --check` also passed at the initial checkpoint.

### Transport progress on `fix/http-transport-reliability`

- Added a regression test that failed before the fix: a non-streaming response
  trickling one chunk per second completed successfully despite a 2.5-second
  total timeout.
- `HTTP.request` now propagates `total_timeout_ms`, constrains each operation by
  the remaining deadline, and closes its channel on timeout.
- Embedding provider options now pass the configured `total_timeout` through
  to Ollama HTTP requests.
- `Response.read` now parses headers once and uses the existing incremental
  `HTTPStream` body parser, with a 64 KiB response-header limit.
- A 1 MiB response regression asserts headers are parsed exactly once.
- All Lua tests under `src/tests` passed after these changes.
- Native TLS opens verified TLS channels through `open_tls`; handshake,
  send/receive, and close paths use deadlines, cancellation, graceful shutdown,
  and POSIX thread-local `SIGPIPE` protection. The asynchronous worker pool
  supports TLS per request, so standalone async requests can use HTTPS too.
  The Java runtime bundle packages and preloads OpenSSL DLLs on Windows and
  bundles OpenSSL shared objects and the license on Linux.
- CMake requires OpenSSL 1.1.1 or newer. Windows validation used an isolated
  vcpkg installation of OpenSSL 3.5.10 in the session files; no system package
  was installed. Native CMake build, the complete Lua suite, worker-pool and
  service-process integration tests, the TLS integration tests, Java compile,
  Maven package, and JNI smoke test passed.
- The TLS integration test verifies a trusted local certificate, rejects a
  hostname mismatch, enforces a stalled-handshake deadline, checks asynchronous
  worker-pool TLS, and verifies a reset peer cannot terminate a POSIX process
  with `SIGPIPE`.
- Windows native build, all Lua tests, worker-pool and service-process
  integration tests, and TLS integration tests pass after the worker-pool TLS
  changes.
- Linux POSIX sources compiled with GCC `-Wall -Wextra -Werror` against
  OpenSSL 3 and Lua 5.4 in an Ubuntu 22.04 container; both TLS integration
  tests passed. This does not replace pinned manylinux release-builder
  verification.
- The pinned manylinux/vcpkg static build passed CTest locally and in GitHub
  Actions run `47672562022`; the Java compatibility/package smoke matrix also
  passed there. Workflows install `zip`, kernel headers, Perl `IPC::Cmd`, and
  Perl `Time::Piece`; OpenSSL stays statically linked and the license remains
  included.

## Audit findings and current evidence

### Already addressed in the service foundation commit

| Finding | Evidence/status |
| --- | --- |
| A slow client/provider serializes the whole service | Async/cooperative service paths and bounded concurrency are implemented; service integration tests pass. |
| Untrusted `Host` accepted by the service | Exact loopback host/port validation exists with tests. |
| Mixed vector dimensions poison the in-memory store | Atomic dimension validation exists with regression tests. |
| `select`/`FD_SET` crashes or corrupts memory for high descriptors | `tcp.c` uses `poll`/`WSAPoll`; high-descriptor listener test passes in this environment. |

### Findings confirmed by inspection; current implementation status

| Finding | Current evidence | Planned action |
| --- | --- | --- |
| `HTTP.request` did not enforce `total_timeout` | Regression reproduced before the fix: a slow fake response completed despite the configured deadline. | Fixed by propagating the overall timeout through connect/send/receive and bounding each receive by remaining time; regression now passes. |
| HTTP response parsing was quadratic | `Response.read` previously concatenated all chunks and reparsed the complete response after each receive. | Fixed by parsing headers once and handing the body to the existing incremental `HTTPStream` parser; 1 MiB regression confirms one header parse. |
| Scheduler success/deadline race | A fake provider advanced the injected clock to the deadline while returning a successful stream event; the runtime emitted `completed` instead of `timed_out` and had already written history. | Fixed in `b34ee5f`: scheduled Agent streams defer history writes until `scheduler:complete` returns `SUCCEEDED`; timeout/cancel states are emitted as terminal events. Deterministic timeout and success-path history tests pass. |
| Temporary Java extraction directory persists | Loader previously created `aither-java-sdk-*` with no ownership marker or cleanup policy. | Fixed in `926dd1a`: extraction directories record their owner PID; next startup recursively removes only directories with a dead owner and a valid marker. Active/unmarked directories are preserved because native libraries remain loaded for the JVM lifetime. Cleanup policy test and JNI smoke test pass. |
| JNI cancellation mutates token internals | `nativeCancelStream` previously locked the token, wrote `cancelled`, read `socket_handle`, and called `shutdown` directly rather than using the public transport cancellation function. | Fixed in `42ca031`: JNI calls `aither_transport_cancel_token_request`; JNI target links the native transport library. Native build and Java cancellation smoke test pass. |
| Java service client `closed` is not thread-safe | `AitherClient.closed` was a plain boolean; the client made no documented thread-safety guarantee. | Fixed in `6db7fd8`: concurrent calls use shared lifecycle locks; `close()` waits for active operations and rejects later calls. The service-client smoke test verifies overlapping operations and close behavior. |
| Errors expose internal details to HTTP callers | Handler failures logged raw details and returned them in HTTP 500 messages. | Fixed in `57c5d28`: generic error bodies, request IDs in the body/header and logs, provider failures mapped to 502/503, VectorStore failures remain 500, and tests assert details are not exposed. |
| Custom service config shallow-merges nested Runtime config | `load_config()` overwrote top-level keys only; a custom `runtime` table replaced defaults. | Fixed in `7d38d68`: recursively merge custom config into defaults; process test proves environment-derived embedding settings survive partial nested overrides. |
| `/healthz` is only a liveness check | Route only checked `runtime:status() == "RUNNING"`; it did not check provider readiness. | Fixed in `57c5d28`: `/healthz` remains liveness; `/readyz` uses a bounded async provider readiness probe. Ollama checks `/api/version`; custom providers implement optional `ready_async`. Docker healthcheck uses `/readyz`. |
| Store/history can grow without bound | Memory VectorStore had no entry limit; Aitheron histories appended every user/assistant turn indefinitely. | Implemented on the active branch: configurable 10,000-document and 100-turn defaults; memory-store batches reject atomically when they exceed capacity while updates remain allowed; Aitherons retain the newest complete turns after successful responses. Lua, service HTTP, and Java/JNI regressions pass. |
| Memory VectorStore scores by dot product | `memory_vector_store.lua` uses `dot_product`; it does not normalize or calculate cosine similarity. | Documented in `docs/service.md` and the Java SDK README: scores are dot products unless the provider returns normalized vectors. |
| Docker image runs as root and has mutable/unpinned inputs | Dockerfile now pins a Debian image digest and APT snapshot, runs as UID/GID 10001, and installs only runtime OpenSSL in the final stage. Compose is read-only with tmpfs, no capabilities, and `no-new-privileges`. | Implemented and locally validated: image build succeeds; smoke test confirms container restrictions, readiness, and embedding API response using a test provider. Compose config validation passes. |
| No native CTest/sanitizer coverage | Two focused transport/pool C tests are registered with CTest. | Implemented; Windows and Linux CTest pass 2/2. GitHub Actions run `47672562022` passed ASan/UBSan and TSan; local TSan cannot start in this Docker host. |
| Java client makes Jackson mandatory for embedded-only consumers | Jackson was a compile dependency of the only Java artifact. | Split implemented on `refactor/java-client-modules`: core `aither-sdk` has no Jackson or HTTP client; `aither-service-client` contains the HTTP client and declares core/Jackson dependencies. Reactor build, smoke tests, dependency trees, docs, scripts, and workflows updated. Maven Central release itself remains unverified. |
| Deprecated Java aliases remain in 0.1.0 | `AitherRuntime` exposed deprecated `AgentConfig`, `Agent`, and `agent_*` compatibility APIs. | Removed in `a0ec9db`; the implementation now resides directly on `Aitheron`. JNI smoke tests and SDK docs use only Aitheron names. |
| `AUTO` documentation and behavior may diverge | `AitherClient` selects a transport during construction and falls back only on `LinkageError` while starting the embedded Runtime. | Verified and documented as implemented: fallback is only for Shim initialization/linkage; provider/model/VectorStore failures propagate without HTTP retry. `AitherClientSmokeTest` covers this. |

### Reported findings that need reproduction/classification before action

- The reported `accept` failure shutdown was not reproduced: `serve_once()`
  already catches and logs accept errors. A transient injected accept failure
  followed by a successful health request now verifies recovery.
- Real Ollama Cloud credentials are not available in this environment.
  Certificate-verified TLS is implemented in both synchronous and asynchronous
  native paths; the external service itself remains unverified. Local Ollama
  behavior is covered by the live validation above.
- The error/status mapping and readiness contract are covered for built-in
  Ollama and custom providers; local VM and Docker embeddings/readiness passed.
- Linux ASan/UBSan and TSan passed in GitHub Actions run `47672562022`;
  Docker build/run and Java client concurrency also pass.
- `.vscode/settings.json` previously embedded Windows-only Lua paths and
  IntelliSense mode. It now relies on CMake compilation settings; Windows CMake
  auto-detects the repository's Lua import library, while other platforms use
  normal Lua package discovery.
- The scheduler race was reproduced and fixed with a deterministic fake-clock
  test; successful scheduled streams still commit history, while timed-out
  streams do not.

## Stacked branch and commit sequence

Keep all branches local unless publication is separately approved. Each branch
must start from the preceding hardening branch (stacked), and none is merged
into `main` during this task.

1. **`refactor/m2-design-cleanup`**
   - Service foundation is verified and committed as `3424147`.
2. **`fix/http-transport-reliability`**, based on the refactor branch
   - HTTP total deadlines and incremental response parsing are verified and
     committed as `4a4d8a3`.
3. **`feat/native-tls`**, based on the transport branch
   - Native OpenSSL TLS, async worker-pool routing, Java runtime packaging,
     workflow dependencies, documentation, and regression tests are implemented.
   - Windows and Ubuntu Linux source-level tests passed; pinned manylinux and
     Java Linux package validation were pending then and later passed in
     GitHub Actions run `47672562022`.
   - Committed as `3b98332`; the Linux CI follow-up is complete.
4. **`fix/runtime-deadline-and-lifecycle`**, based on the TLS branch
   - Scheduler terminal-state/history fix: `b34ee5f`.
   - JNI cancellation through the public transport API: `42ca031`.
   - Stale Java native extraction cleanup: `926dd1a`.
   - Windows native build, all standalone Lua tests except the worker test
     invoked without its required fake-server environment, the worker-pool
     Python integration test, `mvn clean package`, and
     `JniBoundarySmokeTest` pass. The worker integration must be invoked via
     `python src/tests/worker_pool_integration_test.py`.
5. **`fix/service-readiness-and-errors`**, based on the Runtime
   branch
   - Provider readiness, generic error responses/correlation IDs, 502/503
     mapping, accept recovery test, Docker readiness check, and service docs
     are committed as `57c5d28`.
   - Nested service config merge with an environment-derived provider
     regression is committed as `7d38d68`.
   - All Lua tests, worker-pool Python integration, and service process test
     pass on Windows. Docker build/run validation remains pending.
6. **`refactor/java-client-modules`**, based on the service
   branch
   - Deprecated Agent aliases removed as `a0ec9db`.
   - Client close/use synchronization and concurrent-operation tests committed
     as `6db7fd8`.
   - Optional HTTP/Jackson split, reactor build, docs, scripts, and release
     workflow changes are committed as `55181f5`.
7. **`fix/storage-and-history-bounds`**, based on the Java
   branch
   - Configurable 10,000-document memory VectorStore and 100-turn Aitheron
     history defaults; capacity rejection/overwrite and oldest-turn eviction
     behavior; score docs and regression tests. Implemented and validated in
     `47f1641`.
8. **`hardening/docker-and-native-ci`**, based on the storage branch
   - Dockerfile pins the Debian base digest and package snapshot, uses a
     non-root runtime, and includes only runtime OpenSSL libraries.
   - Compose enables read-only rootfs, bounded `/tmp`, dropped capabilities,
     `no-new-privileges`, and a longer graceful-shutdown window.
   - Added native transport and pool CTest coverage; Windows CTest passes 2/2.
   - CI now runs Linux CTest, ASan/UBSan and TSan, Compose validation, and a
     read-only/non-root Docker service smoke test.
   - Compose validation, workflow YAML, embedded Bash syntax, whitespace
     checks, Docker image build, and the read-only/non-root container API smoke
     test pass locally. Linux sanitizer and full workflow results were pending
     then and have since passed in run `47672562022`; this branch remains
     unmerged.
9. **`refactor/java-runtime-types`**, based on
   `hardening/docker-and-native-ci`
   - Breaks nested `AitherRuntime` API types into public top-level types and
     updates examples, HTTP client call sites, and migration documentation.
   - JNI stream cancellation now uses per-Runtime numeric IDs stored in the Lua
     registry; native pointers remain behind the Java cancellation registry and
     cross the Shim only as internal light userdata.
   - CMake auto-detects the vendored Windows Lua SDK; VS Code settings no longer
     pin Windows-only paths or IntelliSense mode.
   - Local Windows native build/CTest, Maven reactor, Java examples, JNI smoke,
     Lua suite, worker-pool/service-process tests, and TLS integration passed.
     The first run of the service HTTP suite had a transient fake-provider
     failure; isolated and subsequent full reruns passed. Linux ASan/UBSan,
     TSan, manylinux, Docker, and Java compatibility CI passed in run
     `47672562022`. Local TSan cannot start in this Docker host due to an
     unexpected memory mapping. The manylinux workflow uses static OpenSSL
     and removes runtime shared-library packaging.
   - Implementation is committed as `499e4d8`, `4ff5671`, and `053aec5`.
     Follow-up handoff/test commits are also recorded on the pushed branch;
     do not merge it.
10. **Current branch `refactor/java-sdk-api-packages`**, based on
    `refactor/java-runtime-types`
    - Organizes Java SDK types into `runtime`, `chat`, `embedding`,
      `retrieval`, `service`, `client`, and `internal` packages; documents
      synchronous calls and blocking streams, and names asynchronous overloads
      with the `Async` suffix.
    - Updates JNI symbols, examples, tests, workflows, scripts, and usage docs.
      Maven reactor `clean install`, Java examples, JNI smoke, and HTTP-client
      smoke passed.
    - Committed as `81e568e`; local only, not pushed or merged.

Branch names may be adjusted to match repository naming conventions, but preserve
the stacked dependency chain. Create conventional commits per cohesive change;
do not amend existing commits. Include the required trailer:

```text
Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>
```

## Execution checklist

- [x] Evaluate embeddings and retrieval through the live local Ollama-backed
      service: the 12-passage, 24-query English/Portuguese model comparison,
      known-answer retrieval, RAG grounding, and concurrent-client tests are
      complete. A user application's corpus is not an MVP completion gate.
- [x] Review and commit the service foundation on `refactor/m2-design-cleanup`
      as `3424147`.
- [x] Implement total deadlines and linear HTTP response parsing with regression
      tests.
- [x] Implement native TLS/OpenSSL with hostname/certificate verification,
      timeout/cancellation, async worker-pool routing, graceful close, and
      POSIX `SIGPIPE` protection; Windows and Ubuntu Linux source-level tests
      pass.
- [x] Validate native TLS and Java packaging in the pinned manylinux
      release-builder/CI environment; GitHub Actions run `47672562022` passed.
- [x] Fix scheduler deadline/cancellation terminal-state propagation and defer
      scheduled Aitheron history writes until success.
- [x] Use the transport cancellation API from JNI; remove unsafe internals
      manipulation.
- [x] Define and test Java native extraction cleanup/lifecycle.
- [x] Harden service errors/statuses, readiness, config merge, and accept
      recovery.
- [x] Add configurable VectorStore/history bounds and document dot-product
      semantics; verify Lua, service HTTP, and Java/JNI regressions.
- [x] Resolve Java `AUTO` contract, synchronize `AitherClient` lifecycle, and
      remove deprecated `Agent` aliases.
- [x] Split the optional Java HTTP/Jackson artifact; reactor build and smoke
      tests pass. The `v0.1.0` core artifact is on Maven Central, but its
      service-client artifact was not published; both are planned for `v0.2.0`.
- [x] Harden Docker image/Compose and add native CTest/sanitizer CI; local
      Docker smoke and Windows CTest passed.
- [x] Run live local Ollama embedding, retrieval, model-grounding, concurrent
      client, VM-service, and Docker-service smoke tests; record limitations.
- [x] Run Linux ASan/UBSan CTest; both tests pass.
- [x] Run TSan on a supported GitHub runner; tests passed in run `47672562022`.
- [x] Make TSan blocking after the successful supported-runner test and verify
      it in follow-up run `47673256458`.
- [x] Validate pinned manylinux packaging and verify full CI in run
      `47672562022`.
- [x] Commit Java top-level type extraction and migration docs as `499e4d8`.
- [x] Commit opaque JNI/Lua stream-cancellation handles as `499e4d8`; Java/JNI
      smoke tests cover completed streams and cancellation.
- [x] Remove platform-specific Lua paths/IntelliSense mode from VS Code settings
      and verify Windows CMake auto-detection.
- [x] Revert manylinux OpenSSL to the statically linked triplet that passed
      CTest and remove runtime `libssl.so`/`libcrypto.so` JAR entries.
- [x] Run pinned manylinux/Java package validation in CI; run
      `47672562022` passed.
- [x] Run Lua/native/Java/Docker/CI-equivalent validation; run `47672562022`
      passed all jobs, with Windows native tests also passing locally.
- [x] Allow standalone service startup with HTTPS-configured Ollama embedding
      providers and cover route construction with a regression test.
- [x] Run the complete Windows test script on
      `refactor/java-sdk-api-packages`; all configured native, Lua, service,
      TLS, JNI, HTTP-client, and benchmark integration tests passed.
- [ ] Push the current branch, open a PR, merge only after CI passes, then
      publish the user-approved `v0.2.0` GitHub release and Docker image.

## Resume instructions for the next contributor

1. Read this file and inspect `git status --short --branch`.
2. Preserve all existing changes; do not reset, discard, or amend commits.
3. Continue the audit checklist and update this file after each commit/branch.
4. The service foundation is committed as `3424147`; HTTP deadlines and
   incremental parsing as `4a4d8a3`; native TLS as `3b98332`; service and
   lifecycle fixes are on the stacked service branch. The Java refactor branch
   contains `a0ec9db`, `6db7fd8`, `55181f5`, and `88aa7d7`. The current branch
   `fix/storage-and-history-bounds` contains storage/history fixes in
   `47f1641`; `hardening/docker-and-native-ci` is stacked on top with commits
   `1c0e78e`, `238424f`, and `576d390`. The preceding branch
   `refactor/java-runtime-types` contains commits `499e4d8`, `4ff5671`,
   `053aec5`, `08f5bdf`, `12617ba`, `e8bd8f8`, `b661495`, and `3c379ae`,
   followed by the current CI handoff update. The branch
   `refactor/java-runtime-types` is pushed to `origin/refactor/java-runtime-types`;
   run `47672562022` passed all jobs. The active branch
   `refactor/java-sdk-api-packages` is stacked on it and contains commit
   `81e568e`, the embedding evaluation checkpoint `58fce3f`, the explicit
   host-selected model documentation update `33d3eb9`, and README changes.
   The complete Windows test script passed locally; run CI for this branch
   before merging. The user approved push, PR, merge after green CI, and a
   `v0.2.0` release. The existing `v0.1.0` release has only the core Java
   artifact on Maven Central; its service-client publish was canceled, and no
   Docker image for the current MVP has been published.
5. Do not treat a user-provided application corpus as an MVP gate. Merge the
   current branch only after CI passes, then complete the approved `v0.2.0`
   release and verify both Maven artifacts and Docker Hub tags.
