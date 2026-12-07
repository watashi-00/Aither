# Aither Spring AI

`aither-spring-ai` provides optional Spring AI `EmbeddingModel` and `ChatModel`
adapters for the Aither Java SDK. It targets Spring Boot 4.2.0, Spring AI 2.1.0,
and Java 17 or newer. Spring dependencies are optional and do not impose
versions on applications.

## Dependencies

Import the Spring Boot and Spring AI BOMs in the application and add the model
API and retry artifacts alongside this module:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-spring-ai</artifactId>
    <version>0.2.0</version>
</dependency>
<dependency>
    <groupId>org.springframework.ai</groupId>
    <artifactId>spring-ai-model</artifactId>
</dependency>
<dependency>
    <groupId>org.springframework.ai</groupId>
    <artifactId>spring-ai-retry</artifactId>
</dependency>
```

The module depends on `aither-spring-boot-starter` and
`aither-service-client`. The starter manages the shared `AitherClient` and
Runtime lifecycle.

## Configuration and activation

Set the provider and model explicitly; neither has a default. Spring AI model
adapters are opt-in through the Spring AI provider selectors:

```yaml
spring:
  ai:
    model:
      embedding: aither
      chat: aither
    aither:
      chat:
        options:
          temperature: 0.2
          top_p: 0.9
      embedding:
        options:
          dimensions: 768

aither:
  transport: auto
  chat:
    provider: ollama
    model: llama3.2:latest
    options:
      temperature: 0.2
  embedding:
    provider: ollama
    model: nomic-embed-text:latest
    options:
      dimensions: 768
  service:
    uri: http://127.0.0.1:8080
```

`spring.ai.model.chat=aither` activates the stateless `AitherChatModel`;
`spring.ai.model.embedding=aither` activates `AitherEmbeddingModel`.
Applications can set either selector to `none` to disable Spring AI auto-
configuration. User-provided model beans take precedence.

The embedding adapter uses the configured `AitherClient`, including service
transport. It preserves input order and splits requests into batches of at
most 64. Empty and blank inputs fail explicitly. Aither's `List<Double>`
vectors are converted to Spring AI `float[]`, with the expected loss of
precision. `dimensions()` uses an explicitly configured dimensions value when
available; otherwise it makes and caches its first embedding request only when
called, never at startup.

The chat adapter is stateless and currently supports embedded transport only.
It maps text-only system, user, assistant, and tool-response messages. Media,
assistant tool calls, and tool error messages fail explicitly. Tool responses
are sent as plain `tool` role text because the Aither chat contract does not
carry Spring AI tool-call identifiers or names. Remote chat becomes available
only after the Aither service chat route and client are implemented.

Spring AI `ChatOptions` map to Aither provider options using
`frequency_penalty`, `max_tokens`, `presence_penalty`, `stop`, `temperature`,
`top_k`, and `top_p`. `AitherChatOptions` additionally supports arbitrary
provider-specific options; the configured provider and model cannot be
overridden per request. `spring.ai.aither.chat.options.*` supplies request
defaults, while `aither.chat.options.*` configures the Runtime provider.
Embedding request options support the configured model and dimensions only;
other `spring.ai.aither.embedding.options.*` keys fail during startup.

Streaming returns one `ChatResponse` per Aither `delta` and a final empty
assistant chunk carrying completion metadata. Stream reads run on Reactor's
bounded elastic scheduler because the embedded Runtime serializes native
operations on its owner thread. Cancellation, completion, and errors close the
underlying `ChatEventStream`.

## Error mapping

| Failure | Spring AI exception |
| --- | --- |
| Service HTTP 408, 502, or 503 | `TransientAiException` |
| Other service HTTP errors | `NonTransientAiException` |
| Embedded provider and other model failures | `NonTransientAiException` |
| Invalid input or unsupported message content | `IllegalArgumentException` or `UnsupportedOperationException` |

The module does not retry requests. It classifies service statuses for the
Spring AI retry infrastructure; embedded provider failures are non-transient.

## Validation

The module is part of the Java Maven reactor. It is compiled against the
Spring AI 2.1.0 and Spring Boot 4.2.0 BOMs and the repository's Java CI matrix.
