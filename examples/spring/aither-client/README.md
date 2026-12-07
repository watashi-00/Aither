# Spring Boot AitherClient example

This application injects the `AitherClient` managed by
`aither-spring-boot-starter` and runs one embedding request at startup.

## Prerequisites

- JDK 17 or newer and Maven.
- Ollama installed and running locally with the embedding model available:

  ```sh
  ollama pull nomic-embed-text:latest
  ```

  If Ollama is not already running, start `ollama serve` in a separate
  terminal.

- The Aither Java SDK installed in the local Maven repository. Follow the
  platform-specific native build and install instructions in the
  [Java SDK guide](../../../sdks/aither-java/README.md).

The sample uses embedded transport and therefore requires a platform supported
by the Java SDK's native bundle. It does not start Ollama or another service.

## Run

From the repository root, install the Java modules after building the native
SDK, then start the application:

```sh
mvn -B -f sdks/aither-java/build/pom.xml clean install
mvn -f examples/spring/aither-client/pom.xml spring-boot:run
```

## Expected output

The provider returns a model name and vector dimension similar to:

```text
Model: nomic-embed-text:latest
Dimensions: 768
```

The reported vector dimension is supplied by the configured Ollama model.
