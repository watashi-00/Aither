# Anthropic provider adapter

- Status: Implemented
- Scope: Anthropic Messages chat
- API version: `2026-10-21`

## API choices

- Use `POST /v1/messages` with `https://api.anthropic.com` as the default API
  root. Send `x-api-key` and the required `anthropic-version` header.
- Require a configured model and `max_tokens`; default `max_tokens` to `1024`
  and permit a per-request override.
- Map Aither's system prompts to the top-level `system` field. Map user and
  assistant text to Messages entries; map Runtime tool calls and results to
  `tool_use` and `tool_result` content blocks.
- Support client-defined Runtime tools and JSON Schema output through
  `output_config.format`. Structured output is model-dependent; unsupported
  models must surface the API error. Do not expose Anthropic server tools or
  multimodal content in this initial adapter.
- The selected API version removed `temperature`, `top_p`, and `top_k`; the
  adapter must not accept or silently discard those generation options.
- Readiness accepts model aliases through `GET /v1/models/{model_id}` and
  verifies that the resolved response contains a model ID; aliases need not
  equal the canonical ID returned by the API.

## Streaming and shared behavior

- Parse the provider's named SSE events with the common SSE parser.
- Accumulate content blocks across `content_block_start`, `content_block_delta`,
  and `content_block_stop`; emit text deltas and normalize the final message at
  `message_stop`.
- Reuse `aither.providers.commons.provider_http` for provider-neutral
  configuration, authentication-header assembly, deadlines, cancellation, HTTP
  errors, JSON, and response closing.
- Reuse a provider-neutral chat-stream lifecycle wrapper for close/error
  handling. Keep request mapping, content-block accumulation, stop-reason
  mapping, and usage normalization specific to Anthropic.

## References

- [Messages API](https://platform.claude.com/docs/en/api/messages)
- [API versioning](https://platform.claude.com/docs/en/api/versioning)
- [Streaming events](https://platform.claude.com/docs/en/build-with-claude/streaming)
- [Tool use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/overview)
- [Structured outputs](https://platform.claude.com/docs/en/build-with-claude/structured-outputs)
