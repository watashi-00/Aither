# Aither quickstarts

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

The quickstart build files in this source tree pin version `0.9.0`,
which has not been published yet; the latest published release is
`0.8.0`. Until 0.9.0 ships, either install the SDK artifacts from this
checkout as the Java quickstart describes, or set the quickstart
dependency version to `0.8.0` to resolve the published packages from
Maven Central and npm.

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
