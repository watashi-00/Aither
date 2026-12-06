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
- Split the Java HTTP client/Jackson dependency into an optional module/artifact.

## Current checkpoint

- The work started at `1217af5` (M2 merge) on `refactor/m2-design-cleanup`.
  The service foundation is committed as `3424147`.
- Active branch: `fix/http-transport-reliability`, stacked on the clean
  refactor branch. The current change set fixes non-stream request deadlines
  and response parsing; inspect `git status`/`git log` for its commit state.
- The local `main` branch is stale; do not switch to or modify it. No push or
  merge has been performed.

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
- Native TLS/OpenSSL is still pending on this branch or a stacked TLS child.

Not yet run: Maven/Java build and smoke tests, Docker build/run, Linux CI,
CTest/sanitizers, and the complete CI workflow.

## Audit findings and current evidence

### Already addressed in the service foundation commit

| Finding | Evidence/status |
| --- | --- |
| A slow client/provider serializes the whole service | Async/cooperative service paths and bounded concurrency are implemented; service integration tests pass. |
| Untrusted `Host` accepted by the service | Exact loopback host/port validation exists with tests. |
| Mixed vector dimensions poison the in-memory store | Atomic dimension validation exists with regression tests. |
| `select`/`FD_SET` crashes or corrupts memory for high descriptors | `tcp.c` uses `poll`/`WSAPoll`; high-descriptor listener test passes in this environment. |

### Confirmed by source inspection; implementation and focused regression tests remain

| Finding | Current evidence | Planned action |
| --- | --- | --- |
| `HTTP.request` did not enforce `total_timeout` | Regression reproduced before the fix: a slow fake response completed despite the configured deadline. | Fixed by propagating the overall timeout through connect/send/receive and bounding each receive by remaining time; regression now passes. |
| HTTP response parsing was quadratic | `Response.read` previously concatenated all chunks and reparsed the complete response after each receive. | Fixed by parsing headers once and handing the body to the existing incremental `HTTPStream` parser; 1 MiB regression confirms one header parse. |
| Scheduler success/deadline race | `Executions.poll` ignores the return from `scheduler:complete` on the successful coroutine path, then emits a completed stream event. `Scheduler:complete` can instead return `TIMED_OUT` or `CANCELLED`. | Emit the scheduler’s terminal state, do not persist/announce success after deadline/cancellation; add deterministic clock test. |
| Temporary Java extraction directory persists | `NativeRuntimeLoader.load()` creates `aither-java-sdk-*` but `RuntimeFiles` has no cleanup lifecycle. | Add safe lifecycle cleanup for extracted files while respecting loaded native libraries/platform constraints; test cleanup policy. |
| JNI cancellation mutates token internals | `nativeCancelStream` locks the token, writes `cancelled`, reads `socket_handle`, and calls `shutdown` directly rather than using the public transport cancellation function. | Route through the C cancellation API; add native/JNI cancellation coverage. |
| Java service client `closed` is not thread-safe | `AitherClient.closed` is a plain boolean; the client makes no documented thread-safety guarantee. | Make lifecycle/thread-safety semantics explicit and safe under concurrent close/use; add a concurrency test. |
| Errors expose internal details to HTTP callers | `HTTPServer.process_request` logs the raw handler exception and also includes it in the returned 500 message. | Keep detailed logs server-side; return a generic message and correlation identifier. Map provider availability failures to suitable 502/503 statuses. |
| Custom service config shallow-merges nested Runtime config | `load_config()` overwrites top-level keys only; a custom `runtime` table replaces defaults. | Merge nested configuration deliberately and test partial custom Runtime overrides. |
| `/healthz` is only a liveness check | Route only checks `runtime:status() == "RUNNING"`; it does not check provider readiness. | Add `/readyz` with an async provider readiness contract, preserve `/healthz` as liveness, update docs/healthcheck. |
| Store/history can grow without bound | Memory VectorStore has no entry limit; Aitheron histories append every user/assistant turn indefinitely. | Add configurable 10,000-document and 100-turn defaults, deterministic eviction/rejection semantics, tests and docs. |
| Memory VectorStore scores by dot product | `memory_vector_store.lua` uses `dot_product`; it does not normalize or calculate cosine similarity. | Document the score contract clearly; do not silently change ranking semantics unless separate evidence justifies it. |
| Docker image runs as root and has mutable/unpinned inputs | Dockerfile uses `debian:bookworm-slim`, downloads Lua during build, and defines no non-root user. Compose has no read-only filesystem policy. | Pin base/build inputs, use non-root runtime, harden filesystem/capabilities where compatible, and validate Compose behavior. |
| No native CTest/sanitizer coverage | `native/CMakeLists.txt` currently has no CTest registration; test script reports zero native tests. | Add focused transport/pool C tests and Linux sanitizer jobs (ASan/TSan where supported). |
| Java client makes Jackson mandatory for embedded-only consumers | `sdks/java/pom.xml` puts `jackson-databind` on the only SDK artifact. | Separate HTTP client/Jackson into an optional artifact/module while keeping core embedded SDK dependency-light. |
| Deprecated Java aliases remain in 0.1.0 | `AitherRuntime` still has deprecated `AgentConfig` and `createAgent` compatibility APIs. | Remove deprecated `Agent`/`agent_*` names, update examples/docs/tests, and ensure the new Aitheron API is consistent. |
| `AUTO` documentation and behavior may diverge | Docs promise fallback when Shim lacks a requested capability; `AitherClient` constructor currently catches only `LinkageError` during initial Runtime creation. | Verify the actual capability surface/tests; implement only legitimate capability fallback, never retry provider/model failures, or narrow docs to actual behavior. |

