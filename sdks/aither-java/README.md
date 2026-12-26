# Java SDK

`AitherRuntime` manages the embedded Runtime lifecycle and provides typed APIs
for chat, embeddings, retrieval, persistence, and opt-in resident Aitherons.
The optional `aither-service-client` artifact adds `AitherClient` for typed
chat, streaming, embedding, retrieval, and document deletion over either the
embedded Runtime or standalone HTTP service. Applications that only use the
embedded Runtime do not need Jackson.

## Maven modules

The Java SDK is split into installable artifacts and one Maven aggregator:

- [`runtime/`](./runtime/) contains the embedded Runtime API and JNI bridge,
  published on Maven Central as `aither-sdk`. Its Java and native sources live under
  `runtime/src/`.
- [`service-client/`](./service-client/) contains the optional HTTP client,
  published on Maven Central as `aither-service-client`.
- [`spring-boot-starter/`](./spring-boot-starter/) contains optional Spring Boot
  auto-configuration, published on Maven Central as
  `aither-spring-boot-starter` starting with version `0.3.0`.
- [`spring-ai/`](./spring-ai/) contains optional Spring AI chat and embedding
  adapters, published on Maven Central as `aither-spring-ai` starting with
  version `0.3.0`.
- [`build/`](./build/) contains the Maven aggregator that builds all modules
  together.

## Java API layout

Public types are grouped by responsibility so imports distinguish runtime
handles, capability values, configuration, and the optional service client:

| Package | Types | Role |
| --- | --- | --- |
| `io.aither.sdk.runtime` | `AitherRuntime`, `AitherRuntimeBuilder`, `Aitheron`, `AitheronConfig`, `ChatStream`, `ProviderResilience`, `SessionStoreConfig`, `PersistenceStatus`, `PersistenceRetryResult` | Embedded runtime lifecycle, persistence, and live handles |
| `io.aither.sdk.chat` | `ChatEventStream`, `ChatMessage`, `ChatOptions`, `ChatProviderConfig`, `ChatResponse`, `ChatStreamEvent`, `ChatUsage`, `ContentPart` | Chat inputs, options, streams, and immutable response values |
| `io.aither.sdk.embedding` | `Embedding`, `EmbeddingProviderConfig` | Embedding values and provider configuration |
| `io.aither.sdk.retrieval` | `Document`, `VectorSearchResult`, `VectorStoreConfig`, `ChunkingOptions`, `IndexDocumentsOptions`, `RetrieveOptions` | Retrieval values, chunking and metadata filter options, document deletion, and VectorStore configuration |
| `io.aither.sdk.service` | `AitherServiceDeployment` | Declarative deployment settings; does not launch a service |
| `io.aither.sdk.testing` | `FakeProvider` | Deterministic fake provider and record/replay configuration for tests |
| `io.aither.sdk.client` | `AitherClient` | Optional synchronous HTTP/embedded client from `aither-service-client` |
| `io.aither.spring.boot.autoconfigure` | `AitherProperties` and auto-configuration | Optional Spring Boot integration |

Records such as `ChatMessage`, `ChatResponse`, `Embedding`, `Document`, and
`VectorSearchResult` are immutable data values. Types ending in `Config` or
`Options` configure a provider or operation. `AitherRuntime`, `Aitheron`,
`ChatStream`, and `AitherClient` are live handles. Types under
`io.aither.sdk.internal` support the SDK implementation and are not stable
application APIs.
The cross-language API inventory and compatibility policy is in the
[public API and SDK contract](../../docs/sdk-contract.md).

The responsibility-based package layout is intentionally source-breaking; old
`io.aither.sdk` imports are not retained as compatibility facades.

Runtime and client operations are synchronous unless the method name ends in
`Async`. `Aitheron.chatAsync(...)` returns a
`CompletableFuture`. `ChatStream` implements the `ChatEventStream` interface.
It is not an asynchronous stream: it is a pull-based iterator, and reads such
as `hasNext()` may block while waiting for provider output. `isStarted()` and
`isClosed()` report the embedded Runtime lifecycle without changing it.

## Maven dependency

Version `0.8.0` of the core SDK is the latest published on Maven
Central. Add this dependency to a Maven project:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-sdk</artifactId>
    <version>0.8.0</version>
</dependency>
```


Maven Central is enabled by default; no additional repository declaration is
needed. This core artifact does not depend on Jackson. To use the optional
standalone HTTP client, also add:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-service-client</artifactId>
    <version>0.8.0</version>
</dependency>
```

The latest published release is `0.8.0`; this source tree is prepared
for `0.9.0`, which has not been published yet. The dependency snippets
below use the published version so they resolve from Maven Central
today, and behavior described from this tree may differ from the
published packages until 0.9.0 ships.

## Quickstart

Prerequisites: JDK 17 or newer, Maven, and Windows x86_64, Linux x86_64
or ARM64, or macOS arm64 (Apple Silicon, macOS 11 or newer); macOS
Intel is not built. No API key, no Ollama, and no provider account are
needed for the first run: the scripted fake provider drives the same
Runtime tool loop a real provider would. With the Maven dependency
above on the classpath:

```java
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.AitherTool;
import io.aither.sdk.testing.FakeProvider;
import java.util.List;
import java.util.Map;

public class Hello {
    public static void main(String[] args) {
        AitherTool getWeather = AitherTool.builder("get_weather")
            .description("Get the current temperature for a city")
            .inputSchema(Map.of(
                "type", "object",
                "properties", Map.of("city", Map.of("type", "string")),
                "required", List.of("city")))
            .handler(arguments -> "18°C")
            .build();

        try (AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(FakeProvider.chat(List.of(
                    FakeProvider.toolCall(
                        "get_weather", Map.of("city", "Springfield")),
                    FakeProvider.respond("It is 18°C in Springfield."))))
                .tool(getWeather)
                .build()
                .start()) {
            var response = runtime.chat(List.of(
                ChatMessage.user("What is the weather in Springfield?")));
            System.out.println(response.message().content());
        }
    }
}
```

