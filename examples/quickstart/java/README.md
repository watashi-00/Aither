# Java quickstart

## First success: no key and no Ollama

From the repository root:

```sh
mvn -f examples/quickstart/java/pom.xml compile exec:java -Dexec.mainClass=io.aither.quickstart.Hello
```

`Hello.java` runs the real Runtime tool loop against the scripted fake
provider and prints `It is 18°C in Springfield.` No API key or model
download is needed; JDK 17 or newer and Maven are the only
requirements besides a supported platform (Windows x86_64, Linux x86_64
or ARM64, or macOS arm64; macOS Intel is not built). To talk to a real
model, swap the provider configuration as the comment in `Hello.java`
describes.

## Then: the workspace application

Run the complete Aither workspace application with the Java SDK
`io.github.watashi-00:aither-sdk` and the shared React interface.

The `pom.xml` pins the published release, so it resolves as cloned;
the latest published release on Maven Central is `0.8.0`. This source tree is prepared for
`0.9.0`, which has not been published yet; after it ships, the
follow-up that moves `PUBLISHED_VERSION` to 0.9.0 and reruns
`scripts/sync-version.py` moves this pin to 0.9.0 with it. To run the
code in this tree instead, install the local artifacts as described
next and pass `-Daither.version=0.9.0` to the Maven command below.

To run this quickstart against a repository checkout instead of Maven
Central, build
the native Runtime as described in [`docs/BUILDING.md`](../../../docs/BUILDING.md),
then install the local Java SDK artifacts from the repository root:

```sh
mvn -B -f sdks/aither-java/build/pom.xml install
```

After the install succeeds, run the quickstart command below from the repository
root. This local build uses the SDK sources in the checkout and does not publish
anything to Maven Central.

## Requirements

- JDK 17 or newer and Maven.
- Windows x86_64, Linux x86_64 or ARM64, or macOS arm64 (Apple
  Silicon, macOS 11 or newer); macOS Intel is not built.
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
