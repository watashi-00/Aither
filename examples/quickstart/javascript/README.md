# JavaScript quickstart

Run the complete Aither workspace application with the npm package
`@aither-runtime/sdk-js` and the shared React interface.

The `package.json` in this source tree pins version `0.9.0`, which has
not been published yet; the latest published release on npm is
`0.8.0`. To run against the published packages today, set the
`@aither-runtime/sdk-js` dependency in the quickstart `package.json`
to `0.8.0` and reinstall.

## Requirements

- Node.js 22 or newer.
- Windows x86_64, Linux x86_64 or ARM64, or macOS arm64 (Apple
  Silicon, macOS 11 or newer); macOS Intel is not built.
- Ollama running locally with `llama3.2:latest` and `nomic-embed-text:latest`.
- The React interface built as described in the
  [quickstart overview](../README.md).

## Run

From the repository root:

```sh
cd examples/quickstart/javascript
npm ci
npm start
```

Open [http://127.0.0.1:3001](http://127.0.0.1:3001). The app provides
conversations, saved sessions, knowledge-file upload and search, and an
application-level agent with knowledge-search, document-listing, and local-time
tools.

The workspace is saved to `examples/quickstart/javascript/data/workspace.json`
by default. See the [quickstart overview](../README.md) for environment-variable
overrides and supported model setup.
