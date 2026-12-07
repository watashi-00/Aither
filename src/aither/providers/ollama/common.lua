local ProviderHTTP = require("aither.providers.commons.provider_http")

local Ollama = {}

local DEFAULT_BASE_URLS = {
    ["local"] = "http://127.0.0.1:11434",
    cloud = "https://ollama.com"
}

function Ollama.configure(options, provider_name)
    if type(options) ~= "table" then
        error(provider_name .. " options must be a table", 3)
    end

    local mode = options.mode
    if mode == nil then
        mode = type(options.base_url) == "string"
            and options.base_url:match("^https://")
            and "cloud"
            or "local"
    end
    if not DEFAULT_BASE_URLS[mode] then
        error("Ollama mode must be 'local' or 'cloud'", 3)
    end
    if mode == "cloud"
        and type(options.base_url) == "string"
        and not options.base_url:match("^https://") then
        error("Ollama Cloud base_url must use HTTPS", 3)
    end
    if mode == "cloud" and not options.api_key then
        error("Ollama Cloud requires an api_key", 3)
    end

    local config = ProviderHTTP.configure(options, provider_name, {
        default_base_url = DEFAULT_BASE_URLS[mode],
        api_key_header = "Authorization",
        api_key_prefix = "Bearer ",
        require_https = false
    })
    if mode == "cloud" and not config.base_url:match("^https://") then
        error("Ollama Cloud base_url must use HTTPS", 3)
    end
    config.mode = mode
    return config
end

function Ollama.post_json(config, path, payload, options, provider_name)
    return ProviderHTTP.request_json(
        config,
        "POST",
        path,
        payload,
        options,
        provider_name
    )
end

function Ollama.decode_json_response(status, body, provider_name)
    return ProviderHTTP.decode_json_response(status, body, provider_name)
end

function Ollama.post_json_async(config, path, payload, options, provider_name)
    return ProviderHTTP.request_json_async(
        config,
        "POST",
        path,
        payload,
        options,
        provider_name
    )
end

function Ollama.get_json_async(config, path, options, provider_name)
    options = options or {}
    if type(options) ~= "table" then
        error(provider_name .. " request options must be a table", 3)
    end
    if type(options._aither_transport) ~= "table" then
        error(provider_name .. " asynchronous request requires a worker transport", 3)
    end

    return ProviderHTTP.request_json_async(
        config,
        "GET",
        path,
        nil,
        options,
        provider_name,
        math.min(config.max_response_bytes or 65536, 65536)
    )
end

function Ollama.post_json_stream(config, path, payload, options, provider_name)
    options = options or {}
    if type(options) ~= "table" then
        error(provider_name .. " request options must be a table", 3)
    end

    return ProviderHTTP.open_stream(
        config,
        path,
        payload,
        options,
        provider_name
    )
end

return Ollama
