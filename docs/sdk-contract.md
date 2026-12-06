# Public API and SDK contract

This document defines the current public surfaces and compatibility policy for
the upcoming SDK work tracked by
[issue #60](https://github.com/watashi-00/Aither/issues/60). It does not
promise backward compatibility for the current 0.x APIs; the 1.x stability
guarantee is described below. The remaining cross-SDK design decisions are
listed explicitly before the contracts are frozen.

## Public surfaces

| Surface | Current contract |
| --- | --- |
| Lua Runtime | `require("aither").new(config)` creates the shared Runtime. Its documented API covers lifecycle, chat and streaming, embeddings, retrieval and indexing, persistence status, extensions, and opt-in Aitherons. |
| Native C Shim | `native/include/aither/shim.h` defines a generic host boundary, not a second typed SDK. It currently reports `AITHER_SHIM_ABI_VERSION` 1. |
| Java SDK | `io.aither.sdk.*` provides typed embedded-Runtime APIs. `io.aither.sdk.internal.*` is implementation detail. The optional `aither-service-client` artifact provides `AitherClient`. |
| Standalone HTTP service | A narrower `/v1` API for health, embeddings, indexing, retrieval, metrics, and persistence status. It is not equivalent to the embedded Runtime API and currently has no chat route. |
| Lua extensions | Extension manifests declare an `aither_api` compatibility range; the current extension contract uses API major version 1. |

These are separate compatibility surfaces. A version for one surface does not
implicitly version or guarantee another. The HTTP service's local-only network
and authentication behavior is documented in [service.md](service.md); the
extension contract is in [extensions.md](extensions.md).

## Current capability coverage

| Capability | Lua Runtime | Native C Shim | Java typed API | Standalone HTTP |
| --- | --- | --- | --- | --- |
| Chat and streaming | Yes | Generic Runtime dispatch | Yes; pull-based | Not exposed |
| Embeddings and batches | Yes | Generic Runtime dispatch | Yes | Yes |
| Indexing and retrieval | Yes, including delete when the store supports it | Generic Runtime dispatch | Index and retrieve are typed; no typed delete method | Index and retrieve |
| Aitherons and sessions | Aitherons plus an independent SessionStore | Generic Runtime dispatch | Resident Aitherons; no typed SessionStore configuration | Not exposed |
| Extensions | Load, inspect capabilities, and invoke operations | Generic Runtime dispatch | Load and invoke operations | No extension invocation route |

The standalone HTTP routes for these operations are `POST /v1/embeddings`,
`POST /v1/documents/index`, `POST /v1/retrieve`, and
`GET /v1/persistence`. Health and metrics endpoints are operational routes;
their request and response details are in [service.md](service.md).

This table describes current surfaces, not a requirement that every binding
implement every capability on day one. Each SDK must document its supported
subset and must not silently change the semantics of the operations it does
expose. Java's generic `AitherRuntime.invoke(...)` is an advanced escape hatch;
it does not make an otherwise undocumented method part of the stable typed API.

## Data and operation semantics

- **Configuration:** the host selects providers and models; Aither does not
  bundle model weights. Lua and Java configure chat, embedding, and storage
  providers independently. Provider options are provider-specific; there is
  not yet a shared schema for them. A `SessionStore` and `VectorStore` are
  independent capabilities.
- **Chat:** messages use `system`, `user`, `assistant`, or `tool` roles.
  Content may be text or provider-supported structured content; provider
  fields can pass through. The normalized response contains an assistant
  message and model, with finish reason and usage when available. Stateless
  chat uses only the history supplied for that request.
- **Embeddings:** a result contains a model name and a dense vector of finite
  numbers. Batch embedding preserves input order, returns an empty list for
  empty input, and fails the whole operation if an item fails. The Runtime
  uses a provider's native batch method when available and otherwise embeds
  inputs sequentially.
- **Retrieval:** documents require non-empty IDs and text and may include
  metadata. Search results preserve adapter ranking order and have finite,
  adapter-defined scores; score scales are not comparable across stores.
  Invalid data and adapter failures are errors, not empty-result fallbacks.
- **Extensions:** manifests declare an `aither_api` range. The Runtime can
  load one or more trusted Lua extensions, report declared capabilities, and
  invoke named operations or capability operations. The extension contract
  passes one argument table to each operation.

See the [Java SDK guide](../sdks/java/README.md),
[retrieval guide](retrieval.md), [persistence guide](persistence.md), and
[concurrency guide](concurrency.md) for implementation-specific details.

## Lifecycle, streaming, and concurrency

- The Lua Runtime is created, started, and stopped by its host. Operations
  require a running Runtime. Aitheron management is opt-in; each Aitheron is
  created explicitly, can have its history cleared, and is destroyed
  separately from deleting a persistent session. With a SessionStore, the
  host supplies a stable `session_id`; destroying the resident Aitheron does
  not delete that session, and deleting an active session is rejected.
- A chat stream produces `delta` events followed by a `completed` event with
  the normalized response. Lua and Java expose pull-based streams; reads can
  block. Closing a stream requests cancellation and discards an incomplete
  Aitheron turn. Prompt cancellation depends on the active provider transport
  honoring cancellation.
- `timeout` limits an individual transport operation. `total_timeout` limits
  the whole provider request and defaults to `timeout`; both are expressed in
  seconds in the Lua and Java configurations.
- Calls on one C Shim handle must be serialized by the host. The Java embedded
  Runtime routes Lua operations through an owner executor. The service client
  documents its own thread safety; that guarantee does not automatically apply
  to other clients. There is not yet a single cross-SDK concurrency guarantee.

## C Shim value and ownership rules

The current Shim accepts null, booleans, finite numbers, UTF-8 strings, arrays,
string-keyed objects, and light userdata inputs. Inputs are borrowed; returned
values and errors are owned and must be cleared with their matching functions.
The bootstrap factory receives host configuration and returns a Lua Runtime.
These rules are defined in the public
[Shim header](../native/include/aither/shim.h).

The Shim returns distinct statuses for invalid arguments, Lua errors, invalid
responses, and allocation failures. The error message is owned as well.

The generic value format does not define host-language callback semantics or
make every method reachable through `aither_shim_invoke` a supported SDK API.
The supported host-level contract is the documented and typed surface for each
SDK.

## Error behavior

Lua validation, provider, and adapter failures are raised to the caller.
Asynchronous scheduler submission can additionally return `nil` and a bounded
error code when it cannot accept work. The C Shim maps boundary failures to its
status enum. Java argument validation uses Java exceptions; Runtime failures
propagate as runtime exceptions, with checked failures wrapped by the SDK.
The HTTP service returns JSON error codes and HTTP statuses, and intentionally
redacts internal provider details. These mappings are not yet a shared
cross-language error taxonomy; new SDKs should preserve failure-vs-success
behavior and document their language-specific representation.

## Compatibility policy

- **Before 1.0:** public APIs may change incompatibly between releases. Each
  breaking change must be called out in release notes with migration guidance.
  Avoid compatibility aliases that are already known to be unused; do not add
  deprecation periods by default.
- **At and after 1.0:** use Semantic Versioning per published SDK package.
  Breaking public API or behavior changes require a major version; compatible
  additions use a minor version; compatible fixes use a patch version.
- **Independent protocols:** version the C ABI, HTTP routes, and extension
  manifest API according to their own compatibility rules. A breaking HTTP
  contract requires a new route major; a breaking extension API requires a new
  `aither_api` major. An incompatible C header layout, enum, or function
  contract increments `AITHER_SHIM_ABI_VERSION`. Extend structs only through
  their defined size/version mechanism; otherwise use a new ABI version. Keep
  each rule explicit rather than inferring it from an SDK package version.
- **Public versus internal:** only documented, exported APIs are supported.
  Implementation packages, scheduler plumbing, and undocumented methods
  reachable through the generic Shim may change without being treated as
  supported public APIs.

## Decisions needed before SDK contracts are frozen

1. Define shared value shapes for chat content, options, metadata, and errors
   where Lua, JavaScript, and Python currently use different type systems.
2. Decide the cross-SDK async, cancellation, timeout, and concurrency
   guarantees. The current C Shim serializes calls per handle, Java streams
   are pull-based, and the standalone service is a narrower HTTP client.
3. Define which Runtime capabilities are required in each SDK and which are
   intentionally unavailable through the standalone service.

TypeScript declarations should describe the JavaScript SDK rather than become
a separately implemented runtime. Node is the first JavaScript adapter;
Electron, Bun, and Deno should reuse the shared JavaScript implementation with
runtime-specific adapters as needed.