This prints `It is 18°C in Springfield.` The same program runs as
cloned from the repository with
`mvn -f examples/quickstart/java/pom.xml compile exec:java -Dexec.mainClass=io.aither.quickstart.Hello`.
The fake provider is also the testing surface; see
[Testing with the fake provider](#testing-with-the-fake-provider) below
and the [testing guide](../../docs/testing.md).

### Then connect a real provider

Swap only the provider configuration; tools, lifecycle, and chat calls
stay as above. For a fully local model, install
[Ollama](https://ollama.com), run `ollama pull llama3.2`, and replace
the `chatProvider(...)` call with
`.chatProvider("ollama", "llama3.2:latest")`. Hosted and
OpenAI-compatible providers work through the same builder with your own
key; see the provider configuration examples below.

## Installing CI-built artifacts (pre-release)

Maven Central remains the official channel when a version is published
there. Pull request builds are published as devkits to GitHub Packages
(`io.github.watashi-00:aither-devkit-java`, unmerged code with checksum
verification through aither-cli); see `docs/devkits.md`.

Between Maven Central releases, the `Package artifacts` GitHub Actions
workflow builds the complete npm tarball and all Java JARs (with the Windows
and Linux native bundles) and uploads them as downloadable run artifacts
(`aither-npm-package` and `aither-java-jars`, retained for 90 days). This is
the supported way to try a version that is not on Maven Central yet; no
registry publish happens.

Download and unzip `aither-java-jars`, then install each artifact into the
local Maven repository with its POM:

```bash
for artifact in aither-sdk aither-service-client \
    aither-spring-boot-starter aither-spring-ai aither-maven-plugin; do
  mvn install:install-file \
    -Dfile="${artifact}-0.9.0.jar" \
    -DpomFile="${artifact}-0.9.0.pom"
done
```

Then depend on version `0.9.0` as usual; Maven resolves it from the local
repository. Only `aither-sdk` carries native assets. The npm tarball from
the same run installs with `npm install ./aither-runtime-sdk-js-0.9.0.tgz`.

## Spring Boot integration

The optional `aither-spring-boot-starter` artifact targets Spring Boot 4.2.0
and Java 17 or newer. The Spring modules are present in this repository but
are published to Maven Central starting with version `0.3.0`. The dependencies
below also resolve when building the complete Maven aggregator locally. The
starter does not add Spring dependencies to applications unless they already
use Spring Boot:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-spring-boot-starter</artifactId>
    <version>0.8.0</version>
</dependency>
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-service-client</artifactId>
    <version>0.8.0</version>
</dependency>
```

Set `aither.transport` to `embedded`, `service`, or `auto` (the default).
`embedded` creates an `AitherRuntime` bean and closes it with the application
context. `service` creates only the HTTP client and never initializes the
native Runtime. `auto` tries the embedded Runtime first and selects service
transport only when native linkage fails and `aither.service.uri` is set;
provider or request failures never trigger a transport switch. The auto-mode
client owns and closes its embedded Runtime with the context.

The embedded binaries in the published JAR support:

| Platform | Notes |
| --- | --- |
| Windows x86_64 | |
| Linux x86_64 | glibc 2.17 or newer |
| Linux aarch64 | glibc 2.17 or newer |
| macOS arm64 | Apple Silicon, macOS 11 or newer |

macOS Intel is not built. Use `service` on other platforms. See
`native/platforms.json` for the platform registry. JDK 24 and newer may
require this JVM option for the embedded JNI Runtime:

```text
--enable-native-access=ALL-UNNAMED
```

The service client accepts HTTP and HTTPS endpoints. Bearer tokens are allowed
only over HTTPS or loopback HTTP; remote plaintext HTTP with a token is
rejected. HTTPS uses standard JVM certificate and hostname verification, with
an optional `SSLContext` for private trust roots.
Configuration keys and lifecycle details are documented in the
[starter README](./spring-boot-starter/README.md).

Chat and embeddings are independent capabilities: configure only the provider
the host intends to call. Neither provider loads or contacts a model until its
corresponding operation is invoked.
The host explicitly supplies the provider and model; model names shown in
examples are illustrative, not SDK defaults.

```java
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.runtime.AitherRuntime;
import java.util.List;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .timeoutSeconds(90)
    .build()
    .start()) {
    ChatResponse response = runtime.chat(
        List.of(ChatMessage.user("What is Aither?"))
    );
    System.out.println(response.message().content());
}
```

A provider connection failure names the configured provider host and the
next step, for example `Could not connect to provider ollama at
127.0.0.1:11434. Check that the provider is running and reachable, and
that base_url in the host configuration points at it, then retry.` The
service client does the same for its service host.

Runtime failures are typed. Every failure from the Runtime, a
provider, a store, an extension, or the standalone service throws
`io.aither.sdk.error.AitherException` carrying a structured
`AitherErrorCode` with its category and retryable flag, so hosts
branch on the code instead of matching message text:

```java
import io.aither.sdk.error.AitherErrorCategory;
import io.aither.sdk.error.AitherException;

try {
    runtime.chat(List.of(ChatMessage.user("What is Aither?")));
} catch (AitherException error) {
    if (error.retryable()) {
        // Connection failure, rate limit, provider unavailable:
        // retrying unchanged can plausibly succeed.
    }
    if (error.category() == AitherErrorCategory.PROVIDER_AUTH) {
        // Fix the configured credentials; retrying will not help.
    }
    System.err.println(error.code().wireName() + ": " + error.getMessage());
}
```

Argument validation still throws `IllegalArgumentException`. The
full code registry and the frozen 1.0.0 surface are in
[docs/java-api-freeze.md](../../docs/java-api-freeze.md).

Application-owned tools can be registered before `start()`:

```java
import io.aither.sdk.runtime.AitherTool;
import io.aither.sdk.runtime.AitherRuntime;
import java.util.Map;

AitherTool getOrder = AitherTool.builder("get_order")
    .description("Look up an application order")
    .inputSchema(Map.of(
        "type", "object",
        "properties", Map.of("id", Map.of("type", "string")),
        "required", java.util.List.of("id")
    ))
    .timeoutMillis(5000)
    .handler(arguments -> Map.of("status", "paid"))
    .build();

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .tool(getOrder)
    .build()
    .start()) {
    // runtime.chat(...) and chatStream(...) dispatch getOrder internally.
}
```

Host handlers receive JSON-compatible argument maps and return JSON-compatible
values; returning `null` is a void tool result. Throw
`AitherTool.Failure(code, message)` to return a structured tool failure to the
model. Other runtime failures return a typed `tool_failed` result, and a
result that is not JSON-serializable (for example an arbitrary object, a
non-finite number, or a cyclic map) returns a structured
`invalid_tool_result` failure instead of aborting the chat. Cancellation and
timeout remain Runtime stream outcomes.

The tool loop is bounded by `maxToolSteps(...)` (default 8, maximum
65536) tool executions per chat and `maxToolResultBytes(...)` (default
65536, maximum 16777216) bytes per tool result sent back to the
provider. Set them on the builder for longer loops or larger results;
longer results are truncated to the byte limit, and a chat that requests
another tool after the step limit fails with `max_steps_exceeded` leading
the exception message.
Invalid values are rejected by the builder.

For multi-step tool use, `runtime.runAgent(messages, options)` runs a
bounded agent loop owned by the Runtime and returns a typed result instead of
throwing for provider, tool, approval, budget, or deadline stops:

```java
import io.aither.sdk.runtime.AgentApprovalDecision;
import io.aither.sdk.runtime.AgentRunOptions;
import io.aither.sdk.runtime.AgentRunResult;
import io.aither.sdk.runtime.AgentStopReason;
import java.util.List;
import java.util.Map;

