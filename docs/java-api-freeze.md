# Java API freeze for 1.0.0

This document records the freeze decision for the Java SDK public
surface (#356) and the typed error contract that had to land before
freezing it (#357). It applies to the tree that introduced it, on top
of `main` at `de045fb` (0.9.0 prepared, not tagged). The TypeScript
surface freezes separately; nothing here promises TypeScript shapes.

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
enum by `scripts/java-api-snapshot.py --check`.

| Wire code | Category | Retryable |
| --- | --- | --- |
| `invalid_input` | INVALID_INPUT | false |
| `invalid_agent_options` | INVALID_INPUT | false |
| `unsupported_content` | INVALID_INPUT | false |
| `invalid_content` | INVALID_INPUT | false |
| `invalid_structured_output` | INVALID_INPUT | false |
| `invalid_configuration` | CONFIGURATION | false |
| `provider_factory_invalid_entry` | CONFIGURATION | false |
| `registry_duplicate` | CONFIGURATION | false |
| `registry_frozen` | CONFIGURATION | false |
| `registry_invalid_entry` | CONFIGURATION | false |
| `registry_invalid_name` | CONFIGURATION | false |
| `runtime_not_started` | LIFECYCLE | false |
| `runtime_closed` | LIFECYCLE | false |
| `runtime_already_started` | LIFECYCLE | false |
| `busy` | LIFECYCLE | true |
| `provider_connection_failed` | PROVIDER_CONNECTION | true |
| `provider_auth_failed` | PROVIDER_AUTH | false |
| `rate_limited` | PROVIDER_RATE_LIMIT | true |
| `provider_error` | PROVIDER | true |
| `provider_unavailable` | PROVIDER | true |
| `upstream_error` | PROVIDER | true |
| `circuit_open` | PROVIDER | true |
| `timeout` | TIMEOUT | true |
| `request_timeout` | TIMEOUT | true |
| `deadline_exceeded` | TIMEOUT | false |
| `tool_timeout` | TIMEOUT | true |
| `approval_timeout` | TIMEOUT | false |
| `cancelled` | CANCELLATION | false |
| `tool_failed` | TOOL | false |
| `tool_not_available` | TOOL | false |
| `invalid_tool_result` | TOOL | false |
| `host_tool_call_id_mismatch` | TOOL | false |
| `host_tool_result_required` | TOOL | false |
| `invalid_tool_approval` | TOOL | false |
| `approval_denied` | TOOL | false |
| `approval_handler_error` | TOOL | false |
| `max_steps_exceeded` | TOOL | false |
| `tool_budget_exhausted` | TOOL | false |
| `token_budget_exhausted` | TOOL | false |
| `limit_exceeded` | TOOL | false |
| `hook_failed` | TOOL | false |
| `hook_aborted` | TOOL | false |
| `persistence_failed` | PERSISTENCE | true |
| `store_unavailable` | PERSISTENCE | true |
| `persistence_pending` | PERSISTENCE | true |
| `capacity_exceeded` | PERSISTENCE | false |
| `not_found` | PERSISTENCE | false |
| `retrieval_error` | RETRIEVAL | true |
| `dimension_mismatch` | RETRIEVAL | false |
| `vector_dimension_mismatch` | RETRIEVAL | false |
| `chunking_unsupported` | RETRIEVAL | false |
| `prune_unsupported` | RETRIEVAL | false |
| `target_conflict` | RETRIEVAL | false |
| `extension_error` | EXTENSION | false |
| `extension_declaration_mismatch` | EXTENSION | false |
| `invalid_request` | SERVICE | false |
| `service_busy` | SERVICE | true |
| `not_ready` | SERVICE | true |
| `service_unavailable` | SERVICE | true |
| `service_error` | SERVICE | true |
| `invalid_runtime_response` | INTERNAL | false |
| `internal_error` | INTERNAL | false |
| `unknown` | UNKNOWN | false |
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
