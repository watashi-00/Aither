# Java API freeze for 1.0.0

This document records the freeze decision for the Java SDK public
surface (#356) and the typed error contract that had to land before
freezing it (#357). The Java surface froze on 2026-12-26 in merge
commit `b11f2f251c3c267d2e654c9a7017edddb900ad88` (#368), on top of
`main` at `de045fb` (0.9.0 prepared, not tagged). The listing shipped
in 1.0.0 is the listing in the 1.0.0 tree, which also records the
88-code error registry registered before the tag in #389. The
TypeScript surface freezes separately; nothing here promises
TypeScript shapes.

## What is frozen

The checked-in listing at `sdks/aither-java/api/java-api.txt` is the
enumerated public surface of the five Java modules (runtime,
service-client, spring-boot-starter, spring-ai, maven-plugin),
generated from the compiled classes by
`scripts/java-api-snapshot.py`. CI regenerates it after packaging and
fails when a public symbol is added, removed, renamed, or changes
signature without the listing being updated in the same pull request.
Updating the listing is the deliberate act that declares an API
change; after this freeze, a breaking change to a stable symbol
needs an explicit decision recorded on #356 or a successor, not only
a pull request description.

Java examples in the guides compile in CI against the built SDK
(`scripts/check-java-guides.py`), so the documented API and the
frozen API are the same API. Blocks that use a type generated during
the reader's own build are marked `no-compile` and counted in the CI
output instead of being silently skipped.

## Classification

- **Stable**: everything in the listing outside the experimental
  section. In 1.x these symbols stay source and binary compatible;
  additions are minor, removals or signature changes are major.
  Enum constants may be added in a minor release, so exhaustive
  switches over SDK enums need a default branch.
- **Experimental**: `io.aither.sdk.testing` (FakeProvider scripts are
  open maps by design), `ExtensionCodegen` (build-time generation),
  and the raw escape hatches inside otherwise stable classes:
  `AitherRuntime.invoke`, `invokeUndeclaredExtensionOperation`,
  `invokeUndeclaredExtensionCapabilityOperation`,
  `extensionCapabilities`, `submitAsyncTool`, `submitAsyncStorage`,
  `completeAsyncTool`, `usageSnapshot`, `loadExtension(String, Map)`,
  `loadExtensions`, and `Aitheron.contextUsageSnapshot`. These may
  change in a minor release with a migration note. They exist because
  the values are defined by extensions, providers, or the Lua
  Runtime, not by the Java SDK.
- **Internal**: `io.aither.sdk.internal.*` and package-private types.
  Excluded from the listing, may change without notice, and no stable
  signature references them.

## Typed errors

Every Runtime, provider, store, extension, or service failure crosses
the Java boundary as `io.aither.sdk.error.AitherException`, carrying a
structured `AitherErrorCode` with its `AitherErrorCategory` and
retryable flag. The code is a field, never only a message prefix: the
JNI boundary converts the Shim message (`method: code: detail`)
through `AitherException.fromRuntimeMessage`, dropping the internal
method name and any Lua raise-site path. Messages are operator
detail, not contract, and never contain an internal file path or a
provider payload.

Caller argument validation still throws `IllegalArgumentException`
and null arguments throw `NullPointerException`, as usual in Java.
Async cancellation and timeout keep the JDK types
(`CancellationException`, `TimeoutException`) because
`CompletableFuture` cancellation itself produces them.

An unrecognized code from a newer Runtime degrades to
`AitherErrorCode.UNKNOWN` with the original wire string preserved in
`rawCode()`, instead of throwing a secondary error. Legacy Runtime
kinds (`transport`, `upstream_http`, `provider`, `runtime_error`,
`vector_store`, `invalid_arguments`, `http_error`) resolve to the
canonical code for the same failure, raw kind preserved.

`AitherClient.ServiceException` is an `AitherException`:
`errorCode()` returns the structured code, `rawErrorCode()` the wire
code the service sent, `statusCode()` and `requestId()` are
unchanged. `AgentRunError.code()` is the structured code with
`rawCode()` beside it; `AgentEvent.errorCode()` and
`ObservabilityEvent.errorCode()` are the structured code or null.

### Error code registry

Wire names never change in 1.x. The table is checked against the
registry, the TypeScript mirror, the Runtime emissions, and the
checked-in snapshot by `scripts/check-error-registry.py` in CI.
The same codes, categories, and retryable flags apply on the
TypeScript surface and in standalone service error bodies; the
host action is what the embedding application should do next.

| Wire code | Category | Retryable | Host action |
| --- | --- | --- | --- |
| `invalid_input` | INVALID_INPUT | false | Fix the argument and call again; do not retry unchanged |
| `invalid_agent_options` | INVALID_INPUT | false | Fix the agent run options and start a new run |
| `unsupported_content` | INVALID_INPUT | false | Remove or convert the unsupported content part |
| `invalid_content` | INVALID_INPUT | false | Fix the malformed content part and resend |
| `invalid_structured_output` | INVALID_INPUT | false | Retry with a stricter schema or repair the model output |
| `invalid_configuration` | CONFIGURATION | false | Fix the host configuration before starting the Runtime |
| `provider_factory_invalid_entry` | CONFIGURATION | false | Fix the provider factory entry in host configuration |
| `registry_duplicate` | CONFIGURATION | false | Register each name once; remove the duplicate registration |
| `registry_frozen` | CONFIGURATION | false | Register before the registry freezes, usually at startup |
| `registry_invalid_entry` | CONFIGURATION | false | Fix the registry entry shape in host configuration |
| `registry_invalid_name` | CONFIGURATION | false | Use a valid registry name |
| `registry_unknown` | CONFIGURATION | false | Check the name against the registered entries |
| `runtime_not_started` | LIFECYCLE | false | Start the Runtime before calling it |
| `runtime_closed` | LIFECYCLE | false | Create a new Runtime; a closed one cannot reopen |
| `runtime_already_started` | LIFECYCLE | false | Start the Runtime once and reuse it |
| `busy` | LIFECYCLE | true | Wait for the in-flight operation, then retry |
| `provider_connection_failed` | PROVIDER_CONNECTION | true | Check the provider is running and base_url is right, then retry |
| `provider_auth_failed` | PROVIDER_AUTH | false | Fix the provider credentials; retrying unchanged will fail |
| `rate_limited` | PROVIDER_RATE_LIMIT | true | Back off, honoring Retry-After when present, then retry |
| `provider_error` | PROVIDER | true | Retry with backoff; if it persists, inspect the provider |
| `provider_unavailable` | PROVIDER | true | Retry with backoff or fail over to another provider |
| `upstream_error` | PROVIDER | true | Retry with backoff; check provider status if it persists |
| `circuit_open` | PROVIDER | true | Wait for the circuit breaker cooldown, then retry |
| `usage_unavailable` | PROVIDER | false | Drop the token budget or use a provider that reports usage |
| `timeout` | TIMEOUT | true | Retry, or raise the timeout if the operation is legitimately slow |
| `request_timeout` | TIMEOUT | true | Retry, or raise the request timeout |
| `deadline_exceeded` | TIMEOUT | false | Start a new run with a larger deadline if the work still matters |
| `tool_timeout` | TIMEOUT | true | Retry, or raise the host tool timeout |
| `approval_timeout` | TIMEOUT | false | Ask again and decide within the approval timeout |
| `cancelled` | CANCELLATION | false | Do not retry automatically; the caller cancelled on purpose |
| `tool_failed` | TOOL | false | Inspect the host tool failure; fix the tool or its input |
| `tool_not_available` | TOOL | false | Allowlist the tool or stop offering it to the model |
| `invalid_tool_result` | TOOL | false | Return a JSON-serializable result from the host tool |
| `host_tool_requires_stream` | TOOL | false | Use the streaming chat path with host tool dispatch |
| `invalid_host_tool_result` | TOOL | false | Submit a well-formed host tool result envelope |
| `host_tool_call_id_mismatch` | TOOL | false | Submit the result for the pending call id |
| `host_tool_result_required` | TOOL | false | Submit a result for every pending host tool call |
| `invalid_tool_approval` | TOOL | false | Return a valid approval decision from the handler |
| `approval_denied` | TOOL | false | Do not retry the denied tool call without new approval |
| `approval_handler_error` | TOOL | false | Fix the approval handler; it threw or returned invalid data |
| `tool_approval_required` | TOOL | false | Supply an approval decision for the pending tool call |
| `tool_approval_call_id_mismatch` | TOOL | false | Decide on the pending call id, not a stale one |
| `max_steps_exceeded` | TOOL | false | Raise max steps or narrow the task so the loop terminates |
| `tool_budget_exhausted` | TOOL | false | Raise the tool call budget or narrow the task |
| `token_budget_exhausted` | TOOL | false | Raise the token budget or shorten the context |
| `limit_exceeded` | TOOL | false | Raise the configured limit or reduce the request size |
| `hook_failed` | TOOL | false | Fix the host hook that threw |
| `hook_aborted` | TOOL | false | Respect the hook decision; change the hook policy to proceed |
| `persistence_failed` | PERSISTENCE | true | Check the store is reachable, then retry the operation |
| `store_unavailable` | PERSISTENCE | true | Retry with backoff or fail over to another store |
| `persistence_pending` | PERSISTENCE | true | Drain the outbox with retry_persistence, then continue |
| `capacity_exceeded` | PERSISTENCE | false | Raise store capacity or delete old records |
| `vector_store_capacity_exceeded` | PERSISTENCE | false | Raise vector store capacity or delete documents |
| `not_found` | PERSISTENCE | false | Check the identifier; the record does not exist |
| `retrieval_error` | RETRIEVAL | true | Retry with backoff; inspect the store if it persists |
| `dimension_mismatch` | RETRIEVAL | false | Reindex with the embedding model dimensions in use |
| `vector_dimension_mismatch` | RETRIEVAL | false | Reindex with the embedding model dimensions in use |
| `chunking_unsupported` | RETRIEVAL | false | Use a store that supports chunking or index whole documents |
| `prune_unsupported` | RETRIEVAL | false | Use a store that supports tombstone pruning |
| `target_conflict` | RETRIEVAL | false | Resolve the conflicting target content before migrating |
| `extension_error` | EXTENSION | false | Fix or remove the failing extension |
| `extension_declaration_mismatch` | EXTENSION | false | Reinstall the extension so it matches its declaration |
| `invalid_request` | SERVICE | false | Fix the request shape; do not retry unchanged |
| `chat_not_configured` | SERVICE | false | Configure a chat provider on the service |
| `content_too_large` | SERVICE | false | Reduce the message content size and resend |
| `headers_too_large` | SERVICE | false | Reduce the request headers and resend |
| `request_too_large` | SERVICE | false | Reduce the request body size and resend |
| `invalid_host` | SERVICE | false | Send the request to an accepted Host |
| `invalid_response_format` | SERVICE | false | Use a supported response format |
| `structured_output_unsupported` | SERVICE | false | Use a provider with structured output support |
| `tool_definitions_unsupported` | SERVICE | false | Register tools on the service instead of sending definitions |
| `tools_unsupported` | SERVICE | false | Use a provider with tool calling support |
| `host_tool_unsupported` | SERVICE | false | Run host tools through an embedded Runtime, not the service |
| `unsupported_agent_option` | SERVICE | false | Remove the unsupported agent option |
| `metadata_filter_unsupported` | SERVICE | false | Drop the metadata filter or use a store that supports it |
| `min_score_unsupported` | SERVICE | false | Drop min_score or use a store that supports it |
| `method_not_allowed` | SERVICE | false | Use the documented HTTP method for the route |
| `unsupported_media_type` | SERVICE | false | Send the documented content type, usually application/json |
| `unauthorized` | SERVICE | false | Send valid service credentials |
| `insufficient_scope` | SERVICE | false | Use credentials with the scope this route requires |
| `service_busy` | SERVICE | true | Back off and retry; the service is at capacity |
| `not_ready` | SERVICE | true | Wait for readiness, then retry |
| `readiness_unavailable` | SERVICE | true | Retry the probe; investigate the provider if it persists |
| `service_unavailable` | SERVICE | true | Check the service is running and reachable, then retry |
| `service_error` | SERVICE | true | Retry with backoff; inspect service logs if it persists |
| `invalid_runtime_response` | INTERNAL | false | Report a bug with the raw code; do not retry blindly |
| `internal_error` | INTERNAL | false | Report a bug with the raw code and message; retry once at most |
| `unknown` | UNKNOWN | false | Log the raw code and upgrade the SDK; treat as non-retryable |

## Closed enums instead of string fields

Closed-set wire values are the record components themselves, not a
`String` beside an enum with a `typedX()` accessor:

- `ChatMessage.role()` is `ChatMessage.Role`; the `String` role
  constructor is gone. Custom roles are rejected: the Runtime only
  defines system, user, assistant, and tool.
- `ChatStreamEvent.type()` is `ChatStreamEvent.Type`, including the
  `TOOL_CALL_STARTED` and `TOOL_CALL_FINISHED` events the stream
  already carried.
- `ContentPart.type()` is `ContentPart.Type`.
- `AgentEvent.type()` is `AgentEvent.Type`.
- `ObservabilityEvent.outcome()` is `ObservabilityEvent.Outcome` and
  `stopReason()` is `AgentStopReason`. Both degrade to an `UNKNOWN`
  constant for values from a newer Runtime; telemetry must never fail
  the operation it describes. `type()` and `operation()` stay open
  strings: span kinds are telemetry names a newer Runtime can extend.
- `AitherRuntime.stop(Map)` is `stop(RuntimeStopMode)`,
  `stop(RuntimeStopMode, Duration)`, and `stop()`.

Migration: compare against the enum constant instead of the wire
string, and use `wireName()` where the string form is needed.
`typedRole()` and `typedType()` are removed.

## Deliberate open-data surfaces

`Map` and `Object` remain only where the value is defined outside
the Java SDK, and each such surface is pinned by the listing:

- Provider and store configuration: `option(name, value)` builders
  and `options()` accessors on the provider/store configs and
  `ChatOptions`. Providers define their own options; the SDK cannot
  enumerate them without inventing a schema per provider.
- Host tool boundary: `AitherTool` handler arguments and results,
  `inputSchema`, `AgentApprovalRequest.arguments`. Tool schemas are
  host-defined JSON.
- Document metadata and retrieval filters: host-defined JSON values.
- `ChatMessage.content`: text, `List<ContentPart>`, or structured
  tool-result data. `parts()` and `textContent()` are the typed
  views.
- `ChatResponse.parsed`: schema-validated structured output, JSON
  shaped by the caller's schema.
- `AgentRunResult.messages` and `toolMessages`: the working
  transcript, including provider tool-call structure `ChatMessage`
  does not model, kept verbatim for replay.
- `ContentPart.providerState` and `ObservabilityEvent.payload`:
  opaque provider state and opt-in telemetry payloads.
- The experimental escape hatches listed above.

## Nullability

Public packages are `@NullMarked` (JSpecify): a reference type is
non-null unless annotated `@Nullable`. Nullable record components,
parameters, and returns are annotated where null is part of the
contract. The JSpecify dependency is annotations only, with CLASS
retention; no runtime behavior depends on it.

## Migration from 0.8.0 / prepared 0.9.0

- Catch `AitherException` instead of `IllegalStateException` for
  Runtime failures, and branch on `code()`, `category()`, or
  `retryable()` instead of matching message text. Messages no longer
  carry the `Aither invoke failed: <method>:` prefix or a leading
  `code:` prefix.
- `ServiceException.errorCode()` returns `AitherErrorCode`; use
  `rawErrorCode()` for the wire string.
- `AgentRunError` gained a `rawCode` component and its `code` is the
  enum; direct construction uses the `(rawCode, message, tool,
  callId)` constructor or the canonical one.
- Enum components and `stop(RuntimeStopMode, Duration)` as above.
- `ExtensionInterfaces` is package-private; it had no public methods.
