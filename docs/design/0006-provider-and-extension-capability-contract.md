# ADR 0006: Provider and extension capability contract

- Status: Accepted
- Date: 2026-12-07
- Scope: Provider interoperability, Runtime tools, and extension access

## Context

The Runtime has named provider registries per capability, currently including
chat, embeddings, and persistence. Chat providers return a normalized response
and may declare optional support for tools, structured output, and worker
transport. Ollama and OpenAI provide built-in chat and embedding adapters. A
provider-neutral HTTP helper handles transport details while each adapter maps
its own API payloads.

Extensions receive the live Runtime during initialization and lifecycle
callbacks. They are trusted Lua code in the Runtime's Lua state, not a
sandbox. Extension capability declarations describe operations that an
extension provides; they do not grant or restrict access to Runtime methods.
Tools are separately default-deny and require host configuration.

The Lua Runtime, Java SDK, JavaScript SDK, HTTP service, and extension surface
do not expose identical event types or typed operations. Their current
differences need to be explicit before adding providers or expanding tool
callbacks.

## Decision

1. Keep provider registries scoped by capability. A provider name may be
   registered for chat, embeddings, or both, and support for one capability
   does not imply support for another. Keep one built-in provider catalog as
   the source of provider modules and their supported capabilities; factories
   and Runtime registries must consume that catalog.
2. Keep normalized Runtime contracts independent of provider wire formats.
   Provider adapters own endpoint selection, payload and response mapping,
   streaming details, and provider-specific options. Unsupported optional
   features must fail explicitly before a request rather than silently
   degrading.
3. Share only wire-neutral transport behavior such as HTTP, authentication
   handling, limits, cancellation, and SSE parsing when multiple adapters
   need the same semantics. Do not introduce a universal provider base that
   erases API-specific behavior; extract common code from demonstrated
   duplication and verify it through provider conformance tests.
4. Implement OpenAI chat and embeddings as separate capability adapters.
   OpenAI chat uses the Responses API; embeddings use the Embeddings API.
   Implement Anthropic chat through its versioned Messages API; do not imply
   Anthropic embedding support. Record endpoint and API-version choices in
   provider-specific design notes before implementation.
5. Preserve the current extension trust model for this milestone. An
   extension receives the same Runtime object, subject to Runtime lifecycle
   requirements. Only documented public Runtime methods are a supported
   contract; internal module paths are not. Extension-provided capability
   metadata is descriptive, not an access-control mechanism. A restricted
   extension permission model would require a separate security design.
   Extensions must load before Runtime start when they register providers.
   Unknown named chat providers are resolved at start, after extensions have
   had the opportunity to register them; unresolved names fail explicitly.
6. Document extension lifecycle callbacks, Runtime hooks, and streamed events
   as distinct mechanisms. There is no general Runtime-wide event bus.
   Host-granted tool permissions remain default-deny. Internal tool events
   remain unavailable through the standalone HTTP service.
7. Keep each SDK's typed surface explicit. Generic C Shim dispatch or a
   language-specific escape hatch does not make an otherwise undocumented
   Runtime method a supported SDK API.
8. Represent provider, transport, timeout, and capacity failures with
   structured Aither errors. Service HTTP status mapping must use the error
   category and status, not provider names or message text. Keep ordinary
   errors from custom providers compatible, but classify them generically
   unless they use the structured error contract.
9. Keep only the cross-provider catalog and registry at the providers root.
   Put genuinely shared implementations in `providers/commons/`, and group
   each concrete provider's adapters and helpers under its own directory.

## Consequences

- Provider implementations can share transport and conformance behavior
  without duplicating Runtime normalization or conflating provider APIs.
- OpenAI can provide chat and embedding adapters independently; Anthropic is
  represented as a chat provider unless a supported embedding capability is
  separately established.
- Extensions can use documented Runtime operations but remain trusted code.
  Declared extension capabilities must not be presented as method-level
  permissions. Providers registered by extensions are available before
  Runtime start, and unresolved provider names fail during startup.
- Built-in provider capabilities have one catalog source, and structured
  upstream errors retain their category and status through service responses.
- Provider factories validate each constructed instance against its capability
  contract before Runtime preparation or startup can continue.
- Provider-specific modules have clear directory ownership; shared provider
  infrastructure remains isolated in `providers/commons/`.
- SDK and extension documentation must identify which event and callback
  types each surface actually exposes.
- Existing provider configuration and Runtime behavior remain compatible
  while the conformance suite determines whether capability metadata needs a
  more structured representation.

## Test plan

- Extend the existing provider conformance suite for normalized chat
  responses, streaming, tool calls, structured output negotiation, errors,
  cancellation, and deadlines.
- Add embedding conformance cases for single and batch responses, ordering,
  dimensions, and provider errors.
- Test shared SSE parsing for event names, multi-line data, IDs, comments,
  empty data, and incomplete final events.
- Use deterministic local fake endpoints for protocol tests; live credentials
  and provider services are optional and must not be required by CI.
- Verify extensions can register providers, tools, and hooks before Runtime
  start, that the service loads extensions before starting Runtime, that
  unresolved provider names fail, that host tool permissions are enforced, and
  that documented stream events match each SDK's typed event model.
- Verify provider HTTP, transport, timeout, and capacity failures preserve
  their structured categories and map to the intended service status codes.
- Check that provider secrets, prompts, tool arguments, and tool results are
  not exposed in logs or internal tool event payloads.

## References

- [SDK contract](../sdk-contract.md)
- [Extension guide](../extensions.md)
- [Provider factory](../../src/aither/providers/factory.lua)
- [Runtime provider and tool contracts](../../src/aither/core/config/init.lua)
