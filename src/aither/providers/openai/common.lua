return require("aither.providers.commons.provider_http").client({
    default_base_url = "https://api.openai.com/v1",
    api_key_header = "Authorization",
    api_key_prefix = "Bearer "
})
