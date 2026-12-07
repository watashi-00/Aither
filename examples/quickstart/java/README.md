# Java quickstart

Run the complete Aither workspace application with the Java SDK
`io.github.watashi-00:aither-sdk:0.3.1` and the shared React interface.

Version 0.3.1 is prepared in this repository but is not yet published to
Maven Central. The documented Maven command will work after that release is
published.

## Requirements

- JDK 17 or newer and Maven.
- Windows or Linux on x86_64.
- Ollama running locally with `llama3.2:latest` and `nomic-embed-text:latest`.
- The React interface built as described in the
  [quickstart overview](../README.md).

## Run

From the repository root:

```sh
mvn -f examples/quickstart/java/pom.xml compile exec:java
```

Open [http://127.0.0.1:3001](http://127.0.0.1:3001). The app provides
conversations, saved sessions, knowledge-file upload and search, and an
application-level agent with knowledge-search, document-listing, and local-time
tools.

On JDK 24 or newer, set `MAVEN_OPTS=--enable-native-access=ALL-UNNAMED` before
running Maven to enable the SDK's bundled JNI libraries without a JVM warning.

The workspace is saved to `examples/quickstart/java/data/workspace.json` by
default. See the [quickstart overview](../README.md) for environment-variable
overrides and supported model setup.
