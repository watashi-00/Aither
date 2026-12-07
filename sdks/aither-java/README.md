# Java SDK

`AitherRuntime` manages the embedded Runtime lifecycle and provides typed APIs
for chat, embeddings, retrieval, persistence, and opt-in resident Aitherons.
The optional `aither-service-client` artifact adds `AitherClient` for typed
embedding and retrieval operations over either the embedded Runtime or
standalone HTTP service. Applications that only use the embedded Runtime do
not need Jackson.

## Maven modules

The Java SDK is split into installable artifacts and one Maven aggregator:

- [`runtime/`](./runtime/) contains the embedded Runtime API and JNI bridge,
  published on Maven Central as `aither-sdk`. Its Java and native sources live under
  `runtime/src/`.
- [`service-client/`](./service-client/) contains the optional HTTP client,
  published on Maven Central as `aither-service-client`.
- [`spring-boot-starter/`](./spring-boot-starter/) contains optional Spring Boot
  auto-configuration; its artifact is not yet published to Maven Central.
- [`spring-ai/`](./spring-ai/) contains optional Spring AI chat and embedding
  adapters; its artifact is not yet published to Maven Central.
- [`build/`](./build/) contains the Maven aggregator that builds all modules
  together.

## Java API layout

Public types are grouped by responsibility so imports distinguish runtime
handles, capability values, configuration, and the optional service client:

| Package | Types | Role |
| --- | --- | --- |
| `io.aither.sdk.runtime` | `AitherRuntime`, `AitherRuntimeBuilder`, `Aitheron`, `AitheronConfig`, `ChatStream`, `SessionStoreConfig`, `PersistenceStatus` | Embedded runtime lifecycle, persistence, and live handles |
| `io.aither.sdk.chat` | `ChatEventStream`, `ChatMessage`, `ChatOptions`, `ChatProviderConfig`, `ChatResponse`, `ChatStreamEvent`, `ChatUsage` | Chat inputs, options, streams, and immutable response values |
| `io.aither.sdk.embedding` | `Embedding`, `EmbeddingProviderConfig` | Embedding values and provider configuration |
| `io.aither.sdk.retrieval` | `Document`, `VectorSearchResult`, `VectorStoreConfig` | Retrieval values, document deletion, and VectorStore configuration |
| `io.aither.sdk.service` | `AitherServiceDeployment` | Declarative deployment settings; does not launch a service |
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
`Async`. `Aitheron.chatAsync(...)` and `chatWithOptionsAsync(...)` return a
`CompletableFuture`. `ChatStream` implements the `ChatEventStream` interface.
It is not an asynchronous stream: it is a pull-based iterator, and reads such
as `hasNext()` may block while waiting for provider output. `isStarted()` and
`isClosed()` report the embedded Runtime lifecycle without changing it.

## Maven dependency

Version `0.2.0` of the core SDK is published on Maven Central. Add this
dependency to a Maven project:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-sdk</artifactId>
    <version>0.2.0</version>
</dependency>
```

Maven Central is enabled by default; no additional repository declaration is
needed. This core artifact does not depend on Jackson. To use the optional
standalone HTTP client, also add:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-service-client</artifactId>
    <version>0.2.0</version>
</dependency>
```

## Spring Boot integration (source preview)

The optional `aither-spring-boot-starter` artifact targets Spring Boot 4.2.0
and Java 17 or newer. The Spring modules are present in this repository but
were not published to Maven Central with version `0.2.0` at the time of this
release. The dependencies below resolve when building the complete Maven
aggregator locally; they will not resolve from Central until those modules are
published. The starter does not add Spring dependencies to applications unless
they already use Spring Boot:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-spring-boot-starter</artifactId>
    <version>0.2.0</version>
</dependency>
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-service-client</artifactId>
    <version>0.2.0</version>
