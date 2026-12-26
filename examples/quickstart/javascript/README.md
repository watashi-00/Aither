# JavaScript quickstart

Run the complete Aither workspace application with the npm package
`@aither-runtime/sdk-js` and the shared React interface.

The `package.json` pins the published release, so `npm ci` resolves
as cloned; the latest published release on npm is `0.8.0`. This source tree is
prepared for `0.9.0`, which has not been published yet; after it
ships, the follow-up that moves `PUBLISHED_VERSION` to 0.9.0 and
reruns `scripts/sync-version.py` moves this pin to 0.9.0, and the
lockfile is regenerated in the same change.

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
