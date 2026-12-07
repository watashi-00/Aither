# Spring AI Aither example

This Spring Boot WebFlux application uses the Aither `ChatModel` for a
server-sent event chat endpoint and the Aither `EmbeddingModel` for an
embedding endpoint.

## Prerequisites

- JDK 17 or newer and Maven.
- Ollama installed and running locally with both configured models:

  ```sh
  ollama pull llama3.2:latest
  ollama pull nomic-embed-text:latest
  ```

  If Ollama is not already running, start `ollama serve` in a separate
  terminal.

- The Aither Java SDK installed in the local Maven repository. Follow the
  platform-specific native build and install instructions in the
  [Java SDK guide](../../../sdks/aither-java/README.md).

The sample uses embedded transport and therefore requires a platform supported
by the Java SDK's native bundle. The web server binds to loopback only. It does
not start Ollama or another service.

## Run

From the repository root, install the Java modules after building the native
SDK, then start the application:

```sh
mvn -B -f sdks/aither-java/build/pom.xml clean install
mvn -f examples/spring/aither-spring-ai/pom.xml spring-boot:run
```

Stream a response and request an embedding:

```sh
curl -N -X POST -H "Content-Type: text/plain" \
  --data "Say hello briefly." http://127.0.0.1:8080/chat
curl -X POST -H "Content-Type: text/plain" \
  --data "Aither runtime" http://127.0.0.1:8080/embedding
```

## Expected output

The chat endpoint emits text chunks as server-sent events:

```text
data: Hello

data: there!
```

The embedding endpoint returns the configured model and its vector dimension:

```json
{"dimensions":768}
```

Chat wording and chunk boundaries vary by provider response. The embedding
dimension is reported by the configured model.
