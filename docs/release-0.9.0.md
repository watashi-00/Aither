# Aither 0.9.0 release preparation

This document is the prepared release record for 0.9.0. It is not a
published release until the `v0.9.0` tag and the registry publishes
exist.

## Highlights

- Release supply chain hardening: third-party GitHub Actions are
  pinned by commit SHA and third-party build images by digest, npm
  packages publish with Sigstore provenance from a protected
  environment with a required reviewer, the Docker image and every
  GitHub Release asset carry keyless cosign signatures, and release
  builds verify restored dependency caches against a recorded
  content manifest before reuse. Verification commands live in
  CONTRIBUTING.md under "Verifying release artifacts".
- The standalone service rejects service tokens shorter than 32
  bytes at startup, and the public `/readyz` route is rate limited
  (burst of 60, one refill per second, `429` beyond that) so
  unauthenticated probes cannot amplify into provider traffic.
- Java typed extensions now generate during the normal build. Declare
  `@AitherExtensions("metrics")` and the Aither Extension Processor, a
  standard `javax.annotation.processing` processor shipped in the SDK,
  reads the installed extension declaration and generates the interface
  and records in the same `javac` invocation. No separate generation
  step and no compilation after loading. The generated interface embeds
  the conventional manifest path, so
  `runtime.loadExtension(MetricsExtension.class)` needs no repeated
  path; the explicit-path overload remains valid and is not deprecated.
