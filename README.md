# Aither

**Run AI inside your application, in the language you already use.**

![Aither streaming chat demo](docs/public/demo.gif)

[![CI](https://github.com/watashi-00/Aither/actions/workflows/sdk-orchestrator.yaml/badge.svg?branch=main)](https://github.com/watashi-00/Aither/actions/workflows/sdk-orchestrator.yaml)
[![Latest release](https://img.shields.io/github/v/release/watashi-00/Aither)](https://github.com/watashi-00/Aither/releases)
[![Maven Central](https://img.shields.io/maven-central/v/io.github.watashi-00/aither-sdk?logo=apachemaven)](https://central.sonatype.com/artifact/io.github.watashi-00/aither-sdk)

Aither embeds chat, streaming, embeddings, and retrieval in host applications
through one shared Runtime. Use the typed **Java** or **TypeScript/JavaScript**
SDKs, or integrate through the **C ABI**. Lua powers the Runtime and its trusted
extension system; Java and JavaScript application developers work through their
host-language APIs.

Aither connects to local or cloud model providers. It does not ship model
weights, require a Python sidecar, or replace your model server.

The Java and JavaScript SDKs bundle their native Runtime dependencies for
Windows and Linux x86_64. App developers do not need to install Lua, OpenSSL,
CMake, or a compiler. The first-party PostgreSQL store works from the same
clean install: it speaks the PostgreSQL wire protocol itself over the
bundled native transport, with no external Lua packages; see the
[persistence guide](docs/persistence.md). See the
[Java and JavaScript quickstarts](examples/quickstart/README.md),
the [SDK guides](#documentation), and the
[source-build guide](docs/BUILDING.md) for contributor setup.

## Quickstart (JavaScript/TypeScript)

Prerequisites: Node.js 22+, Windows or Linux x86_64, and a model provider —
for example [Ollama](https://ollama.com) with `ollama pull llama3.2`.

```bash
npm install @aither-runtime/sdk-js
```

```js
import { createRuntime } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: { provider: "ollama", model: "llama3.2:latest" }
});
try {
  await runtime.start();
  const response = await runtime.chat([
    { role: "user", content: "What is Aither?" }
  ]);
  console.log(response.message.content);
} finally {
  await runtime.close();
}
```

Hosted and OpenAI-compatible endpoints work through the same configuration;
see the [JavaScript SDK guide](sdks/aither-js/README.md#quickstart).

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
| Embeddings | Ollama and OpenAI |
| Retrieval | In-memory, PostgreSQL, and Qdrant VectorStores |
| Conversation persistence | In-memory and PostgreSQL SessionStores |
| Extensions | Trusted Lua extensions, loaded by the Runtime |
| Host integration | Java and JavaScript/TypeScript SDKs; generic native C ABI |

Memory stores are volatile. The PostgreSQL store is usable from a clean
SDK-only install: its wire protocol client runs in Lua over the bundled
native transport, so no external Lua packages are required. TLS is
verified by default when `ssl = true`, with `ssl_verify = false` as an
explicit opt-out, and SCRAM-SHA-256 and MD5 password authentication are
supported. The Qdrant store still uses the optional `luaossl` package for
stable UUIDv5 point IDs. PostgreSQL and Qdrant setup, provider contracts,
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
[concurrency and scale](docs/concurrency.md). A reproducible Linux
differential benchmark against Spring AI and LangChain, with process RSS,
throughput, and p50/p95/p99 latency for 10,000 resident conversations, is in
[performance measurements](docs/performance.md#differential-benchmark-spring-ai-and-langchain).

## Project status and roadmap

Aither is in early development. The 0.6.0 release includes the Java SDK,
service client, Spring Boot and Spring AI modules, and the JavaScript SDK
with per-platform npm packages. The Java artifacts are published to Maven
Central and the JavaScript SDK to npm.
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