AgentRunResult result = runtime.runAgent(
    List.of(ChatMessage.user("Check order order-42 and refund it if unpaid")),
    AgentRunOptions.builder()
        .maxSteps(6)
        .maxToolCalls(10)
        .maxTotalTokens(20000)
        .maxDurationMillis(30000)
        .approvalTools(List.of("refund_order"))
        .approvalTimeoutMillis(15000)
        // Replace with the host's own confirmation UI.
        .approvalHandler(request -> AgentApprovalDecision.approve())
        .toolRetries(Map.of("get_order", 2))
        .onEvent(System.out::println)
        .build());
if (result.stopReason() == AgentStopReason.COMPLETED) {
    System.out.println(result.response().message().content());
} else {
    System.out.println(result.stopReason() + " " + result.error().code());
}
```

One step is one provider call. Tool calls in one assistant message run as a
batch: approvals are decided before anything in the batch executes, host
handlers run in parallel on daemon worker threads, and tool results reach
the model in the original call order. A denied or timed-out approval, or a
batch that does not fit `maxToolCalls`, executes nothing. `toolRetries`
retries execution failures per tool; enable it only for idempotent tools.
`step_started` is delivered before the provider call it names, and a
throwing `onEvent` observer never fails the run or destroys its terminal
result. `runtime.agentStream(...)` exposes the same run as a pull-based
stream of step events, and `aitheron.run(message, options)` /
`aitheron.agentStream(...)` run the loop for a resident Aitheron, committing
history only when the run completes.

`runtime.chat(...)` is stateless: the host supplies any conversation history
and no Aitheron is created. `runtime.chatStream(...)` offers the same stateless
contract with incremental response events. To use embeddings without chat,
configure only the embedding provider:

```java
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.runtime.AitherRuntime;
import java.util.List;

try (AitherRuntime runtime = AitherRuntime.builder()
    .embeddingProvider("ollama", "nomic-embed-text:latest")
    .build()
    .start()) {
    Embedding embedding = runtime.embed("Text to embed");
    System.out.println(embedding.model() + ": " + embedding.dimensions());
    List<Embedding> batch = runtime.embedMany(
        List.of("First text", "Second text")
    );
    System.out.println(batch.size());
}
```

`embedMany(...)` preserves input order and returns an immutable list. It uses
the provider's native batch operation when available, otherwise it falls back
to sequential single-text embeddings. A failed input fails the whole batch;
an empty input list returns an empty list.

## Async host tools and storage operations

When concurrency is configured, the Runtime accepts asynchronous host-tool and
storage-adapter operations through bounded request/result paths. Native worker
threads perform the work and report results back to the owner thread; Lua state
is never accessed from a worker.

Enable concurrency before starting:

```java
import io.aither.sdk.runtime.AitherRuntime;
import java.util.List;
import java.util.Map;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .concurrency(4, 8, 4, 65536)
    .build()
    .start()) {
    long id = runtime.submitAsyncTool(Map.of(
        "name", "slow_host_tool",
        "arguments", Map.of("order", "order-42"),
        "timeout_ms", 5000
    ));

    // The host performs slow I/O elsewhere and delivers a terminal result:
    boolean accepted = runtime.completeAsyncTool(
        id,
        Map.of("status", "paid"),
        null
    );

    List<AsyncToolResult> results = runtime.pollAsyncTools();
    for (AsyncToolResult result : results) {
        System.out.println(result.id() + ": " + result.state());
    }
}
```

Operations reject submissions that exceed the `max_pending_events` bound with
`EVENT_BUFFER_FULL`. Each accepted operation reaches exactly one terminal state:
`SUCCEEDED`, `FAILED`, `TIMED_OUT`, or `CANCELLED`. A subsequent completion or
cancellation for the same id is rejected.

`close()` rejects while pending async operations remain. Complete or cancel
pending operations before closing:

```java
boolean cancelled = runtime.cancelAsyncTool(id);
runtime.pollAsyncTools();
runtime.close(); // OK after pending operations reach a terminal state
```

Storage adapters use the same path:

```java
long storageId = runtime.submitAsyncStorage(Map.of(
    "capability", "session_store",
    "operation", "get",
    "arguments", Map.of("session_id", "sess-1"),
    "timeout_ms", 5000
));
```

### Stopping the Runtime

`Runtime:stop()` supports a bounded drain/cancel contract:

| Option | Type | Default | Notes |
|--------|------|---------|-------|
| `mode` | String | `"drain"` | `"drain"` lets in-flight executions complete and cancels queued work; `"cancel"` cancels everything immediately |
| `timeout` | double | none | Seconds; when the deadline expires the Runtime stops anyway, cancelling remaining in-flight work |

In both modes every accepted execution receives exactly one terminal result
(`SUCCEEDED`, `FAILED`, `TIMED_OUT`, or `CANCELLED`). Cleanup is idempotent:
stopping an already-stopped Runtime is a no-op.

```java
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.RuntimeStopMode;
import java.time.Duration;

// Drain: let active work finish, cancel queued work
runtime.stop(RuntimeStopMode.DRAIN, Duration.ofSeconds(30));

// Cancel: stop immediately, canceling everything
runtime.stop(RuntimeStopMode.CANCEL);
```

Storage adapters use the same path:

```java
long storageId = runtime.submitAsyncStorage(Map.of(
    "capability", "session_store",
    "operation", "get",
    "arguments", Map.of("session_id", "sess-1"),
    "timeout_ms", 5000
));

// Complete with success:
runtime.completeAsyncTool(storageId, Map.of("data", "session-value"), null);