</dependency>
```

Set `aither.transport` to `embedded`, `service`, or `auto` (the default).
`embedded` creates an `AitherRuntime` bean and closes it with the application
context. `service` creates only the HTTP client and never initializes the
native Runtime. `auto` tries the embedded Runtime first and selects service
transport only when native linkage fails and `aither.service.uri` is set;
provider or request failures never trigger a transport switch. The auto-mode
client owns and closes its embedded Runtime with the context.

The embedded binaries currently support Windows x86_64 and Linux x86_64 with
glibc 2.17 or newer. Use `service` on other platforms. JDK 24 and newer may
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

## Spring AI integration

The optional `aither-spring-ai` artifact targets Spring AI 2.1.0, Spring Boot
4.2.0, and Java 17 or newer. It provides synchronous embeddings and
synchronous and streaming chat through Spring AI's `EmbeddingModel` and
`ChatModel` APIs. It does not add Spring dependencies to the base SDK.

The adapter uses the shared Runtime and `AitherClient` managed by
`aither-spring-boot-starter`. Embeddings support embedded and service
transports. Chat currently requires embedded transport; remote chat depends on
the future service chat route and client. There is no default provider or
model. See the [Spring AI module README](./spring-ai/README.md) for dependency
versions, configuration, capability and error matrices, and the
[Spring examples](../../examples/spring/).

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

`deleteDocuments(...)` returns the number of deletions confirmed by the
configured VectorStore. For an outbox-backed store, a queued deletion returns
zero until the remote store confirms it. `persistenceStatus()` returns
`PersistenceStatus` values keyed by store capability; `retryPersistence()`
returns provider retry results for stores that support the outbox API. These
maps are empty when no configured store exposes the corresponding operation.

Option keys beginning with `_aither_` are reserved for Runtime internals and
are rejected by the typed Java option APIs.

## Standalone service client

The standalone service exposes embeddings, indexing, and retrieval over local
HTTP. It must already be running; `AitherClient` from the optional
`aither-service-client` artifact never starts or stops the service and does not
invoke Docker.

```java
import io.aither.sdk.client.AitherClient;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.VectorSearchResult;
import java.util.List;

try (AitherClient client = AitherClient.builder()
    .mode(AitherClient.Mode.SERVICE_ONLY)
    .serviceUri("http://127.0.0.1:8080")
    .build()) {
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
import io.aither.sdk.runtime.AitherRuntime;
import java.util.Map;

try (AitherClient client = AitherClient.builder()
    .mode(AitherClient.Mode.AUTO)
    .serviceUri("http://127.0.0.1:8080")
    .embeddedRuntime(() -> AitherRuntime.builder()
        .embeddingProvider("ollama", "nomic-embed-text:latest")
        .vectorStore("memory", Map.of("max_documents", 10_000))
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
verification. Remote plaintext HTTP with a bearer token is rejected. The
client does not provide chat. Keep bearer tokens in a secret store rather than
source control.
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
import io.aither.sdk.runtime.AitherRuntime;
import java.util.Map;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("acme-chat", Map.of(
        "module_path", "/opt/my-app/providers/acme_chat.lua",
        "model", "my-model"
    ))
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
            if (event.type().equals("delta")) {
                System.out.print(event.content());
            } else if (event.type().equals("completed")) {
                System.out.println("\nModel: " + event.response().model());
            }
        }
    }
}
```

For non-blocking Aitheron calls, `chatAsync(...)` returns a
`CompletableFuture<ChatResponse>`. Async calls use the Runtime's bounded worker
pool; configure it with `concurrency(maxInFlight, maxQueued)` and optionally
provide a worker count and event limit. Cancelling the future requests
cancellation of the native execution. Async chat currently requires a provider
that supports the native worker transport, such as the built-in Ollama chat
provider. The future completes with the final response; use `chatStream(...)`
when the caller needs incremental deltas.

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
options, use the map overload:

```java
import io.aither.sdk.runtime.AitherRuntime;
import java.util.Map;

