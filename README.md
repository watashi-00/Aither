# Aither

**Run AI inside your application, in the language you already use.**

Aither is an embeddable LLM runtime for Java and TypeScript.
[Documentation](https://aither-site.pages.dev/docs/quickstart/) · [Benchmarks](https://aither-site.pages.dev/benchmarks/) · [FAQ](https://aither-site.pages.dev/faq/)

![Aither streaming chat demo](docs/public/demo.gif)

[![CI](https://github.com/watashi-00/Aither/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/watashi-00/Aither/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/watashi-00/Aither)](https://github.com/watashi-00/Aither/releases)
[![Maven Central](https://img.shields.io/maven-central/v/io.github.watashi-00/aither-sdk?logo=apachemaven)](https://central.sonatype.com/artifact/io.github.watashi-00/aither-sdk)

> **Release status:** The latest published release is 0.8.0. This source
> tree is prepared for version `0.9.0`, which has not been published yet,
> so package registries still serve the published release and behavior
> described from this tree may differ from the published packages. See
> [Project status and roadmap](#project-status-and-roadmap) below.

Aither embeds chat, streaming, embeddings, and retrieval in host applications
through one shared Runtime. Use the typed **Java** or **TypeScript/JavaScript**
SDKs, or integrate through the **C ABI**. Lua powers the Runtime and its trusted
extension system; Java and JavaScript application developers work through their
host-language APIs.

Aither connects to local or cloud model providers. It does not ship model
weights, require a Python sidecar, or replace your model server.

The Java and JavaScript SDKs bundle their native Runtime dependencies for
Windows x86_64, Linux x86_64 and ARM64, and macOS arm64 (Apple Silicon,
macOS 11 or newer); macOS Intel is not built. The JavaScript SDK ships on
npm as the main package plus one package per platform, and the Java SDK JAR
carries the native Runtime for all four platforms. App developers do not
need to install Lua, OpenSSL, CMake, or a compiler. The first-party
PostgreSQL store works from the same clean install: it speaks the
PostgreSQL wire protocol itself over the bundled native transport, with no external Lua packages; see the
[persistence guide](docs/persistence.md). See the
[Java and JavaScript quickstarts](examples/quickstart/README.md),
the [SDK guides](#documentation), and the
[source-build guide](docs/BUILDING.md) for contributor setup.

## Quickstart: first success with no key and no model

No API key, no Ollama, and no provider account are needed for the first
run. The
scripted fake provider drives the same Runtime tool loop a real provider
would, so the code below is the real integration shape with a
deterministic answer. Prerequisites are Node.js 22+ or JDK 17+ on
Windows x86_64, Linux x86_64 or ARM64, or macOS arm64 (Apple Silicon,
macOS 11 or newer).

JavaScript/TypeScript:

```bash
npm install @aither-runtime/sdk-js
```

```js
import { createRuntime, fakeProvider } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: fakeProvider([
    {
      content: "",
      tool_calls: [{ name: "get_weather", arguments: { city: "Springfield" } }],
    },
    { content: "It is 18°C in Springfield.", match_contains: "18°C" },
  ]),
}, {
  tools: [{
    name: "get_weather",
    description: "Get the current temperature for a city",
    inputSchema: {
      type: "object",
      properties: { city: { type: "string" } },
      required: ["city"],
    },
    handler: async () => "18°C",
  }],
});

try {
  await runtime.start();
  const response = await runtime.chat([
    { role: "user", content: "What is the weather in Springfield?" },
  ]);
  console.log(response.message.content);
} finally {
  await runtime.close();
}
```

Java, with `io.github.watashi-00:aither-sdk` on the classpath (Maven
coordinates in the [Java SDK guide](sdks/aither-java/README.md#quickstart)):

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

Both print `It is 18°C in Springfield.` The same programs live in the
repository and run as cloned, with no provider setup:
`npm ci --prefix examples/quickstart/javascript` then
`npm run hello --prefix examples/quickstart/javascript`, or
`mvn -f examples/quickstart/java/pom.xml compile exec:java -Dexec.mainClass=io.aither.quickstart.Hello`.
The fake provider is also the testing surface: scripted tool calls,
streaming deltas, errors, and record/replay run in CI with zero network
and zero cost; see the [testing guide](docs/testing.md).

### Then connect a real provider

Swap only the provider configuration; tools, lifecycle, and chat calls
stay as above. For a fully local model, install
[Ollama](https://ollama.com), run `ollama pull llama3.2`, and use
`chat: { provider: "ollama", model: "llama3.2:latest" }` in JavaScript
or `.chatProvider("ollama", "llama3.2:latest")` in Java. Hosted OpenAI
and Anthropic providers and OpenAI-compatible endpoints work through the
same configuration with your own key; see the
[JavaScript SDK guide](sdks/aither-js/README.md#quickstart) and the
[Java SDK guide](sdks/aither-java/README.md#quickstart). The
[quickstart workspace applications](examples/quickstart/README.md) build
on this with conversations, uploads, and retrieval against Ollama.

## How it fits

```mermaid
flowchart LR
    Host["Java / TypeScript / JavaScript / C / Lua application"]
    SDK["Host SDK or C ABI"]
    Runtime["Shared Aither Runtime<br/>Lua core + native transport"]
    Providers["Ollama / OpenAI / Anthropic /<br/>OpenAI-compatible or host provider"]
    Stores["Memory / PostgreSQL / Qdrant"]
    Host --> SDK --> Runtime
    Runtime --> Providers
    Runtime --> Stores
```

Aither is not a model provider or database. It gives host applications a
consistent Runtime API while the host chooses models, credentials, and storage.

## Capabilities

| Capability | Included options |
| --- | --- |
| Chat | Ollama, OpenAI, Anthropic, and OpenAI-compatible; streaming where supported |
| Embeddings | Ollama, OpenAI, and OpenAI-compatible |
| Retrieval | In-memory, PostgreSQL, and Qdrant VectorStores |
| Conversation persistence | In-memory and PostgreSQL SessionStores |
| Extensions | Trusted Lua extensions, with typed function declarations, loaded by the Runtime |
| Host integration | Java and JavaScript/TypeScript SDKs; generic native C ABI |

Memory stores are volatile. The PostgreSQL and Qdrant stores are usable
from a clean SDK-only install with no external Lua packages: the
PostgreSQL wire protocol client runs in Lua over the bundled native
transport, and Qdrant point IDs are UUIDv5 values derived in Lua. TLS is
verified by default when `ssl = true`, with `ssl_verify = false` as an
explicit opt-out. Cleartext and MD5 password authentication are refused
without TLS; SCRAM-SHA-256 works either way, and
`SCRAM-SHA-256-PLUS` channel binding is preferred over TLS when the
server offers it. PostgreSQL and Qdrant setup, provider contracts, and
security requirements are in the [persistence guide](docs/persistence.md)
and [retrieval guide](docs/retrieval.md).

Extensions are trusted Lua packages. An extension can declare its
operations in `functions.lua`, and the Java and
TypeScript/JavaScript SDKs generate a typed interface or class from that
declaration, so declared calls return generated types instead of `Object`
or untyped maps. The declaration types keep `integer` distinct from
`float`, because `number` is ambiguous in typed languages. In Java,
annotating a type with `@AitherExtensions("metrics")` is enough:
the Aither Extension Processor shipped in the SDK generates the typed
interface during the normal build, in the same `javac` invocation, with
no separate generation or compilation step. Gradle consumers declare the
same SDK artifact on `annotationProcessor` as well as `implementation`,
and need no Gradle plugin; the `aither-maven-plugin` remains the explicit
generation alternative for Maven builds that prefer a build step. An
extension only discovered at runtime uses a developer-written interface
instead, because no generated type can exist for already compiled code.
The extension manifest declares three versions: the extension's own
version, the Aither version it targets, and an integer compatibility
level. The
current Runtime compatibility level is `COMPATIBILITY_VERSION = 1`. An
extension declaring a lower level still loads, with an explicit deprecation
warning; an extension declaring a higher level is rejected with an explicit
error naming both levels. Official extensions are distributed by name from
the [aither-extensions](https://github.com/watashi-00/aither-extensions)
repository, where the `metrics` extension is published at version 0.2.2, also on LuaRocks as `aither-metrics`.
See the [extension guide](docs/extensions.md) for the manifest, the
declaration types, and the loading rules.

## Why Aither?

- **Instead of calling Ollama directly:** keep one host-facing API as providers
  change, and use the same Runtime for chat, embeddings, and retrieval.
- **Instead of a general orchestration framework:** Aither focuses on an
  embeddable, cross-language Runtime. It can complement LangChain; it is not a
  drop-in replacement for its broader ecosystem.
- **Instead of an inference engine such as llama.cpp:** Aither does not load
  model weights or perform inference. It connects your application to Ollama,
  cloud providers, or a host-supplied adapter.

## Measured baseline

Resident Aitherons are logical state, not per-agent threads or model copies.
The current comparison is the differential benchmark measured on
2026-12-21: every contender held 10,000 resident conversations with unique
256-character instructions and one seeded turn, then ran sequential and
concurrent turns against the same loopback fake provider with a fixed 50 ms
turn delay. Java contenders ran with `-Xms64m -Xmx512m`; the table reports
the mean of two full runs.

| Contender | Init (ms) | Create 10k residents (ms) | RSS with residents (MiB) | Heap delta/resident (B) | Seq p50 (ms) | Concurrent throughput (req/s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Aither (Java SDK) | 146 | 4,643 | 207.8 | 418 | 51.4 | 418 |
| Spring AI 2.1.1 | 825 | 3,299 | 353.2 | 1,841 | 50.8 | 233 |
| LangChain4j 1.25.0 | 407 | 3,959 | 295.6 | 1,116 | 50.8 | 314 |
| LangChain (Python) | 86 | 11,086 | 151.4 | n/a | 51.7 | 793 |

Among the JVM contenders, Aither starts fastest, retains the least managed
heap per resident (418 B), uses the least RSS with 10,000 residents loaded,
and has the highest concurrent throughput in the default configurations
measured. It is not ahead on every row: Spring AI and LangChain4j create and
seed residents faster and have lower sequential turn overhead, and the
Python process has lower RSS and higher throughput in this setup. These
numbers measure resident-state cost and per-turn overhead against a fake
loopback provider, not model quality or hosted-provider latency.

The full table, environment, methodology, limitations, and one-command
reproduction are in
[performance measurements](docs/performance.md#differential-benchmark-spring-ai-and-langchain).
The older per-Aitheron Lua heap table that used to appear here was measured
on an earlier Runtime and no longer matches current resident state; it is
kept only as a historical baseline in that document.

## Project status and roadmap

Aither is in early development. The latest published release is 0.8.0. It
includes the Java SDK, service client, Spring Boot and Spring AI modules,
and the JavaScript SDK with per-platform npm packages, for Windows x86_64,
Linux x86_64 and ARM64, and macOS arm64 (Apple Silicon, macOS 11 or
newer); macOS Intel is not built. The Java artifacts are published to Maven
Central, with the native Runtime for all four platforms in the JAR, and the
JavaScript SDK is published to npm as five packages: the main package plus
one per platform.

The source tree is being prepared for version `0.9.0`. It adds the
Aither Extension Processor for Java, so `@AitherExtensions` generates the
typed extension interface during the normal build, the
`aither-maven-plugin` as the explicit generation alternative,
cancellation that interrupts an in-flight provider call, guided
embedding model migration (`embedding_index_status` and
`reindex_embeddings`) with tombstones and pruning so changing the
embedding model does not silently orphan or resurrect indexed
documents, typed persistence status and retry results in both SDKs,
`openai_compatible` embeddings, typed Java chunking and metadata
filter parity, an inclusive `min_score` retrieval threshold, and a
Qdrant store that needs no external Lua packages. Configuration and
options are closed sets in 0.9.0: unknown keys and silently ignored
options fail naming the key instead of being dropped. The full delta,
breaking changes, and migration steps are in
[docs/release-0.9.0.md](docs/release-0.9.0.md). Native builds
now compile the bundled Lua 5.5.1 sources from the pinned Umbra fork
commit, byte-identical to the upstream v5.5.1 tag, on every platform
including the Windows `lua55.dll`. Umbra stays stock in these builds;
language changes are planned only after 1.0.0. The development CLI
lives in its own repository,
[aither-cli](https://github.com/watashi-00/aither-cli), with Devkits,
Extensions, Service, and Doctor; binaries for Linux, macOS, and Windows
are published in its
[releases](https://github.com/watashi-00/aither-cli/releases). Official
extensions are distributed by name from
[aither-extensions](https://github.com/watashi-00/aither-extensions),
where `metrics` 0.2.2 is published, also on LuaRocks as `aither-metrics`.

Public 0.x APIs may change incompatibly before 1.0. The scheduler
control-plane prototype is experimental; see the
[concurrency guide](docs/concurrency.md) for its limits.
Supported SDK platforms are listed in the [Java guide](sdks/aither-java/README.md)
and [JavaScript guide](sdks/aither-js/README.md).

Current milestones are tracked openly:

- Improve clean-checkout onboarding and the first retrieval path: [#63](https://github.com/watashi-00/Aither/issues/63).
- Expand live PostgreSQL and Qdrant integration coverage: [#61](https://github.com/watashi-00/Aither/issues/61).
- Measure resident-agent and scheduler capacity beyond Lua heap: [#62](https://github.com/watashi-00/Aither/issues/62).

Browse [good first issues](https://github.com/watashi-00/Aither/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22),
[help wanted](https://github.com/watashi-00/Aither/issues?q=is%3Aissue+is%3Aopen+label%3A%22help+wanted%22),
or join [Discussions](https://github.com/watashi-00/Aither/discussions).

## Documentation

- [Runnable quickstarts](examples/quickstart/README.md)
- [Java SDK](sdks/aither-java/README.md) · [JavaScript/TypeScript SDK](sdks/aither-js/README.md)
- [Provider guide](docs/providers.md) · [Public API and compatibility](docs/sdk-contract.md)
- [Persistence](docs/persistence.md) · [Retrieval](docs/retrieval.md) · [Standalone service](docs/service.md)
- [Context budget and token counting](docs/context-budget.md) · [Observability, usage, and cost](docs/observability.md)
- [Native transport and C ABI](docs/native-transport.md) · [Lua extensions](docs/extensions.md)
- [Testing: fake provider, record/replay, evals](docs/testing.md)
- [Build and test from source](docs/BUILDING.md) · [Concurrency and scale](docs/concurrency.md)
- [Contributing](CONTRIBUTING.md) · [Support](SUPPORT.md) · [Security](SECURITY.md)

## License

Aither is distributed under the Apache License 2.0; see [LICENSE](LICENSE).
The bundled Lua runtime is separately licensed under MIT; see
[LUA-LICENSE.txt](LUA-LICENSE.txt).