- `aither-maven-plugin` ships as the explicit alternative for builds
  that prefer generation as a build step, or for an extension whose
  declaration is computed rather than literal. The annotation processor
  also finds installed extensions from the build output locations
  under Gradle, whose compile worker runs outside the project
  directory, so Gradle consumers need no plugin and no manual path
  wiring (#304).
- Persistence status and retry results are typed in both SDKs,
  closing #111. Java returns `PersistenceStatus` and the new
  `PersistenceRetryResult` records keyed by capability, and
  JavaScript and TypeScript return `PersistenceStatus` and
  `PersistenceRetryResult` values with the same fields, including the
  optional `last_error` diagnostic (Java: `lastError`) that the Lua
  Runtime already produced. The generic map and `JsonValue` shapes are
  gone; see the breaking changes below (#305).
- The standalone HTTP service reaches the chat surface the Runtime
  already had, within declared limits: typed text, image, and audio
  content, assistant tool calls and tool results in the transcript,
  structured output with bounded repairs, and a stateless
  `POST /v1/agent/run` executing only operator-allowlisted Lua tools
  the request names, under step, tool, token, and duration budgets.
  Approval, host dispatch, Aitheron history, the transcript, and tool
  results stay off the HTTP surface and fail explicitly when named.
  Bearer tokens gain `observe`, `data`, `tools`, and `admin` scopes
  (the legacy token keeps every scope), tool execution requires the
  `tools` scope, and `POST /v1/persistence/retry` triggers an outbox
  retry under the `admin` scope. Chat no longer offers registered
  tools the request did not name.
- The Qdrant VectorStore no longer needs the optional `luaossl`
  package: stable UUIDv5 point IDs are derived in Lua, so Qdrant works
  from a clean SDK-only install with no external Lua packages, like
  PostgreSQL already did. Point IDs for existing document IDs are
  unchanged (#302).
- Changing the embedding model no longer silently orphans the index.
  Search filters by model and dimensions, so entries indexed with the old
  model stopped matching without any signal. `embedding_index_status`
  (Java and JavaScript: `embeddingIndexStatus`) reports current and stale
  entries grouped by old model, and `reindex_embeddings`
  (`reindexEmbeddings`) re-embeds stale entries from the text and metadata
  the store already keeps: in place when the store accepts the new
  dimensions, or from a source store configuration into a new PostgreSQL
  table or Qdrant collection when the dimensions change, with optional
  deletion of the stale source copies only after every batch succeeds.
  The built-in memory, PostgreSQL, and Qdrant stores implement the new
  optional `scan_entries` adapter capability and declare fixed
  `dimensions` where the backend enforces one; custom stores without
  `scan_entries` fail explicitly. The standalone service exposes
  `POST /v1/documents/embedding-index-status` and
  `POST /v1/documents/reindex` for in-place migration, also exposed by the
  Java `AitherClient` service client. Migration refuses to run with
  pending outbox writes, declares a write an outbox only queues instead of
  counting it as migrated or deleted, verifies an explicit model and
  dimensions pair against the provider, preflights the source and target
  conflicts before writing, declares the partial state when a failure
  lands after earlier batches, and writes nothing from a batch whose
  embedding model differs from the probed target. Scanning never creates
  a missing PostgreSQL table or Qdrant collection, HTTP `batch_size` is
  capped at the service batch limit, and a dimension-mismatched retrieve
  fails with `409` and code `vector_dimension_mismatch` instead of a
  generic server error. A queued outbox write is declared
  `persistence_pending`, a target ID already holding different text or
  metadata aborts with `target_conflict` before any write, and a scan
  cursor that repeats is rejected instead of looping (#321, hardened
  in #325). Deleting a document from a built-in store records a
  tombstone for its ID (a sibling table in PostgreSQL, a tombstone point
  in Qdrant, a set in memory), so rerunning a source migration skips IDs
  deleted only from the target and counts them in the new
  `skipped_tombstoned` result field (Java `skippedTombstoned`) instead of
  resurrecting the source copies; explicitly indexing an ID again clears
  its tombstone. Every tombstone carries its deletion time and prunes
  automatically on writes past the store `tombstone_retention_seconds`
  window (default 30 days), with `prune_tombstones`/`pruneTombstones` in
  Lua, both SDKs, the Java service client, and HTTP
  `POST /v1/documents/prune-tombstones` for the explicit prune; a
  tombstone recorded before timestamps existed is backfilled with a
  deletion time instead of dropped, and `embedding_index_status` reports
  the recorded count as `tombstones`. Deletes made before tombstones
  existed, by direct table or collection manipulation, or from a custom
  store without tombstones are not recorded and still look never
  migrated; backfill known IDs by deleting them through the store once,
  which records a tombstone even when the ID is not present.
- Cancellation interrupts an in-flight provider call instead of only
  taking effect between steps. A cancelled call is not retried and does
  not fall back to another provider. Embedding, retrieval, indexing,
  deletion, and embedding migration calls now carry the same
  cancellation: JavaScript accepts an `AbortSignal` on each, closing
  the Runtime cancels in-flight calls in both SDKs, the standalone
  service cancels them on client disconnect, and Aitheron memory
  retrieval shares the chat turn cancellation. Retry backoff inside
  worker-pool executions and service calls observes the execution or
  disconnect predicate between sleep slices instead of running to the
  end of the delay, and a custom provider or store that ignores its
  options has its late result discarded with an explicit `cancelled`
  or `timeout` error at the next boundary. Checks run between
  sequential embedding inputs, batches, scan pages, and VectorStore
  stages; indexing and reindexing are not atomic across batches, and
  the cancelled error declares the confirmed partial state
  (`indexed_count`/`cleanup_pending`,
  `reindexed_count`/`delete_stale_pending`) instead of leaving the
  caller to guess what persisted (#331).
- The `openai_compatible` provider now exposes embeddings, not only
  chat: configure it as the embedding provider with the same `model`,
  `base_url`, and optional `api_key`, and it calls `POST /embeddings`
  on the compatible server. The adapter tolerates local servers that
  omit the response `model` or the per-item `index` (or send them as
  JSON `null`), omits `encoding_format` from the request, sends
  `dimensions` only when configured and fails explicitly when the
  server returns a different vector size, and checks readiness against
  the `GET /models` list that local servers implement. The OpenAI
  adapter keeps requiring the complete envelope from
  `api.openai.com`. The standalone service accepts the same provider
  through `AITHER_EMBEDDING_PROVIDER=openai_compatible` (#322).
- Native builds compile the bundled Lua 5.5.1 sources from the pinned
  Umbra fork commit `7579fc9d7ed90240487251dfb69168f8e64e9294`,
  byte-identical to the upstream v5.5.1 tag, with per-platform build
  caches keyed by that commit. The Windows `lua55.dll`, its import
  library, and `lua.exe` are now built from the same pinned sources
  with MSVC instead of coming from a third-party action. Umbra stays
  stock Lua 5.5.1 in these builds; language changes are planned only
  after Aither 1.0.0.
- The official `metrics` extension is published on LuaRocks as
  `aither-metrics` 0.2.2-1, in addition to the GitHub release. It only
  works loaded as an extension inside Aither and needs LuaRocks 3.13 or
  newer for a Lua 5.5 tree.
- The typed Java API reaches chunking and metadata filter parity with
  Lua, JavaScript, and HTTP. `AitherRuntime` and `AitherClient` accept
  `IndexDocumentsOptions` with `ChunkingOptions` (chunk window in bytes,
  overlap, embedding batch size) and `RetrieveOptions` with a metadata
  equality filter, validated with the same rules on every surface:
  non-empty filter, keys matching `[A-Za-z0-9_-]+`, and string, finite
  number, or boolean values. Chunked indexing returns the number of
  indexed chunks; the service client previously required the indexed
  count to equal the document count, which a chunked response can never
  satisfy, and now accepts the chunk count when chunking is enabled. The
  Java quickstart indexes through Runtime chunking instead of its own
  divergent splitter and migrates saved chunk IDs on restore (#333).
- Retrieval gained an inclusive `min_score` threshold in the store's own
  score scale, pushed into every built-in store's search before the limit
  (in-memory heap skip, PostgreSQL score condition inside the filtered
  query, Qdrant `score_threshold`), declared per store with
  `supports_min_score` exactly like metadata filters: a store without the
  declaration fails explicitly before any embedding call, and a store that
  declares it but returns a below-threshold result fails naming both
  scores. It is exposed in Lua, JavaScript/TypeScript, HTTP
  `POST /v1/retrieve`, and typed Java `RetrieveOptions` (limit, filter,
  `minScore`) on the embedded Runtime and the service client. Retrieve
  options are now a closed set on every surface; unknown options fail
  explicitly instead of being ignored. Hybrid search, sparse vectors,
  reranking, and query expansion stay out of the 1.0 contract by recorded
  decision (#323), with the host extension points (host-supplied adapter,
  host-side composition, Lua extension capability) documented in the
  retrieval guide (#326). An empty result, including a threshold above
  every score, returns an empty list in both SDKs (#334).
- Retrieval quality is now measured, not only plumbed:
  `benchmarks/retrieval/` indexes a versioned corpus through the Runtime
  with a real Ollama embedding model and reports recall@k and MRR for
  unchunked and two chunking configurations under an identical protocol
  (series 2: deduplication by source document before truncating to the
  evaluated depth, model task prefixes, Wilson and bootstrap intervals,
  model digest and corpus hash in the report, and a declared minimum
  gate for the recorded protocol; the first harness series was superseded
  for measuring chunked recall at a shallower distinct depth, and its
  numbers are not comparable). Corpus v2 expands the corpus to 120
  documents and 96 queries with per-item provenance, keeping the v1 items
  verbatim; the recorded run (nomic-embed-text, 768 dimensions) reached
  recall@1 0.9271 (89/96) unchunked, 0.9479 (91/96) at chunk 600/80, and
  0.9583 (92/96) at chunk 280/40, with MRR 0.9550, 0.9644, and 0.9774.
  The intervals overlap across configurations, so no chunking advantage
  is claimed beyond that corpus and model; the limits of the measurement
  are recorded with it (#324). The same protocol now also runs a second
  model (mxbai-embed-large, 1024 dimensions, its documented query
  prefix; recall@1 0.9375, 0.9167, and 0.9583 across the same
  configurations, intervals overlapping nomic-embed-text in every
  configuration, so the corpus does not separate the models) and a
  second store (Qdrant 1.20.3 with exact search, which reproduced the
  recorded in-memory summaries exactly at the reported precision). The
  Qdrant adapter gained an opt-in `exact_search` option for that
  measurement; approximate HNSW search remains the default.
- Repository maintenance, not shipped behavior: Dependabot now watches
  GitHub Actions, Maven, and npm dependencies (#303), and the manual
  publish workflows resolve the commit of an explicit `darwin_tag`
  instead of pinning the workflow run commit, so a manual
  `fetch-darwin` rehearsal fetches the artifact of the tag it names
  (#315).
- Lockfile guard, not shipped behavior: CI now fails when a committed
  npm lockfile can install a version different from its manifest or
  from `VERSION`, including a resolved tarball URL that disagrees with
  the lockfile version or lacks an integrity hash. The mismatches that
  exist only between the 0.9.0 version bump and npm publish are
  declared entry by entry in `scripts/lockfile-pending.json` and
  printed as warnings; anything undeclared, and any declaration left
  behind after the mismatch is gone, fails. After 0.9.0 is published
  to npm, the `lockfiles-post-publish` workflow regenerates every
  lockfile by itself, clears the pending declarations, verifies in
  strict mode and opens the regeneration pull request, so no manual
  release-day step is left to remember. The four declared pending
  mismatches are the platform packages in `sdks/aither-js`, whose
  lockfile still resolves 0.8.0 until 0.9.0 exists on npm. The
  JavaScript quickstart pins the published 0.8.0 release, so its
  lockfile is consistent as cloned and moves to 0.9.0 only in the
  post-publish follow-up below.

- Chat provider contracts match what the Runtime actually does (#359).
  A cancelled agent run now reports the typed `cancelled` stop reason
  on every surface (Java `AgentStopReason.CANCELLED`, the TypeScript
  `AgentStopReason` union, and the Lua alias) instead of failing Java
  result mapping. Anthropic accepts the provider-neutral
  `max_output_tokens` option and maps it to the Messages API
  `max_tokens` field, as the provider table already promised. Audio
  content parts accept only the wav/mp3 media types a bundled provider
  can represent.
- SDK options that used to be silently ignored now fail naming the
  option (#355). In JavaScript, native adapter options passed to
  `createRuntime` configure the built-in Node-API adapter, so combining
  them with a supplied `adapter` is a type error in TypeScript and a
  `TypeError` at runtime; pass them to `new NapiAdapter(...)` and supply
  that adapter instead. The TypeScript `RetrieveOptions.limit` is
  required, matching the Runtime (#353). A provider connection failure
  in both SDKs, and a service connection failure in the Java service
  client, names the configured host and the next step instead of a bare
  transport error. The quickstarts pin the published 0.8.0 packages
  until 0.9.0 ships, and CI tests both quickstarts against this
  tree (Java against the packaged SDK version, JavaScript
  `npm run check` against the local SDK).
- Runtime guards reject configuration that used to be dropped (#360).
  Runtime configuration, host configuration, `concurrency`, `tools`,
  and Aitheron configuration are closed sets: an unknown key fails at
  construction or creation instead of being silently dropped, so a
  typo cannot discard a declared limit or policy. Batch Aitheron
  creation counts only entries actually created against
  `max_resident_aitherons`; a batch that exactly fits the remaining
  capacity succeeds, failed entries consume no capacity, and no entry
  is admitted past the cap. In agent runs, `step_started` is delivered
  to the stream consumer and to the `on_event`/`onEvent` observer
  before the provider call it names, a throwing observer is isolated
  and never fails the run, blocks an approval dispatch, or destroys
  its terminal result, and the approval timeout is a wall-clock
  deadline for the whole batch, including the synchronous Lua approval
  handler, which runs under an instruction hook so a busy-waiting
  handler is interrupted and denied at the deadline. `tool_events()`
  returns the Runtime-wide log in recording order, bounded to the most
  recent 1024 events across every turn and stream. Agent option
  collisions are rejected in both SDKs: a `chatOptions` entry using an
  agent policy key, and an unknown Aitheron configuration option in
  JavaScript, fail naming the key instead of overwriting or dropping
  the declared policy.
- The extension processor, declaration validation, and loader now
  enforce one contract (#346, #361). The processor validates the
  manifest and the typed function declaration against the same contract
  the Runtime loader enforces, so a declaration the loader would reject,
  an unknown declaration or type option, an `array` without `items`,
  empty table `fields`, inverted or mistyped `min` and `max` bounds, a
  non-boolean `optional`, an invalid function or field name, fails the
  compile with the loader reason instead of generating an interface for
  an extension that can never load. The literal parser mirrors Lua
  string escapes and numerals; a literal it cannot represent exactly,
  such as a string that is not valid UTF-8, is rejected explicitly
  instead of being read as a different value. The JavaScript type
  generator applies the same declaration validation. The generated
  identity is checked against the declaration document before the
  extension is loaded, so a different build fails naming the divergent
  field without `initialize` or `start` ever running. Registration
  during `initialize` and `start` is transactional: when loading fails
  at any point after `initialize` begins, the instance is shut down
  when one was returned and every provider, tool, token counter, hook,
  and event callback registered during the load is rolled back, so no
  partial registration remains and the load can be retried once the
  cause is fixed. The extension directory is on `package.path` only
  while extension code runs, including operations, the shutdown hook,
  and provider factory resolution at Runtime start, and is restored
  afterwards, so one extension cannot shadow another extension or host
  modules outside its own calls. LuaRocks tree paths are scoped the
  same way.
- Retrieval and service hardening from the final audit (#352, #353,
  #354). Metadata keys starting with `aither_` are reserved for the
  Runtime; indexing input that sets one is rejected on every surface,
  and the standalone service returns `400` `invalid_request` for it,
  while stored documents keep their reserved metadata and filters may
  still match on it. `delete_documents` deletes each requested ID in
  every form it was indexed, the plain entry and every chunk stamped
  with that ID, and counts requested IDs that had something removed,
  never chunks. The durable outbox queues `delete_matching` like
  `delete`, preserving order behind queued upserts and returning zero
  while queued. One embedding batch is one embedding space: a provider
  that answers part of a batch with a different model or dimension
  count fails the batch before anything is written, and a zero
  embedding vector is rejected at the provider boundary. Chunking never
  splits a UTF-8 character, even when the window is smaller than the
  first character. An explicitly configured `nativeAddonPath` or
  `AITHER_NODE_ADDON` that does not exist, or is not a file, fails
  immediately naming the path instead of falling through to the next
  candidate. The service splits the query string from the request
  path, so probes such as `/healthz?probe=1` reach the public route
  and a query string does not change routing or authentication.
- Release mechanics, not shipped behavior (#348, #349, #351): the
  publish workflows guard the dispatch version and commit before
  publishing, the platform npm tarballs ship the Lua license, registry
  dependency snippets sync from `PUBLISHED_VERSION` instead of the tree
  version, and the README and Java guides name 0.8.0 as the latest
  published release while this tree is prepared for 0.9.0.

- Performance slices that keep the public contract (#373, deciding
  #258 for 1.0.0). The native worker pools hold twice the scheduler
  bound (`max_in_flight` in the Runtime, `max_concurrent_requests`
  in the service), so a replacement execution accepted by the
  scheduler is not rejected with transport `QUEUE_FULL` while a
  completing task still drains; `worker_count` still bounds
  parallelism. Blocking socket waits, including TLS, run in 100 ms
  slices so cancellation is observed promptly instead of at the
  operation timeout, with timeout semantics unchanged. Transported
  arrays share one metatable per Lua state instead of allocating a
  shape tag per array, and the Java async chat path omits an empty
  options object instead of transporting it. Deterministic budgets
  gate the counted quantities in CI
  (`tests/runtime/lua/runtime/perf_budget_test.lua`): pool headroom,
  the shared array tag, 37 string keys crossing back to the SDK for
  one seeded turn, and at most 1,500 B of retained Lua heap per
  seeded resident. The owner-queue decomposition and the #258
  decision are recorded in `docs/performance.md`.
- First success needs no key and no Ollama (#374). Both quickstarts
  ship a `Hello` program that runs the real Runtime tool loop
  against the scripted fake provider and prints the tool result;
  swapping in a real provider configuration is the only change to
  talk to a model. The README and both SDK guides lead with it.
  The quickstart build files pin the published 0.8.0 packages until
  0.9.0 ships, and CI tests both quickstarts against this tree: the
  Java quickstart against the packaged SDK version, the JavaScript
  quickstart `npm run check` against the local SDK with no
  published platform package shadowing the local addon.

## Breaking changes and removed APIs

The performance and adoption delta (#373, #374) adds no breaking
change and no migration: pool headroom, sliced cancellation waits,
the shared array metatable, and omitting empty options are internal
and contract preserving, and the no-key quickstart is additive.

- Service bearer tokens shorter than 32 bytes are rejected at
  startup, and the Java service client rejects them in
  `bearerToken(...)`. Migration: generate at least 32 random bytes,
  for example with `openssl rand -hex 32`, and update the service
  token file and clients together.
- Extension declarations no longer accept `optional` on array `items`
  or map `values`. An absent array item would be a hole in a dense Lua
  table and an absent map value would be a missing key, so neither can
  cross the transport. Migration: remove `optional` from `items` and
  `values`; model absence with an optional field on the containing
  table, or with a nullable element type declared on the field itself
  where the declaration language allows it.
- Generated Java extension interfaces are validated at load against the
  identity embedded at generation time: name, version, compatibility
  level, and declaration fingerprint. Loading a different build of the
  extension than the application was compiled against now fails at load
  naming the divergent field. Migration: rebuild the consumer after
  updating an extension, including additive updates.
- Cancellation semantics changed: cancelling now interrupts the
  in-flight provider request. Code that relied on a cancelled call
  completing in the background, or on retry or fallback after abort,
  must treat cancellation as terminal for that call.
- Persistence status and retry results changed shape in both SDKs
  (#305, closing #111). Java `retryPersistence()` and
  `retryPersistence(boolean)` now return
  `Map<String, PersistenceRetryResult>` instead of
  `Map<String, Map<String, Object>>`, and the `PersistenceStatus`
  record gained a `lastError` component between
  `oldestPendingSequence` and `bytes`, so direct construction and
  pattern matching over its components must be updated. JavaScript
  `retryPersistence()` now resolves to
  `Record<string, PersistenceRetryResult>` instead of
  `Record<string, JsonValue>`, and `PersistenceStatus` gained the
  optional `last_error` field. In Lua, `Runtime:retry_persistence()`
  returns only `attempted`, `delivered`, `remaining`, and the
  optional `last_error` per capability; the internal
  `last_delivered_*` flush fields no longer leak into the public
  result. Migration: read the typed fields (`attempted`, `delivered`,
  `remaining`, `lastError` in Java, `last_error` in JavaScript and
  Lua) instead of indexing generic maps, and pass `lastError` when
  constructing `PersistenceStatus` directly.

- The in-memory VectorStore no longer locks to the first entry's
  dimensions. Entries from different embedding spaces coexist and search
  only compares vectors with the query dimensions, which is what makes
  in-place embedding migration possible there. Code that relied on a
  dimension-mismatch error from the in-memory store to catch a model
  change should run `embedding_index_status` instead; fixed-dimension
  stores (PostgreSQL, Qdrant) still reject other dimensions, now with a
  structured `dimension_mismatch` error naming the migration path.

- Retrieve options are a closed set. Lua `retrieve`/`retrieve_async`,
  JavaScript `retrieve`, and HTTP `POST /v1/retrieve` now reject unknown
  options or fields instead of ignoring them, and the TypeScript
  `RetrieveOptions` type lost its index signature, so passing an
  unrecognized option is a compile error in TypeScript and a runtime
  error elsewhere. Migration: remove unknown options; use only `limit`,
  `filter`, and `min_score`. Custom VectorStore adapters that want the
  new threshold must declare `supports_min_score = true` and honor
  `options.min_score` inclusively in their own score scale; without the
  declaration, `min_score` calls fail explicitly.

- Audio parts with `audio/ogg` or `audio/flac` media types now fail
  central validation with `invalid_content`, and the TypeScript
  `ContentPart` union no longer lists them. No bundled provider could
  represent those formats, so they were accepted centrally and then
  rejected per provider. Migration: transcode to wav or mp3, or send
  the audio through a custom provider outside the typed content
  contract. On Anthropic and OpenAI-compatible, setting
  `max_output_tokens` and `max_tokens` to different values in one call
  now fails explicitly instead of one silently winning; pass one name,
  or the same value for both.
- Configuration is a closed set (#355, #360). Unknown keys in Runtime
  configuration, host configuration, `concurrency`, `tools`, and
  Aitheron configuration now fail at construction or creation instead
  of being silently dropped. In JavaScript, combining native adapter
  options with a supplied `adapter` in `createRuntime` fails, an
  unknown Aitheron configuration option fails, and a `chatOptions`
  entry using an agent policy key (`max_steps`, `max_tool_calls`,
  `max_total_tokens`, `max_duration_ms`, `approval`, `tool_retries`,
  `on_event`) fails instead of overwriting the declared agent policy.
  The TypeScript `RetrieveOptions.limit` is required. Migration:
  remove or rename unknown keys to the supported names the error
  lists, pass native options to `new NapiAdapter(...)` when supplying
  an adapter, set agent policy on the agent run options instead of
  `chatOptions`, and always pass `limit` to `retrieve`.
- Extension loading is stricter and scoped (#361). A manifest or typed
  declaration the loader would reject now also fails the Java compile
  in the annotation processor and the JavaScript type generation, with
  the loader reason. The generated identity is checked before
  `initialize` or `start` run, a failed load rolls back every
  registration made during it, and the extension directory and
  LuaRocks tree paths are on `package.path`/`package.cpath` only while
  extension code runs, not after loading returns. Migration: fix the
  declaration to the loader contract, rebuild the consumer after
  updating an extension, and require internal modules during
  `initialize` and capture them in callbacks the Runtime invokes later
  (hooks, tools, token counters, event callbacks), because the
  extension directory is not on the search path when they run.
- Reserved retrieval metadata and explicit native paths (#352, #353,
  #354). Indexing input with a metadata key starting with `aither_`
  is rejected on every surface, with `400` `invalid_request` from the
  standalone service; stored documents and metadata filters are
  unaffected. An explicitly configured `nativeAddonPath` or
  `AITHER_NODE_ADDON` that does not exist, or is not a file, fails
  immediately instead of loading a different addon. Migration: rename
  caller metadata keys out of the `aither_` prefix, and point explicit
  native paths at the addon that should actually load or remove them
  to use candidate resolution.

- The Java public API is frozen for 1.0.0 (#356, #357), recorded in
  `docs/java-api-freeze.md` with the checked-in listing at
  `sdks/aither-java/api/java-api.txt` enforced in CI. Runtime failures
  now throw `io.aither.sdk.error.AitherException` with a structured
  `AitherErrorCode`, category, and retryable flag instead of
  `IllegalStateException` with the code only in the message; messages
  no longer carry the `Aither invoke failed: <method>:` or leading
  `code:` prefixes. Closed-set record components are enums instead of
  strings beside an enum (`ChatMessage.role`, `ChatStreamEvent.type`,
  `ContentPart.type`, `AgentEvent.type`,
  `ObservabilityEvent.outcome` and `stopReason`), `typedRole()` and
  `typedType()` are removed, `AitherRuntime.stop(Map)` is
  `stop(RuntimeStopMode, Duration)`, `ServiceException.errorCode()`
  returns the structured code with `rawErrorCode()` for the wire
  string, and `AgentRunError` carries the structured code plus
  `rawCode`. Public packages are `@NullMarked` with `@Nullable`
  where null is contractual, adding the annotations-only JSpecify
  dependency. Migration: catch `AitherException` and branch on
  `code()` instead of message text, compare enum components against
  constants, and see the freeze document for the full registry and
  migration list.

The explicit-path `loadExtension(String, Class)` overload and the
dynamic proxy path for runtime-discovered extensions remain valid.

## Maven Central quota check

December 2026 usage for `io.github.watashi-00` before this release:
11 of 12 releases, 112.1 of 150 MB, 456 of 1,000 files. Remaining:
one release, 37.9 MB, 544 files. Limits reset with the calendar month
on 2027-01-01.

The Java publish is one reactor deploy producing one deployment bundle
with all five components: `aither-sdk`, `aither-service-client`,
`aither-spring-boot-starter`, `aither-spring-ai`, and
`aither-maven-plugin`. The unsigned bundle is gated in CI at 60 files
and 16 MiB. A signed rehearsal bundle measured 80 files and
13,648,359 bytes, against the published 0.8.0 deployment measured at
the destination at 13,453,289 bytes across 64 files for four
components; the fifth component and the annotation processor classes
inside `aither-sdk` account for the difference. That fits the
remaining December quota of one release, about 37.9 MB, and 544 files,
so a December release does not need the grace period. The margin is
in bytes and files, not in releases: only one December release
remains, so there is no room for an extra failed deployment in
December. A failed deployment means waiting for the January reset or
spending the grace period deliberately, not retrying blindly.

## Validation before tag

- Candidate builds from this branch validated in AitherTest on the
  maintainer machine, not published packages. The RAG delta merged
  after that round (#322, #324, #325, #326, #331, #333) was
  validated the same way against local candidate builds of merged
  main in both SDKs: chunking and metadata filter, inclusive
  `min_score`, `openai_compatible` embeddings against a local
  server, PostgreSQL embedding migration and reindex, and
  cancellation, plus the series 2 evaluation rerun reproducing the
  recorded numbers. That round found JavaScript empty results
  returning `{}` instead of `[]`, fixed in #334 and revalidated
  against the merged main. The caveat delta after that round
  (migration tombstones #336, retrieval corpus v2 #337, sliced
  worker backoff #338, lockfile guard #339) and the final delta
  (automated post-publish lockfiles #340, second embedding model
  and Qdrant exact search #341, tombstone pruning #342, conditional
  Qdrant prune and tombstone indexes #344) were validated the same
  way against local candidate builds of merged main in both SDKs,
  including tombstone prune inside and past the retention window on
  PostgreSQL and live Qdrant, with pointers restored to the
  published 0.8.0 packages after each round.
- Full CI green on the preparation pull request, checks listed before
  merge. The only accepted red is `docker-service` failing on a Docker
  Hub 429, rerun on that job only.
- Central bundle measured from the CI artifact against the quota
  above: signed rehearsal bundle at 80 files and 13,648,359 bytes.
- The Windows Lua build cache keyed by the pinned Umbra commit was
  proven to hit in the workflow log, so the Windows `lua55.dll` path
  does not rebuild Lua from scratch on every run.
- No tag, no registry publish, and no Maven Central deployment from
  the preparation pull request.
- After the registries serve 0.9.0, a follow-up pull request sets
  `PUBLISHED_VERSION` to 0.9.0, reruns `scripts/sync-version.py` so
  the registry dependency snippets in the Java SDK, Spring, and
  quickstart guides move from 0.8.0 to 0.9.0, and drops the
  not-yet-published labels; until that publish, those guides name
  0.8.0 as the latest published release. The same rerun moves the
  quickstart build pins (`examples/quickstart/javascript/package.json`
  and `examples/quickstart/java/pom.xml`) from 0.8.0 to 0.9.0; that
  follow-up also regenerates
  `examples/quickstart/javascript/package-lock.json` with
  `npm install --package-lock-only` in that directory so its resolved
  and integrity entries match the 0.9.0 pin, and verifies both
  quickstarts resolve against the published 0.9.0 packages.
- Candidate validation triage resolved: the Node 26 abort during retry
  backoff was a stale native build without the cancellation check, and
  the Runtime now fails explicitly on that mismatch instead of
  silently sleeping through the backoff.

## 1.0.0 stability checklist

Work between the 0.9.0 release and 2027-01-01, when the Maven Central
quota resets:

- [x] Decide issue #258, enum codes, bitfields, and present-fields-only
      transports: deferred explicitly past 1.0.0 with compatibility
      living only in the SDKs. The counted per-turn baseline, the
      owner-thread queue decomposition, the resident memory sum
      across Java, Lua, and native, and the revisit criterion are
      recorded in `docs/performance.md`; the internal transport work
      can land in 1.x behind the frozen public API, and only
      removing public string-typed surface would need a major
      version. Contract-preserving slices (shared array metatables,
      empty options not transported, native pool headroom, sliced
      cancellation waits) landed with deterministic CI budgets.
- [ ] Freeze the public API surface per SDK: Java, JavaScript and
      TypeScript, Lua runtime, C ABI, HTTP service, and the extension
      manifest contract, each with its compatibility boundary written
      in `docs/sdk-contract.md`.
- [ ] SDK interface redesign pass: minimal production example at most
      15 useful lines in Java and JavaScript, typed builders, shutdown
      helpers, and no legacy surface left beside the new path.
- [ ] Clean differential benchmark table on an idle machine, same
      harness and competitor configurations, updating
      `docs/performance.md` and the site numbers together.
- [ ] External validation: at least one real consumer or contributor
      flow exercised end to end against the frozen candidate, recorded
      honestly including where it hurt.
- [ ] Umbra stays stock Lua 5.5.1 in Aither builds until 1.0.0 ships.
      Language changes, integrated transport experiments, and optional
      optimized builds start only after that, each gated on measured
      gain in the same benchmark.
- [ ] Release mechanics rehearsed: one deployment bundle, quota
      measured before tag, manual Maven Central Publish step, lockfile
      regeneration pull request opened automatically after npm
      publish, site rebuild check as a post-release step.
