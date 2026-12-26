# Aither quickstarts

## First success: no key and no Ollama

Start here. Each backend ships a `Hello` program that runs the real
Runtime tool loop against the scripted fake provider, so the first run
needs no API key and no model download. Both print
`It is 18°C in Springfield.`

JavaScript (Node.js 22 or newer), from the repository root:

```sh
npm ci --prefix examples/quickstart/javascript
npm run hello --prefix examples/quickstart/javascript
```

Java (JDK 17 or newer and Maven), from the repository root:

```sh
mvn -f examples/quickstart/java/pom.xml compile exec:java -Dexec.mainClass=io.aither.quickstart.Hello
```

The build files pin the published release, so both commands resolve
from npm and Maven Central as cloned; the latest published release is
`0.8.0`. To talk to a real model afterwards, swap only the provider
configuration in `hello.js` or `Hello.java` as their comments describe,
or continue to the workspace applications below. The fake provider is
also the testing surface; see the
[testing guide](../../docs/testing.md).

## Then: the workspace applications

The quickstarts are complete local AI workspace applications, not isolated
chat snippets. Each one uses the same React interface for conversations,
persistent sessions, document uploads, retrieval-augmented answers, and
application-level agent tools.

## What you'll build

- A local web workspace at `http://127.0.0.1:3001`.
- Chat and embedding powered by Ollama.
- Sessions and uploaded `.txt`, `.md`, and `.csv` files persisted locally.
- In-memory vector search, rebuilt from saved files when the app starts.
- An app-level agent that can search knowledge, list files, and check the
  runtime time.

## Requirements

- Windows x86_64, Linux x86_64 or ARM64, or macOS arm64 (Apple
  Silicon, macOS 11 or newer); macOS Intel is not built.
- Ollama running locally.
- Node.js 22 or newer and npm.
- JDK 17 or newer and Maven for the Java version.

Download both default models:

```sh
ollama pull llama3.2:latest
ollama pull nomic-embed-text:latest
```

Build the shared React interface once from the repository root:

```sh
cd examples/quickstart/web
npm ci
npm run build
```

Choose a backend:

- [Java with Maven Central](java/README.md), using
  `io.github.watashi-00:aither-sdk`.
- [JavaScript with npm](javascript/README.md), using
  `@aither-runtime/sdk-js`.

The quickstart build files pin the published release, so they
resolve from Maven Central and npm as cloned. The latest published
release is `0.8.0`. This source tree is prepared for `0.9.0`, which
has not been published yet; to run the quickstarts against this
checkout instead, install
the SDK artifacts from it as the Java quickstart describes. After
0.9.0 is published, the follow-up that moves `PUBLISHED_VERSION` to
0.9.0 and reruns `scripts/sync-version.py` moves these pins to 0.9.0
with it.

The published Java and JavaScript SDK packages include native runtime
binaries for Windows x86_64, Linux x86_64 and ARM64, and macOS arm64
(Apple Silicon, macOS 11 or newer); macOS Intel is not built.

## Local data and configuration

The app binds only to `127.0.0.1`. By default, each backend saves workspace
data under its own `data/` directory; these files are local and ignored by Git.
Set `AITHER_PORT`, `AITHER_DATA_FILE`, or `AITHER_WEB_DIST` to override the
port, workspace file, or built React directory.

The default vector store is in memory. Uploaded file text and metadata are
persisted locally, then re-embedded when the app restarts.