AitherRuntime.builder()
    .chatProvider("ollama", Map.of(
        "model", "llama3.2:latest",
        "mode", "cloud",
        "api_key", System.getenv("OLLAMA_API_KEY")
    ));
```

Chat generation options can be passed as a map to either the stateless
`runtime.chat(messages, options)` API or `aitheron.chat(message, options)`. Use
the Aitheron API only when the host needs retained conversation history. The
generic `invoke(method, arguments...)` method remains available for custom Lua
Runtime extensions.

The separate [`ChatExample`](../../examples/sdk/aither-java/io/aither/sdk/examples/ChatExample.java),
[`EmbeddingExample`](../../examples/sdk/aither-java/io/aither/sdk/examples/EmbeddingExample.java), and
[`AitheronExample`](../../examples/sdk/aither-java/io/aither/sdk/examples/AitheronExample.java) demonstrate the
independent capabilities. `scripts/test-all.ps1` and `scripts/test-all.sh`
compile all three examples as part of validation. The examples require a local
Ollama instance and their corresponding models to run.

Load multiple Lua extensions through the typed SDK API. Source configuration,
selection, and extension-specific settings use a fluent builder rather than
nested maps:

```java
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
Object result = runtime.invokeExtension(
    "com.acme.greeting",
    "greet",
    ExtensionArguments.builder().put("name", "Ada").build()
);
```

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
Object result = runtime.invokeExtensionCapability(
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

The SDK bundles **Windows x86_64** and **Linux x86_64 (glibc 2.17+)** native
libraries. Linux builds use a Lua 5.5 shared library built against the same
glibc baseline. Consumers need a supported JDK and operating system, but do
not need to install Lua, OpenSSL, a C compiler, or separate Aither native
libraries. Examples are not packaged. The optional service client and Spring
integration modules use the embedded bundle transitively through `aither-sdk`;
service-only client mode does not initialize the native Runtime.

## Build and package on Windows

Build the native binaries first. CMake locates `lua55.dll` beside the `lua.exe`
on `PATH`; if that is unavailable, pass its path explicitly:

```powershell
$env:JAVA_HOME = "C:\Path\To\JDK"
cmake -S .\native -B .\build\native -G Ninja `
  -DCMAKE_C_COMPILER=clang-cl `
  -DAITHER_BUILD_JAVA_SDK=ON `
  -DLUA_INCLUDE_DIR="$PWD\native\.deps\lua-5.5.1\include" `
  -DLUA_LIBRARIES="$PWD\native\.deps\lua-5.5.1\lua55.lib"
cmake --build .\build\native
mvn -f .\sdks\aither-java\build\pom.xml clean install
```

If CMake cannot locate the DLL beside `lua.exe`, add
`-DAITHER_LUA_RUNTIME_LIBRARY="C:\Path\To\Lua\lua55.dll"` to the configure
command.

The local Windows build produces the `aither-sdk`,
`aither-service-client`, `aither-spring-boot-starter`, and `aither-spring-ai`
JARs at version `0.2.0`. Only the core SDK JAR contains native Runtime assets;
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
glibc 2.17-compatible environment; `.github/workflows/runtime.yaml` uses
manylinux2014 to check that baseline. The Spring modules are built and
installed alongside the SDK.

## Run the examples

Examples live outside the SDK JAR and are compiled separately:

```powershell
New-Item -ItemType Directory -Force .\sdks\aither-java\runtime\target\examples | Out-Null
javac -cp .\sdks\aither-java\runtime\target\classes `
  -d .\sdks\aither-java\runtime\target\examples `
  .\examples\sdk\aither-java\io\aither\sdk\examples\ChatExample.java
java --enable-native-access=ALL-UNNAMED `
  -cp ".\sdks\aither-java\runtime\target\classes;.\sdks\aither-java\runtime\target\examples" `
  io.aither.sdk.examples.ChatExample "Say hello briefly."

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
