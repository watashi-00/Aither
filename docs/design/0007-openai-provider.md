# OpenAI provider adapter

- Status: Implemented
- Scope: OpenAI chat and embeddings providers

## API choices

- Chat uses `POST /v1/responses`, including its typed server-sent events for
  streaming, function calls, and JSON Schema output.
- Embeddings use `POST /v1/embeddings` with `encoding_format: "float"`.
- Readiness uses `GET /v1/models/{model}`. A successful response must identify
  the configured model.
- The default API root is `https://api.openai.com/v1`. Custom API roots may use
  HTTP only on loopback; a configured API key is never sent over remote HTTP.

## Normalization

- Runtime text messages map to Responses input messages. Prior function calls
  and tool results map to `function_call` and `function_call_output` items.
- OpenAI function tools and JSON Schema output are translated to the Responses
  API shape. Structured output is requested with non-strict schema mode; the
  Runtime remains responsible for schema validation and repair.
- Responses text, function calls, model, status, and token usage map back to
  the normalized chat response. Embedding results are reordered by their
  response indexes before returning to the Runtime.
- Only text chat content is supported initially. Multimodal inputs, built-in
  OpenAI tools, and provider-specific Responses features outside the documented
  generation option allowlist are not silently forwarded.

## Shared implementation

The adapters share base URL and transport configuration, TLS rules, HTTP
timeouts, cancellation, JSON errors, readiness requests, and response closing
through `aither.providers.commons.provider_http`. SSE framing is shared through
the protocol parser. The wire mappings remain in the capability-specific
adapters.

Anthropic can reuse those transport and SSE primitives, but its Messages API is
not a drop-in version of Responses: it requires `max_tokens`, separates the
system prompt, represents tool calls/results as content blocks, and streams
through a message/content-block event lifecycle. Those differences belong in
the Anthropic adapter rather than a universal chat-provider base class.

## References

- [OpenAI Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create)
- [OpenAI Embeddings API](https://developers.openai.com/api/reference/resources/embeddings/methods/create)
- [Anthropic Messages API](https://platform.claude.com/docs/en/api/messages)
- [Anthropic streaming events](https://platform.claude.com/docs/en/build-with-claude/streaming)
- [Anthropic tool use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/overview)
