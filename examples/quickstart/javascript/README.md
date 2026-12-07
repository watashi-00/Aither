# JavaScript quickstart

Run the complete Aither workspace application with the published npm package
`@aither-runtime/sdk-js@0.3.0` and the shared React interface.

## Requirements

- Node.js 22 or newer.
- Windows or Linux on x86_64.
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
