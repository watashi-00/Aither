# Aither Runtime

Embeddable AI agent runtime for Java and TypeScript. Aither embeds chat,
streaming, embeddings, retrieval, host tools, and provider resilience in
host applications through one shared Runtime: typed Java and TypeScript
SDKs, a Lua core, and a native layer, connecting to local or cloud model
providers.

This image runs the Aither standalone service. It ships no model weights
and runs no inference; it connects to providers such as a local Ollama or
a cloud API. Most users embed the SDK instead:

```sh
npm install @aither-runtime/sdk-js
```

```xml
<dependency>
  <groupId>io.github.watashi-00</groupId>
  <artifactId>aither-sdk</artifactId>
</dependency>
```

## Run the service

Use the Compose file from the repository, which publishes the port on
`127.0.0.1` only, runs read-only as a non-root user, and mounts the
bearer token as a Docker secret:

```sh
docker pull watashi00/aither
AITHER_EMBEDDING_MODEL=nomic-embed-text:latest \
AITHER_CHAT_MODEL=llama3.2:latest \
AITHER_SERVICE_SECRET_FILE=/path/to/token-file \
docker compose -f deploy/docker/compose.yaml up -d
```

A bearer token of at least 32 bytes is required unless
`AITHER_SERVICE_ALLOW_NO_AUTH=1` is explicitly set; generate one with
`openssl rand -hex 32`. `/healthz` and `/readyz` stay public for health checks;
other routes require `Authorization: Bearer <token>`. The service speaks
plain HTTP and is not intended for direct remote exposure; put it behind
a reverse proxy for anything beyond loopback.

Tags follow the release version: full version, minor, major, and `latest`.

## Links

- Project site: https://aither-site.pages.dev
- Source and issues: https://github.com/watashi-00/Aither
- Service mode guide: https://aither-site.pages.dev/docs/service
- npm: https://www.npmjs.com/package/@aither-runtime/sdk-js

Apache-2.0.
