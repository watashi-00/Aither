return require("aither.providers.commons.provider_http").client({
    default_base_url = "https://api.anthropic.com",
    api_key_header = "x-api-key",
    api_key_prefix = "",
    headers = {
        ["anthropic-version"] = "2026-10-21"
    }
})