### Reported findings that need reproduction/classification before action

- An `accept` error supposedly terminates the service. In current code,
  `HTTPServer:serve_once()` wraps `listener:accept()` in `pcall`, logs failure,
  and continues. Add/execute a test proving recovery; otherwise mark this
  report claim as not reproduced and avoid unnecessary changes.
- Confirm Ollama Cloud currently fails on native transport. The transport
  contract has optional `open_tls`, but the built-in native transport does not
  implement it; the user approved adding native TLS regardless.
- Confirm the exact provider error/status mapping and readiness probe contract
  for built-in and custom providers.
- Validate the Java loader leak, Java client concurrency, Docker behavior, and
  sanitizer findings with focused tests/builds; these have not been run in this
  session.
- Check the versioned `.vscode/settings.json` concern and whether removing it
  is appropriate; do not remove user/editor configuration without confirming
  it is repository-specific and not required.
- Verify whether streaming completion/history is affected by the scheduler
  race with deterministic tests before changing history behavior.

## Stacked branch and commit sequence

Keep all branches local unless publication is separately approved. Each branch
must start from the preceding hardening branch (stacked), and none is merged
into `main` during this task.

1. **Current branch `refactor/m2-design-cleanup`**
   - Reconfirm the service foundation tests and inspect the complete diff.
   - Commit the current 17-file foundation as a coherent conventional commit.
2. **`fix/http-transport-reliability`**, based on the current branch
   - Total deadlines, linear HTTP response parsing, native TLS, listener/error
     behavior, focused C/HTTP regression tests.
   - Keep TLS-related code/tests in a separate commit if the diff is cohesive
     enough; OpenSSL/platform build work may merit its own stacked branch.
3. **`fix/runtime-deadline-and-lifecycle`**, based on the transport branch
   - Scheduler terminal-state race, JNI cancellation API boundary, Java
     extraction lifecycle cleanup.
4. **`fix/service-readiness-and-errors`**, based on the Runtime branch
   - Sanitized errors/correlation IDs/status mapping, `/readyz`, accept recovery
     evidence, nested config merge, request/connection bounds and docs.
5. **`refactor/java-client-modules`**, based on the service branch
   - Optional HTTP/Jackson artifact, `AUTO` contract, thread-safety semantics,
     removal of deprecated aliases, Java docs/examples/tests.
6. **`fix/storage-and-history-bounds`**, based on the Java branch
   - Configurable VectorStore/history limits, eviction/rejection policy, score
     documentation and focused tests.
7. **`hardening/docker-and-native-ci`**, based on the storage branch
   - Docker hardening, CTest, sanitizer CI, final docs and full verification.

Branch names may be adjusted to match repository naming conventions, but preserve
the stacked dependency chain. Create conventional commits per cohesive change;
do not amend existing commits. Include the required trailer:

```text
Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>
```

## Execution checklist

- [ ] Complete the audit/reproduction matrix and record environment limitations.
- [x] Review and commit the service foundation on `refactor/m2-design-cleanup`
      as `3424147`.
- [x] Implement total deadlines and linear HTTP response parsing with regression
      tests.
- [ ] Implement and cross-platform validate native TLS/OpenSSL, including
      hostname/certificate verification and timeout/cancellation behavior.
- [ ] Fix scheduler deadline/cancellation terminal-state propagation.
- [ ] Use the transport cancellation API from JNI; remove unsafe internals
      manipulation.
- [ ] Define and test Java native extraction cleanup/lifecycle.
- [ ] Harden service errors/statuses, readiness, config merge, and accept
      recovery.
- [ ] Add configurable VectorStore/history bounds and document dot-product
      semantics.
- [ ] Split optional Java HTTP/Jackson artifact; resolve `AUTO` contract,
      thread-safety, and deprecated aliases.
- [ ] Harden Docker image/Compose and add native CTest/sanitizer CI.
- [ ] Run Lua/native/Java/Docker/platform/CI-equivalent validation; record exact
      commands and results.
- [ ] Confirm every stage is committed and worktree state is documented; do not
      merge `main` or push.

## Resume instructions for the next contributor

1. Read this file and inspect `git status --short --branch`.
2. Preserve all existing changes; do not reset, discard, or amend commits.
3. Continue the audit checklist and update this file after each commit/branch.
4. The service foundation is committed as `3424147`; the active stacked branch
   is `fix/http-transport-reliability`. Its total-timeout/parser regression and
   the full Lua test set pass.
5. Keep all follow-up work stacked. Do not merge to `main` or push without the
   user's explicit approval.
