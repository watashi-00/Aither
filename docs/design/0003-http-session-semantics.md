# ADR 0003: Session semantics for the HTTP service

- Status: Proposed
- Date: 2026-12-07
- Scope: Standalone HTTP API and future Spring AI session integration

## Context

The standalone HTTP API is stateless: each request supplies the messages
needed for a chat operation. The Runtime can create resident Aitherons and use
a `SessionStore`, but the HTTP service exposes neither Aitheron management nor
session operations. A `SessionStore` persists completed turns; it does not by
itself define remote identity, authorization, in-memory residency, eviction,
or multi-instance behavior.

Adding a client-supplied session identifier without those semantics could
allow cross-user history access or imply persistence and lifecycle guarantees
that the service does not provide.

## Decision

Recommend **not adding session operations to the HTTP service in this
milestone**. The chat routes in ADR 0001 remain stateless: messages supplied
with a request are the complete context for that request, and the service
does not retain them as conversation history. Do not accept a session ID on
these routes or imply that service-level `SessionStore` configuration creates
an HTTP session API.

Keep the following design constraints for any later session API:

- Define explicit create, read/continue, delete, expiration, and capacity
  semantics before adding routes.
- Treat the session identifier as an opaque locator, not authorization.
  Bind every session to an authenticated principal or equivalent operator
  boundary; never permit cross-principal lookup or deletion.
- Specify whether state is resident, durable, or both; define restart and
  multi-instance behavior from the selected store's actual guarantees.
- Bound resident sessions, history bytes/messages, concurrent turns, and
  idle lifetime. Define behavior on capacity exhaustion and deletion of an
  active session.
- Commit a turn only after successful completion, and define cancellation,
  timeout, and retry behavior so a partial response is not mistaken for a
  completed turn.
- Keep provider/model/endpoint/credentials under trusted operator
  configuration; session clients supply conversation input, not provider
  configuration.

The ADR fixes no HTTP session contract. A future proposal must describe these
items and update the `/v1` contract before implementation.

## Alternatives considered

1. **Accept arbitrary client session IDs on stateless chat.** Rejected:
   ambiguous persistence and principal scoping can expose conversation state.
2. **Create resident Aitherons keyed by client IDs.** Rejected for now:
   requires bounded residency, eviction, ownership, restart semantics, and
   concurrency policy.
3. **Defer session routes and keep chat stateless (recommended).** Preserves
   the current service contract while leaving Runtime/session-store use
   available to trusted embedded hosts.

## Consequences and contract impact

- No routes are added and existing HTTP behavior remains unchanged.
- `docs/service.md` must continue to state that the HTTP API does not expose
  Aitheron/session operations.
- A future Spring AI adapter must not claim remote session or ChatMemory
  support merely because a SessionStore is configured.

## Test plan

- For the stateless chat route, verify repeated requests do not read or append
  prior request messages implicitly.
- Verify no undocumented session identifier is accepted by the stateless
  route.
- If a later session API is proposed, require authorization-isolation,
  expiration, capacity, restart, multi-instance, cancellation, and active
  deletion tests before accepting its ADR.

## References

- [Service session statement](../service.md)
- [SDK contract](../sdk-contract.md)
- [Issue #24](https://github.com/watashi-00/Aither/issues/24)
