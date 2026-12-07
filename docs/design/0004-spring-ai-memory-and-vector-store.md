# ADR 0004: Spring AI memory and VectorStore adapters

- Status: Proposed
- Date: 2026-12-07
- Scope: Spring AI adapter contract

## Context

Spring AI exposes chat memory and vector-store abstractions, but the Aither
contracts do not have equivalent semantics for every operation.

As of 2026-12-07, Spring AI 2.1.0 deprecates its `ChatMemory`,
`ChatMemoryRepository`, and related auto-configuration in favor of Session
Memory. Spring AI Session Memory is an append-only event log with a derived
view, turn-aware compaction, and a `SessionRepository`/`SessionService` API.
Aither's SessionStore is a persistence capability for Runtime-managed
sessions; Aitherons are resident chat objects and completed turns are
appended after successful execution. These APIs are not interchangeable.

Spring AI's `VectorStore` supports document addition, ID deletion, filter
deletion, and similarity search with a top-K, similarity threshold, and
metadata filter. Aither supports document indexing, ID deletion in the typed
Runtime API, and retrieval with an adapter-defined score and result limit.
The Aither contract does not define metadata filtering or a portable score
threshold.

## Decision

Recommend:

1. **Do not implement a Spring AI ChatMemory or Session Memory adapter in the
   initial Spring integration.** Keep stateless chat by default. A future
   session adapter must first map Aither's completed-turn and session-store
   guarantees to the current Spring AI Session API, not the deprecated
   `ChatMemory` API, and demonstrate that it can preserve both contracts.
2. **Implement a Spring AI `VectorStore` adapter in a later phase**, after the
   compatible Aither delete operation and service route are available. Support
   only:
   - `add(List<Document>)` through Aither document indexing;
   - `delete(List<String>)` through deletion by ID;
   - `similaritySearch` with query and top-K through Aither retrieval.

Reject filter-based deletion, metadata filter queries, and non-default
similarity thresholds with an explicit unsupported-operation error. Do not
silently ignore them or reinterpret an adapter-defined score as Spring AI's
threshold. Preserve document IDs and supported metadata. Reject empty text and
oversized batches according to the Aither contract. Document that similarity
scores are backend-defined and are not comparable across stores.

The adapter uses the same configured Aither Runtime/service transport and
provider/model as the other Aither integration beans. It does not create an
independent embedding path or allow request metadata to override provider
configuration.

The current Spring version candidate for implementation is Spring Boot 4.2.0
with Spring AI 2.1.0 on JDK 17 or newer. Spring Boot 4.2.0 requires Java 17 or
newer; the Spring AI 2.1.0 parent declares Java 17 and Spring Boot 4.2.0. This
is a candidate baseline, not a public support declaration: before A1, resolve
the released BOMs and compile/test the actual modules on the project's JDK
matrix. Keep Spring dependencies optional and outside `aither-sdk` and
`aither-service-client`.

## Alternatives considered

1. **Implement the deprecated `ChatMemory` API.** Rejected: it is deprecated
   since Spring AI 2.1.0 and is scheduled for removal in 3.0.0.
2. **Map Aither SessionStore directly to Spring AI Session Memory.** Rejected
   without a contract design: event append, session views, compaction, and
   turn-commit behavior differ.
3. **Defer memory and implement a restricted VectorStore adapter
   (recommended).** Provides useful Spring AI retrieval integration without
   pretending unsupported filtering or threshold semantics exist.
4. **Reject VectorStore integration entirely.** Safe, but gives up the
   compatible subset of the existing indexing/retrieval API.

## Consequences and contract impact

- No changes to the cross-language Runtime or HTTP contracts are required by
  this ADR.
- Update the Spring AI module's capability table to list unsupported filters,
  score thresholds, and session memory explicitly.
- D3 depends on the Aither delete API and, for service transport, the service
  delete route; it must not be implemented ahead of those dependencies.
- Revisit the session decision only in a separate ADR backed by public Spring
  AI Session API review and contract tests.

## Test plan

- Use deterministic fake `EmbeddingModel`/VectorStore backends to verify
  document mapping, ordering, ID deletion, top-K propagation, and error
  propagation without native libraries or network access.
- Verify unsupported filters, thresholds, missing text, and oversized batches
  fail explicitly.
- Add an optional native integration test using the repository's Lua fixture
  provider after the adapter exists.
- For any future Session adapter, require tests for completed-turn commit,
  failed/cancelled turns, compaction or view semantics, persistence, and
  session isolation.
- Compile with the selected Spring Boot/Spring AI BOMs before declaring the
  JDK/Spring matrix supported.

## References

- [Spring Boot 4.2.0 system requirements](https://docs.spring.io/spring-boot/system-requirements.html)
- [Spring AI 2.1.0 Getting Started](https://docs.spring.io/spring-ai/reference/getting-started.html)
- [Spring AI Chat Model API](https://docs.spring.io/spring-ai/reference/api/chatmodel.html)
- [Spring AI Embedding Model API](https://docs.spring.io/spring-ai/reference/api/embeddings.html)
- [Spring AI VectorStore API](https://docs.spring.io/spring-ai/reference/api/vectordbs.html)
- [Spring AI Chat Memory deprecation](https://docs.spring.io/spring-ai/reference/api/chat-memory.html)
- [Spring AI Session Memory](https://docs.spring.io/spring-ai/reference/api/session.html)
- [Spring AI 2.1.0 parent POM](https://github.com/spring-projects/spring-ai/blob/v2.1.0/pom.xml)
- [Spring AI 2.1.0 release](https://github.com/spring-projects/spring-ai/releases/tag/v2.1.0)