// Or with failure:
runtime.completeAsyncTool(
    storageId,
    null,
    Map.of("code", "store_unavailable", "message", "Session store is down")
);
```

`timeout_ms` defaults to 30 seconds when omitted. Per-operation deadlines are
enforced by the scheduler; `stop()` / `close()` refuses to stop while any
operation is still pending.

See [docs/sdk-contract.md](../../docs/sdk-contract.md) for the cross-language
async contract.

## Per-Aitheron provider and tool policy

By default, all Aitherons share the Runtime-level chat provider and the global
tool allowlist. You can configure per-Aitheron policy to give different
Aitherons different providers, provider options, or allowed tool subsets:

```java
import io.aither.sdk.runtime.AitherRuntime;
import java.util.List;
import java.util.Map;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .namedChatProvider("custom-provider", "ollama", "llama3.2:1b")
    .concurrency(4, 8, 4, 65536)
    .build()
    .start()) {

    // This Aitheron uses the default provider and the global tool allowlist.
    Aitheron defaultAgent = runtime.createAitheron(
        AitheronConfig.builder()
            .name("default-agent")
            .instructions("You are a helpful assistant.")
            .build()
    );

    // This Aitheron uses a different named provider, provider options, and is
    // restricted to a subset of tools.
    Aitheron restrictedAgent = runtime.createAitheron(
        AitheronConfig.builder()
            .name("restricted-agent")
            .instructions("You are a restricted assistant.")
            .provider("custom-provider")
            .providerOptions(Map.of("temperature", 0.3))
            .tools(List.of("get_order"))
            .build()
    );
}
```

The `provider` must name a chat provider declared with `namedChatProvider`
on the builder; an unknown name fails Aitheron creation.
Tools listed in `tools` must be registered and allowed at the Runtime level;
the Aitheron can only use the intersection of its allowed tools and the globally
allowed tools.

`providerOptions` are merged over the Runtime-level provider options for that
Aitheron's chat calls.

### Context budget

An Aitheron can optionally declare a `contextBudget` (an integer token limit).
Before sending a turn, the Runtime counts the messages and trims the oldest
ones when the count exceeds the budget, always preserving the first system
message and tool-call/tool-result pairs (it never cuts in the middle of a
pair). Token usage is accumulated across turns from the provider's
`prompt_tokens`/`completion_tokens` when present, otherwise from the counted
estimate.

How tokens are counted is configurable with `TokenCounter`, per Aitheron or
as a Runtime-level default (builder `tokenCounter(...)`). A counter is either
the name of a counter registered in the Runtime, for example by a Lua
extension wrapping a model tokenizer, or a fixed bytes-per-token ratio.
Without a counter, the Runtime estimates roughly 1 token per 4 ASCII bytes
and 1 token per non-ASCII character.

```java
Aitheron budgetAgent = runtime.createAitheron(
    AitheronConfig.builder()
        .name("budget-agent")
        .instructions("You are a concise assistant.")
        .contextBudget(32000)
        .tokenCounter(TokenCounter.named("acme-tokenizer"))
        // or TokenCounter.bytesPerToken(3.0)
        .build()
);
```

Read the configured limit through `Aitheron.contextBudget()`, the accumulated
usage through `Aitheron.contextUsage()`, and the full snapshot, including
recorded token counter failures, through `Aitheron.contextUsageSnapshot()`.
Omit `contextBudget()` to retain unlimited history. See the
[context budget guide](../../docs/context-budget.md).

### History compaction and long-term memory

An Aitheron can opt in to history compaction with
`AitheronCompactionConfig`: when a turn crosses the context budget, older
turns are replaced by a summary block while the most recent turns stay
verbatim. Declaring the policy enables it unless `enabled(false)` is set,
and enabled compaction requires a `contextBudget`. Summarization is
`PROVIDER` by default (the Aitheron's own chat provider, with a
deterministic fallback), `DETERMINISTIC` for a local extractive summary
with no provider call, or `OFF` to drop older turns without a summary.

Long-term memory is declared with `AitheronMemoryConfig` and backed by the
Runtime VectorStore. Enabled memory requires a stable `sessionId` (the
memory namespace), a VectorStore with metadata filter support, and an
embedding provider; missing prerequisites fail Aitheron creation. Memory
is only ever written explicitly through `Aitheron.remember(text)`, which
returns the deterministic document ID; chat turns are never remembered
silently. With `WritePolicy.OFF`, writes are refused while retrieval of
previously written facts still works. Relevant facts are retrieved before
each turn, always inside the Aitheron's own namespace.

```java
Aitheron supportAgent = runtime.createAitheron(
    AitheronConfig.builder()
        .name("support-agent")
        .instructions("You are a support agent.")
        .sessionId("user-42")
        .contextBudget(32000)
        .compaction(AitheronCompactionConfig.builder()
            .summarization(
                AitheronCompactionConfig.Summarization.DETERMINISTIC)
            .keepRecentTurns(4)
            .build())
        .memory(AitheronMemoryConfig.builder()
            .writePolicy(AitheronMemoryConfig.WritePolicy.EXPLICIT)
            .retrieveLimit(5)
            .build())
        .build()
);

String documentId = supportAgent.remember(
    "The customer deploys on Friday afternoons");
```

The context usage snapshot also carries the normalized `compaction` and
`memory` configuration (absent when not declared), `compaction_stats`,
`memory_stats`, and the bounded `context_events` list. See the
[context budget guide](../../docs/context-budget.md).

## Observability, usage, and cost

Every completed provider call, tool call, retrieval, embedding, agent step,
and agent run produces a structured `ObservabilityEvent` with trace and
span correlation, duration, outcome, and provider-reported token usage.
Payloads are redacted by default; prompt and tool content is never exported
unless the host opts in. Register a listener or poll the bounded buffer:

```java
try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .observability(ObservabilityConfig.builder()
        .prices("USD", List.of(ObservabilityConfig.ModelPrice.of(
            "ollama", "llama3.2:latest", 0, 0)))
        .build())
    .build()
    .start()) {
    Runnable unsubscribe = runtime.onEvent(System.out::println);
    runtime.chat(List.of(ChatMessage.user("Hello")));
    Map<String, Object> usage = runtime.usageSnapshot();
    System.out.println(usage.get("totals"));
}
```

The SDK drains the Runtime buffer after each synchronous operation and
delivers events in emission order on the calling thread; a throwing listener
never fails the operation. Without a listener,
`pollObservabilityEvents()` returns the drained events and the
bounded-buffer drop count. Cost is estimated only from the host price table
and is absent, not zero, when no table priced the call. See the
[observability guide](../../docs/observability.md) for the event schema and
an OpenTelemetry exporter example.

## Testing with the fake provider

`io.aither.sdk.testing.FakeProvider` builds a deterministic, zero-network
chat provider configuration — scripted responses, tool calls, streaming
deltas, errors, and latency — and `FakeProvider.replay(path)` replays a
recorded conversation byte-identically. Record one with
`FakeProvider.record(configuration, path)`; secrets are redacted on
record. See the [testing guide](../../docs/testing.md).

```java
AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider(FakeProvider.chat(List.of(
        FakeProvider.respond("hello from the fake provider"))))
    .build()
    .start();
