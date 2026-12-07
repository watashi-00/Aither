local ProviderHTTP = require("aither.providers.provider_http")

local OpenAI = {}

function OpenAI.configure(options, provider_name)
    return ProviderHTTP.configure(options, provider_name, {
        default_base_url = "https://api.openai.com/v1",
        api_key_header = "Authorization",
        api_key_prefix = "Bearer "
    })
end

function OpenAI.request_json(config, method, path, payload, options, provider_name)
    return ProviderHTTP.request_json(
        config,
        method,
        path,
        payload,
        options,
        provider_name
    )
end

function OpenAI.request_json_async(config, method, path, payload, options, provider_name)
    return ProviderHTTP.request_json_async(
        config,
        method,
        path,
        payload,
        options,
        provider_name
    )
end

function OpenAI.open_stream(config, path, payload, options, provider_name)
    return ProviderHTTP.open_stream(config, path, payload, options, provider_name)
end

function OpenAI.model_ready(config, model, path, options, provider_name)
    return ProviderHTTP.model_ready(config, model, path, options, provider_name)
end

OpenAI.url_component = ProviderHTTP.url_component

return OpenAI
