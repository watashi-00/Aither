# Aither

**Run AI inside your application, in the language you already use.**

![Aither streaming chat demo](docs/public/demo.gif)

[![CI](https://github.com/watashi-00/Aither/actions/workflows/sdk-orchestrator.yaml/badge.svg?branch=main)](https://github.com/watashi-00/Aither/actions/workflows/sdk-orchestrator.yaml)
[![Latest release](https://img.shields.io/github/v/release/watashi-00/Aither)](https://github.com/watashi-00/Aither/releases)
[![Maven Central 0.3.0](https://img.shields.io/badge/Maven_Central-0.3.0-blue?logo=apachemaven)](https://repo.maven.apache.org/maven2/io/github/watashi-00/aither-sdk/0.3.0/aither-sdk-0.3.0.pom)

Aither embeds chat, streaming, embeddings, and retrieval in host applications
through one shared Runtime. Use the typed **Java** or **TypeScript/JavaScript**
SDKs, or integrate through the **C ABI**. Lua powers the Runtime and its trusted
extension system; Java and JavaScript application developers work through their
host-language APIs.

Aither connects to local or cloud model providers. It does not ship model
weights, require a Python sidecar, or replace your model server.

## Quickstart

Both examples use [Ollama](https://ollama.com/) and the `llama3.2:latest` model.
Install and start Ollama, then download the model:

```sh
ollama pull llama3.2:latest
```

### Java

Add the published SDK to your `pom.xml`:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-sdk</artifactId>
    <version>0.3.0</version>
</dependency>
```

Stream a response:

```java
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.ChatStream;
import java.util.List;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .timeoutSeconds(90)
    .build()
    .start()) {
    try (ChatStream stream = runtime.chatStream(
        List.of(ChatMessage.user("What does Aither do?"))
    )) {
        for (ChatStreamEvent event : stream) {
            if (event.type().equals("delta")) {
                System.out.print(event.content());
            } else if (event.type().equals("completed")) {
                System.out.println();
            }
        }
    }
}
```

### TypeScript / JavaScript

Install the SDK from npm:

```sh
npm install @aither-runtime/sdk-js
```

Start the Runtime and consume its async stream:

```ts
import { createRuntime, type ChatMessage } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: { provider: "ollama", model: "llama3.2:latest" },
  timeout: 90
});
const messages: ChatMessage[] = [
  { role: "user", content: "What does Aither do?" }
];

try {
  await runtime.start();
  const stream = await runtime.chatStream(messages, {}, {});
  for await (const event of stream) {
    if (event.type === "delta") {
      process.stdout.write(event.content);
    } else {
      process.stdout.write("\n");
    }
  }
} finally {
  await runtime.close();
}
```

The Java and JavaScript SDKs include their native Runtime dependencies for
Windows and Linux x86_64. App developers do not need to install Lua, OpenSSL,
CMake, or a compiler. See each SDK guide for platform requirements and the
[source-build guide](docs/BUILDING.md) for contributor setup.

## How it fits

```mermaid
flowchart LR
    Host["Java / TypeScript / JavaScript / C / Lua application"]
    SDK["Host SDK or C ABI"]
    Runtime["Shared Aither Runtime<br/>Lua core + native transport"]
    Providers["Ollama / OpenAI / Anthropic<br/>or host provider"]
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
| Chat | Ollama, OpenAI, and Anthropic; streaming where supported |
| Embeddings | Ollama and OpenAI |
| Retrieval | In-memory VectorStore, first-party PostgreSQL and Qdrant stores |
| Conversation persistence | In-memory SessionStore and first-party PostgreSQL store |
| Extensions | Trusted Lua extensions, loaded by the Runtime |
| Host integration | Java and JavaScript/TypeScript SDKs; generic native C ABI |

Memory stores are volatile. PostgreSQL and Qdrant setup, provider contracts,
and security requirements are in the [persistence guide](docs/persistence.md)
and [retrieval guide](docs/retrieval.md).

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
The following local Windows run measured Lua-managed heap with a synthetic
provider:

| Scenario | Aitherons | Retained Lua heap | Average per Aitheron |
| --- | ---: | ---: | ---: |
| Empty history, no instructions | 1,000 | 254.5 KiB | 261 B |
| Empty history, no instructions | 10,000 | 2,599.6 KiB | 266 B |
| Empty history, no instructions | 20,000 | 5,242.2 KiB | 268 B |
| Unique 256-character instructions | 20,000 | 11,247.0 KiB | 576 B |
| One short chat turn each | 20,000 | 10,429.0 KiB | 534 B |

These are Lua heap measurements, not process RSS or a capacity guarantee. They
exclude native allocations, active requests, and model memory. The benchmark
command and limitations are documented in
[concurrency and scale](docs/concurrency.md).

## Project status and roadmap

Aither is in early development. The 0.3.0 release includes the Java SDK,
service client, Spring Boot and Spring AI modules, and the JavaScript SDK.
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

- [Java SDK](sdks/aither-java/README.md) · [JavaScript/TypeScript SDK](sdks/aither-js/README.md)
- [Provider guide](docs/providers.md) · [Public API and compatibility](docs/sdk-contract.md)
- [Persistence](docs/persistence.md) · [Retrieval](docs/retrieval.md) · [Standalone service](docs/service.md)
- [Native transport and C ABI](docs/native-transport.md) · [Lua extensions](docs/extensions.md)
- [Build and test from source](docs/BUILDING.md) · [Concurrency and scale](docs/concurrency.md)
- [Contributing](CONTRIBUTING.md) · [Support](SUPPORT.md) · [Security](SECURITY.md)

## License

Aither is distributed under the Apache License 2.0; see [LICENSE](LICENSE).
The bundled Lua runtime is separately licensed under MIT; see
[LUA-LICENSE.txt](LUA-LICENSE.txt).