```

## Spring AI integration

The optional `aither-spring-ai` artifact targets Spring AI 2.1.0, Spring Boot
4.2.0, and Java 17 or newer. It provides synchronous embeddings and
synchronous and streaming chat through Spring AI's `EmbeddingModel` and
`ChatModel` APIs. It does not add Spring dependencies to the base SDK.

The adapter uses the shared Runtime and `AitherClient` managed by
`aither-spring-boot-starter`. Embeddings support embedded and service
transports. Chat currently requires embedded transport in the Spring AI
adapter; the standalone HTTP service and `AitherClient` support remote
stateless text chat. There is no default provider or model.
See the
[Spring AI module README](./spring-ai/README.md) for dependency versions,
configuration, capability and error matrices, and the
[Java quickstart](../../examples/quickstart/java/README.md).

| Spring AI API | Synchronous | Asynchronous | Streaming |
| --- | --- | --- | --- |
| `EmbeddingModel` | Supported | Not exposed | Not applicable |
| `ChatModel` | Supported | Not exposed | Supported via `Flux<ChatResponse>` |
| `VectorStore` | Not implemented | Not implemented | Not applicable |

## Aitheron sessions and persistence

Configure a SessionStore independently from the VectorStore. A stable,
host-selected `sessionId` is required when the Runtime has a SessionStore;
closing an Aitheron releases its resident handle but does not delete the
stored session:

```java
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.runtime.Aitheron;
import io.aither.sdk.runtime.AitheronConfig;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.SessionStoreConfig;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .sessionStore(SessionStoreConfig.builder("memory").build())
    .enableAitherons()
    .build()
    .start()) {
    Aitheron assistant = runtime.createAitheron(
        AitheronConfig.builder()
            .name("assistant")
            .sessionId("conversation-123")
            .build()
    );
    assistant.chat(ChatMessage.user("Remember this conversation."));
    assistant.close();
    runtime.deleteAitheronSession("conversation-123");
}
```

Indexing accepts the same chunking and metadata filter contract as the Lua
Runtime, the JavaScript SDK, and the standalone HTTP service. The typed
`IndexDocumentsOptions`, `ChunkingOptions`, and `RetrieveOptions` values in
the example below are part of the upcoming 0.9.0 release and are not in the
published 0.8.0 packages. Chunking is
opt-in; with it, `indexDocuments` returns the number of indexed chunks
instead of the number of documents, each chunk is stored as
`<document id>#chunk-<n>` with `aither_source_id` and chunk offset metadata,
and reindexing a document removes its stale chunks. `maxChars` is measured
in bytes. Retrieval filters restrict results by metadata equality, and the optional
inclusive `minScore` keeps only results scoring at least that much in the
store's own score scale; both fail explicitly on a VectorStore without
declared support instead of being ignored:

```java
import io.aither.sdk.retrieval.ChunkingOptions;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.IndexDocumentsOptions;
import io.aither.sdk.retrieval.RetrieveOptions;
import io.aither.sdk.retrieval.VectorSearchResult;

String longText = "A long guide text to split into chunks.";
int chunks = runtime.indexDocuments(
    List.of(Document.builder()
        .id("guide")
        .text(longText)
        .metadata("tenant", "acme")
        .build()),
    IndexDocumentsOptions.builder()
        .chunking(ChunkingOptions.of(1000, 100))
        .embeddingBatchSize(32)
        .build()
);
List<VectorSearchResult> matches = runtime.retrieve(
    "How does retrieval work?",
    RetrieveOptions.builder().limit(5).filter("tenant", "acme")
        .minScore(0.5).build()
);
```

`AitherClient` accepts the same `IndexDocumentsOptions` and
`RetrieveOptions` values on both its embedded and service transports.

