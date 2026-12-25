-- Chat Completions and Embeddings compatible endpoints (issue #107).
-- Distinct from the OpenAI Responses adapter: hosts point base_url at
-- any server speaking those APIs. api_key is optional; when present
-- it is sent as a bearer token and provider_http enforces HTTPS
-- outside loopback.
return require("aither.providers.commons.provider_http").client({
    default_base_url = "https://api.openai.com/v1",
    api_key_header = "Authorization",
    api_key_prefix = "Bearer "
})