Changing the embedding model orphans entries indexed with the old model,
because search filters by model and dimensions. `embeddingIndexStatus()`
reports current and stale entries, and `reindexEmbeddings()` migrates stale
entries from their stored text and metadata, in place or from a source
store configuration passed through `EmbeddingMigrationOptions` when the
dimensions change and a new table or collection is required; see the
[retrieval guide](../../docs/retrieval.md#changing-the-embedding-model).
Deletes record a timestamped tombstone so a source migration rerun skips
IDs deleted only from the target; tombstones prune automatically on writes
past the store `tombstone_retention_seconds` window (default 30 days), and
`pruneTombstones()` runs the prune explicitly, backfilling a deletion time
onto tombstones recorded before timestamps existed.

`deleteDocuments(...)` returns the number of deletions confirmed by the
configured VectorStore. For an outbox-backed store, a queued deletion returns
zero until the remote store confirms it. `persistenceStatus()` returns
`PersistenceStatus` values keyed by store capability, including the optional
`lastError` diagnostic; `retryPersistence()` and `retryPersistence(force)`
return typed `PersistenceRetryResult` values for stores that support the
outbox API. These maps are
empty when no configured store exposes the corresponding operation.

Option keys beginning with `_aither_` are reserved for Runtime internals and
are rejected by the typed Java option APIs.

## Standalone service client

The standalone service exposes chat, embeddings, indexing, deletion,
retrieval, in-place embedding index status and reindexing, and tombstone
pruning (`embeddingIndexStatus()`, `reindexEmbeddings()`, and
`pruneTombstones()` on `AitherClient`,
which reject source options on the service transport) over local HTTP. It must already be running; `AitherClient` from the optional
`aither-service-client` artifact never starts or stops the service and does not
invoke Docker.

```java
import io.aither.sdk.client.AitherClient;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.VectorSearchResult;
import java.util.List;

try (AitherClient client = AitherClient.builder()
    .mode(AitherClient.Mode.SERVICE_ONLY)
    .serviceUri("http://127.0.0.1:8080")
    .build()) {
    ChatResponse response = client.chat(
        List.of(ChatMessage.user("What is Aither?"))
    );
    System.out.println(response.message().content());
    Embedding embedding = client.embed("Text to embed");
    System.out.println(embedding.model() + ": " + embedding.dimensions());
    client.indexDocuments(List.of(
        new Document("doc-1", "Text to index")
    ));
    List<VectorSearchResult> matches = client.retrieve("Text", 5);
}
```

The client modes are independent of whether the service is deployed directly
on a VM or in Docker:

- `SERVICE_ONLY` uses the configured HTTP endpoint and does not initialize the
  native Shim.
- `EMBEDDED_ONLY` requires an embedded Runtime factory and never uses HTTP.
- `AUTO` starts the embedded Runtime when a factory is provided and prefers
  it. If the Shim cannot load, it uses HTTP when a service URI is configured.
  Without an embedded factory, `AUTO` uses the configured service directly.

Hosts that own deployment decisions can use the data-only
`AitherServiceDeployment` builder. It defaults to disabled, `VM`, and port
`8080`; it reports configuration but never launches a process or invokes
Docker:

```java
import io.aither.sdk.service.AitherServiceDeployment;
import java.util.Map;

AitherServiceDeployment deployment = AitherServiceDeployment.builder()
    .enabled(true)
    .target(AitherServiceDeployment.Target.DOCKER)
    .port(8080)
    .build();
if (deployment.enabled()) {
    // The host chooses how to apply the deployment settings.
    Map<String, String> environment = deployment.serviceEnvironment();
}
```

For `DOCKER`, use the supplied
[`compose.yaml`](../../deploy/docker/compose.yaml); the host port is published
on loopback by default. `serviceEnvironment()` only returns values for the
host to apply.

Pass the Runtime factory lazily so `AUTO` can fall back if native loading is
unavailable:

```java
import io.aither.sdk.client.AitherClient;
import io.aither.sdk.retrieval.VectorStoreConfig;
import io.aither.sdk.runtime.AitherRuntime;

try (AitherClient client = AitherClient.builder()
    .mode(AitherClient.Mode.AUTO)
    .serviceUri("http://127.0.0.1:8080")
    .embeddedRuntime(() -> AitherRuntime.builder()
        .embeddingProvider("ollama", "nomic-embed-text:latest")
        .vectorStore(VectorStoreConfig.builder("memory")
            .option("max_documents", 10_000)
            .build())
        .build())
    .build()) {
    // The Shim is preferred; HTTP is selected only if it cannot be loaded.
}
```

An already-started Runtime can be shared without transferring ownership:

```java
try (AitherRuntime runtime = AitherRuntime.builder()
    .embeddingProvider("ollama", "nomic-embed-text:latest")
    .build()
    .start()) {
    try (AitherClient client = AitherClient.builder()
        .mode(AitherClient.Mode.EMBEDDED_ONLY)
        .embeddedRuntime(runtime)
        .build()) {
        client.embed("Text to embed");
    }
    // Closing the client does not close the caller-owned Runtime.
}
```

`AUTO` does not retry through HTTP when an embedding provider, model, or
VectorStore operation fails. `AitherClient.close()` closes an embedded Runtime
that it started, but never stops a standalone service or closes a caller-owned
Runtime. The client is thread-safe: concurrent operations are supported, and
`close()` waits for in-flight operations before closing an owned Runtime.
`health()` and `ready()` query the standalone service and are available only
when the client selected the service transport. `persistenceStatus()` returns
typed store statuses for either transport.

The HTTP client supports optional request correlation with
`AitherClient.builder().requestId("request-123")`; a `ServiceException` exposes
the service response's `X-Request-ID` through `requestId()`. Bearer
authentication via `AitherClient.builder().bearerToken(token)` is allowed only
over HTTPS or loopback HTTP. HTTPS uses the JVM's standard certificate and
hostname verification; `AitherClient.builder().sslContext(context)` can supply
private trust roots, and `sslParameters(...)` cannot disable hostname
verification. Remote plaintext HTTP with a bearer token is rejected.
Service chat supports plain-text `system`, `user`, and `assistant` messages;
tool and structured content remain available through the embedded Runtime.
`chatStream(...)` returns a pull-based `ChatEventStream`. Keep bearer tokens in
a secret store rather than source control.
See [docs/service.md](../../docs/service.md) for routes, limits, and the
declarative Docker/Compose deployment.

The built-in in-memory VectorStore retains up to 10,000 unique documents by
default. Configure `max_documents` in its provider options to change the limit;
when full, it rejects new IDs atomically but still permits updates to existing
IDs. Search scores are dot products, not cosine similarity, unless vectors are
normalized by the provider.

The built-in registry is not required for custom providers. Pass the path to a
trusted Lua adapter module in the provider options; the module must return a
table with a `new(options)` factory. The factory result implements `chat` or
`embed`, and `chat_stream` is optional:

```java
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.runtime.AitherRuntime;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider(ChatProviderConfig.builder("acme-chat")
        .modulePath("/opt/my-app/providers/acme_chat.lua")
        .model("my-model")
        .build())
    .build()
    .start()) {
    // Use runtime.chat(...) as usual.
}
```

Provider modules execute as trusted Lua code and are not sandboxed. Relative
module paths resolve from the host process's working directory.

Aitherons are a third, opt-in capability. Call `enableAitherons()` before
`build()`; this enables management but does not instantiate one. The host
creates each Aitheron explicitly with `createAitheron()`. Aitherons retain
their own in-memory chat history, while stateless chat and embeddings do not
depend on them:

```java
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.runtime.Aitheron;
import io.aither.sdk.runtime.AitheronConfig;
import io.aither.sdk.runtime.AitherRuntime;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .enableAitherons()
    .maxResidentAitherons(10)
    .maxAitheronHistoryTurns(20)
    .build()
    .start();
     Aitheron aitheron = runtime.createAitheron(
        AitheronConfig.builder()
            .name("assistant")
            .instructions("You are a helpful assistant.")
            .build()
    )) {
    System.out.println(aitheron.chat(
        ChatMessage.user("What is Aither?")
    ).message().content());
}
```

Closing the Runtime stops it and releases native resources. Closing an Aitheron
removes it and frees one `maxResidentAitherons` slot. The limit counts resident
logical Aitherons, not threads or loaded models. Provider selection and model
behavior remain in Lua.

Each Aitheron retains the latest 100 complete chat turns by default. When the
limit is reached, the oldest turn is removed only after a successful response;
incomplete or failed streams do not enter history. Configure the per-Aitheron
limit with `maxAitheronHistoryTurns(...)`.

The provider capabilities are independent: chat requires `chat` and may
implement `chat_stream`; embeddings require `embed` and may implement native
`embed_many`.
Ollama supports chat completion and streaming, plus single and native batch
embeddings. Providers without batch support use the Runtime's sequential
fallback. Aitherons reuse the configured chat provider and add only in-memory
conversation history; they do not load a separate model. Async chat requires
native worker transport support, while prompt cancellation depends on the
provider transport.

Consume stateless chat incrementally with:

```java
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.ChatStream;
import java.util.List;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .build()
    .start()) {
    try (var stream = runtime.chatStream(
        List.of(ChatMessage.user("What is Aither?"))
    )) {
        for (ChatStreamEvent event : stream) {
            if (event.type() == ChatStreamEvent.Type.DELTA) {
                System.out.print(event.content());
            } else if (event.type() == ChatStreamEvent.Type.COMPLETED) {
                System.out.println("\nModel: " + event.response().model());
            }
        }
    }
}
```

For non-blocking Aitheron calls, `chatAsync(...)` returns a
`CompletableFuture<ChatResponse>`. Async calls use the Runtime's bounded worker
pool; configure it with `concurrency(maxInFlight, maxQueued)` and optionally
provide a worker count and event limit. Cancelling the future cancels the
underlying provider call, including when host tools are registered; the
provider socket is closed instead of waiting for the response, and the
cancelled call is never retried or sent to a fallback provider. Async chat
currently requires a provider that supports the native worker transport, such
as the built-in Ollama chat provider. The future completes with the final
response; use `chatStream(...)` when the caller needs incremental deltas.

Closing the Runtime from another thread interrupts a synchronous `chat(...)`
or Aitheron `chat(...)` that is waiting on the provider. There is no public
cancellation handle for a synchronous stateless chat, and embedding,
retrieval, and indexing calls cannot be cancelled yet; a host tool that is
already executing cannot be interrupted either.

```java
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.runtime.Aitheron;
import io.aither.sdk.runtime.AitheronConfig;
import io.aither.sdk.runtime.AitherRuntime;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .enableAitherons()
    .maxResidentAitherons(8)
    .concurrency(4, 8, 4)
    .build()
    .start()) {
    Aitheron aitheron = runtime.createAitheron(
        AitheronConfig.builder().name("assistant").build()
    );
    var response = aitheron.chatAsync(ChatMessage.user("What is Aither?"));
    response.thenAccept(result -> System.out.println(result.message().content()));
}
```

`hasNext()` blocks until provider output arrives, an operation times out, or the
overall stream deadline expires. `close()` interrupts an in-progress native TCP
read instead of waiting for its socket timeout. The overall deadline defaults
to `timeoutSeconds`; use `totalTimeoutSeconds(...)` to configure it separately.
Use try-with-resources when ending iteration early so the transport is released.
An Aitheron's history includes the streamed turn only after successful completion.
The built-in Ollama provider supports streaming; custom providers must implement
the Lua `chat_stream(messages, options)` contract. To pass provider-specific
options, set them on the typed provider configuration:

```java
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.runtime.AitherRuntime;

AitherRuntime.builder()
    .chatProvider(ChatProviderConfig.builder("ollama")
        .model("llama3.2:latest")
        .option("mode", "cloud")
        .option("api_key", System.getenv("OLLAMA_API_KEY"))
        .build());
```

Chat generation options can be passed as a map to either the stateless
`runtime.chat(messages, options)` API or `aitheron.chat(message, options)`. Use
the Aitheron API only when the host needs retained conversation history. The
generic `invoke(method, arguments...)` method remains available for custom Lua
Runtime extensions.

### Cross-provider chat options

The Runtime validates a small provider-neutral option set against each
provider's declared support. Passing a neutral option a provider does not
support fails explicitly rather than being silently ignored:

| Option | Ollama | OpenAI | Anthropic |
|--------|--------|--------|-----------|
| `temperature` | Yes | Yes | No |
| `top_p` | Yes | Yes | No |
| `max_output_tokens` | No | Yes | Yes (as `max_tokens`) |
| `seed` | Yes | No | No |
| `stop` | Yes | No | No |

On Anthropic, `max_output_tokens` and the provider-specific `max_tokens`
name the same field: pass one, or the same value for both; differing
values fail explicitly. Provider-specific options continue to live under
the `options` key, e.g. `{ options = { num_ctx = 4096 } }` for Ollama
generation options.

### Provider resilience

Chat and embedding provider configurations can declare retry, circuit
breaker, rate limit, per-provider timeout, and ordered fallbacks. The
policy runs in the shared Lua Runtime; nothing is enabled by default.

```java
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.runtime.ProviderResilience;

ChatProviderConfig chat = ChatProviderConfig.builder("openai")
    .model("primary-model")
    .option("api_key", System.getenv("OPENAI_API_KEY"))
    .timeoutSeconds(20)
    .resilience(ProviderResilience.builder()
        .retry(new ProviderResilience.Retry(3, 1, 30, 0.2))
        .circuitBreaker(ProviderResilience.CircuitBreaker.defaults())
        .rateLimit(new ProviderResilience.RateLimit(10, 20))
        .build())
    .fallback(ChatProviderConfig.builder("ollama")
        .model("fallback-model")
        .timeoutSeconds(10)
        .build())
    .build();
```

Fallback happens only after retryable failure, an open circuit, or local
rate-limit rejection. Non-retryable failures surface immediately, and
streaming never switches providers after the first delta. Per-call
`retry_max_attempts`, `retry_base_delay`, `retry_max_delay`, and
`retry_jitter` options still work and override configured retry fields.
See the [provider guide](../../docs/providers.md) for the full contract.

For a runnable consumer project using the published artifact, see the
[Java quickstart](../../examples/quickstart/java/README.md).

Load multiple Lua extensions through the typed SDK API. Source configuration,
selection, and extension-specific settings use a fluent builder rather than
nested maps:

```java no-compile
import java.nio.file.Path;
import java.util.List;
import io.aither.sdk.runtime.ExtensionArguments;
import io.aither.sdk.runtime.ExtensionLoadOptions;

List<?> loaded = runtime.loadExtensions(
    ExtensionLoadOptions.builder()
        .localDirectory(Path.of("extensions"))
        .enabled("com.acme.greeting")
        .configure("com.acme.greeting", "prefix", "Hello, ")
        .build()
);
// GreetingExtension and its records were generated during the build
// by the Aither Extension Processor from the static extension
// dependency declared with @AitherExtensions, in the same javac
// invocation that compiled this code; the aither-maven-plugin is the
// explicit generation alternative. For one static extension,
// runtime.loadExtension(GreetingExtension.class)
// loads it and returns this handle ready, validating the loaded
// extension against the identity embedded in the generated
// interface. An extension only discovered at runtime uses a
// developer-written interface with extensionInterface instead; no
// generated type is promised for already compiled code.
GreetingExtension greeting = runtime.extensionInterface(
    "com.acme.greeting", GreetingExtension.class);
GreetingExtension.GreetResult result = greeting.greet(
    new GreetingExtension.GreetParams(null, "Ada"));
```

Declared functions only run through the typed handle. Operations
without a declaration use `invokeUndeclaredExtensionOperation`, which
returns `Object` and rejects declared functions by name.

LuaRocks sources are also configured fluently. Installed rocks must be
explicitly enabled unless the application deliberately opts into loading all
extensions from that tree:

```java
List<?> loaded = runtime.loadExtensions(
    ExtensionLoadOptions.builder()
        .luaRocksTree(Path.of(".luarocks"))
        .enable("com.acme.search")
        .build()
);
Object capabilities = runtime.extensionCapabilities();
Object result = runtime.invokeUndeclaredExtensionCapabilityOperation(
    "tool",
    "com.acme.search",
    "search",
    ExtensionArguments.builder().put("query", "Aither").build()
);
```

Paths are relative to the host process's current working directory. Do not
load the same extension individually and through discovery in the same Runtime.
The files can ship alongside the application; the SDK does not automatically
extract custom extensions from JARs or other archives. LuaRocks can install
extensions into a tree during deployment, but the embedded Runtime loads that
tree directly; the host does not need a system Lua or LuaRocks installation.

See the [Aither Extensions guide](../../docs/extensions.md) for the package
format and trust considerations.

## Native packaging

Applications consuming a prebuilt Maven artifact do not need to build this
repository.

The Maven JAR contains the Java SDK, shared Lua Runtime, shared host bootstrap,
and the native libraries required by the SDK. At startup, the SDK extracts
these resources to a temporary directory, loads the native dependencies, and
points the embedded Lua VM at the extracted Runtime. Application code does not
need to set `java.library.path` or `aither.home`.
The core JAR includes Aither's Apache-2.0 license and Lua's MIT license under
`META-INF/`; the optional service-client JAR includes Aither's license too.
Because the JVM keeps native libraries loaded for the process lifetime, the
SDK removes extraction directories from exited processes on the next startup;
it leaves active or unmarked directories untouched.

The SDK bundles native libraries for **Windows x86_64**, **Linux x86_64
and ARM64 (glibc 2.17+)**, and **macOS arm64** (Apple Silicon, macOS 11
or newer); macOS Intel is not built. Linux builds use a Lua 5.5 shared
library built against the same glibc baseline. Consumers need a
supported JDK and operating system, but do not need to install Lua,
OpenSSL, a C compiler, or separate Aither native libraries. The
first-party PostgreSQL store works from this clean install: it speaks
the PostgreSQL wire protocol itself in Lua over the bundled native
transport, with TLS verification on by default when `ssl = true`
(`ssl_verify = false` opts out), SCRAM-SHA-256 supported either way,
and cleartext or MD5 password authentication refused without TLS;
see the [persistence guide](../../docs/persistence.md). Examples are not packaged.
The optional service client and Spring
integration modules use the embedded bundle transitively through `aither-sdk`;
service-only client mode does not initialize the native Runtime.

## Build and package on Windows

The validated Windows configuration uses Visual Studio 2022 C++ Build Tools,
Ninja, and the repository-pinned vcpkg/OpenSSL toolchain. Follow
[`docs/BUILDING.md`](../../docs/BUILDING.md) to prepare the dependencies and
run the repository build script from the repository root:

```powershell
.\scripts\test-all.ps1
```

The script configures native targets with `cl` and the vcpkg toolchain, then
builds and installs the Java artifacts. It also runs the repository test suite
and recreates selected generated build directories.

The local Windows build produces the `aither-sdk`,
`aither-service-client`, `aither-spring-boot-starter`, `aither-spring-ai`,
and `aither-maven-plugin` JARs at version `0.9.0`. Only the core SDK JAR contains native Runtime assets;
the other artifacts depend on it without duplicating those assets. The release
workflow combines the Windows and Linux native bundles in the core JAR.
Examples and test fixtures stay outside the published JARs.

## Build and package on Linux

The Linux bundle targets x86_64 with glibc 2.17 or newer. Build the matching
Lua shared library and native targets, then package the SDK:

```bash
bash native/scripts/setup_lua_linux.sh
cmake -S native -B build/native -G Ninja \
  -DAITHER_BUILD_JAVA_SDK=ON \
  -DLUA_INCLUDE_DIR="$PWD/native/.deps/lua-5.5.1/include" \
  -DLUA_LIBRARIES="$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0" \
  -DAITHER_LUA_RUNTIME_LIBRARY="$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0"
cmake --build build/native
mvn -f sdks/aither-java/build/pom.xml clean install
```

The resulting core JAR includes the Linux `.so` files under
`META-INF/aither/native/linux-x86_64`. The Linux native build should use a
glibc 2.17-compatible environment; `.github/workflows/ci-runtime.yml` uses
manylinux2014 to check that baseline. The Spring modules are built and
installed alongside the SDK.

## Run SDK smoke tests

After `mvn -B -f sdks/aither-java/build/pom.xml clean install`, run the JNI
smoke test from the repository root:

```powershell
java --enable-native-access=ALL-UNNAMED `
  -cp ".\sdks\aither-java\runtime\target\classes;.\sdks\aither-java\runtime\target\test-classes" `
  io.aither.sdk.runtime.JniBoundarySmokeTest
```

The optional HTTP client smoke test uses Jackson, which Maven supplies
transitively from the `aither-service-client` module:

```powershell
mvn -f .\sdks\aither-java\service-client\pom.xml dependency:build-classpath `
  "-Dmdep.includeScope=test" `
  "-Dmdep.outputFile=target/test-classpath.txt"
$dependencies = Get-Content .\sdks\aither-java\service-client\target\test-classpath.txt -Raw
java --enable-native-access=ALL-UNNAMED `
  -cp ".\sdks\aither-java\service-client\target\classes;.\sdks\aither-java\service-client\target\test-classes;.\sdks\aither-java\runtime\target\classes;$dependencies" `
  io.aither.sdk.client.AitherClientSmokeTest
```

On JDK 24 and newer, pass `--enable-native-access=ALL-UNNAMED` when launching
applications that use the SDK from the class path. The SDK loads its bundled
JNI libraries, and this JVM option explicitly enables native access for
unnamed modules and prevents the JDK warning. Include it in your IDE run
configuration or deployment command.

The smoke test is under `runtime/src/test/java` and uses the shared deterministic
fixture in `sdks/test-fixtures/lua`; run it from the repository root after
`mvn test-compile`. It does not require Ollama and verifies generic value
conversion, automatic lifecycle management, and typed chat/embedding results
across Java → JNI → C Shim → Lua.
