local HTTP = require("aither.protocols.http")
local JSON = require("aither.codecs.json")

local Ollama = {}

local DEFAULT_BASE_URLS = {
    ["local"] = "http://127.0.0.1:11434",
    cloud = "https://ollama.com"
}

local function is_loopback_http_url(url)
    local authority = url:match("^http://([^/%?#]+)")
    if not authority or authority:find("@", 1, true) then
        return false
    end

    local host
    if authority:sub(1, 1) == "[" then
        host = authority:match("^%[([^%]]+)%]")
    else
        host = authority:match("^([^:]+)")
    end

    return host == "localhost" or host == "127.0.0.1" or host == "::1"
end

---@param options table
---@param provider_name string
---@return table
function Ollama.configure(options, provider_name)
    if type(options) ~= "table" then
        error(provider_name .. " options must be a table", 3)
    end
    if type(options.model) ~= "string" or options.model:match("^%s*$") then
        error(provider_name .. " requires a non-empty model", 3)
    end

    local mode = options.mode or "local"
    if not DEFAULT_BASE_URLS[mode] then
        error("Ollama mode must be 'local' or 'cloud'", 3)
    end

    local api_key = options.api_key
    if api_key ~= nil and (type(api_key) ~= "string" or api_key:match("^%s*$")) then
        error("Ollama api_key must be a non-empty string when provided", 3)
    end
    if mode == "cloud" and not api_key then
        error("Ollama Cloud requires an api_key", 3)
    end

    local base_url = options.base_url or DEFAULT_BASE_URLS[mode]
    if type(base_url) ~= "string" or not base_url:match("^https?://[^%s]+$") then
        error("Ollama base_url must be an HTTP or HTTPS URL", 3)
    end
    if mode == "cloud" and not base_url:match("^https://") then
        error("Ollama Cloud base_url must use HTTPS", 3)
    end
    if api_key and base_url:match("^http://") and not is_loopback_http_url(base_url) then
        error("Ollama api_key requires HTTPS unless the base_url is loopback", 3)
    end

    local transport = options.transport
    if transport == nil then
        transport = require("aither.transport.native")
    end
    if type(transport) ~= "table" then
        error(provider_name .. " requires a transport module", 3)
    end

    if options.max_response_bytes ~= nil
        and (type(options.max_response_bytes) ~= "number"
            or options.max_response_bytes % 1 ~= 0
            or options.max_response_bytes <= 0) then
        error("Ollama max_response_bytes must be a positive integer", 3)
    end

    return {
        mode = mode,
        model = options.model,
        base_url = base_url:gsub("/+$", ""),
        api_key = api_key,
        transport = transport,
        max_response_bytes = options.max_response_bytes
    }
end

local function timeout_to_milliseconds(timeout, provider_name)
    if timeout == nil then
        return 5000
    end
    if type(timeout) ~= "number"
        or timeout ~= timeout
        or timeout == math.huge
        or timeout == -math.huge
        or timeout <= 0 then
        error(provider_name .. " timeout must be a finite positive number", 3)
    end

    local timeout_ms = math.ceil(timeout * 1000)
    if timeout_ms > 4294967295 then
        error(provider_name .. " timeout exceeds the transport limit", 3)
    end
    return timeout_ms
end

---@param config table
---@param path string
---@param payload table
---@param options table
---@param provider_name string
---@return table
function Ollama.post_json(config, path, payload, options, provider_name)
    options = options or {}
    if type(options) ~= "table" then
        error(provider_name .. " request options must be a table", 3)
    end

    local headers = {
        ["Content-Type"] = "application/json"
    }
    if config.api_key then
        headers.Authorization = "Bearer " .. config.api_key
    end

    local response = HTTP.request(
        config.transport,
        config.base_url .. path,
        "POST",
        headers,
        JSON.encode(payload),
        {
            timeout_ms = timeout_to_milliseconds(options.timeout, provider_name),
            total_timeout_ms = timeout_to_milliseconds(
                options.total_timeout or options.timeout,
                provider_name
            ),
            max_response_bytes = config.max_response_bytes
        }
    )

    return Ollama.decode_json_response(
        response.status,
        response.body,
        provider_name
    )
end

function Ollama.decode_json_response(status, body, provider_name)
    local decoded_ok, decoded_body = pcall(JSON.decode, body)
    if status < 200 or status >= 300 then
        local detail
        if decoded_ok and type(decoded_body) == "table"
            and type(decoded_body.error) == "string" then
            detail = ": " .. decoded_body.error
        end
        error("Ollama API returned HTTP " .. status .. (detail or ""), 3)
    end
    if not decoded_ok then
        error("Ollama API returned invalid JSON: " .. tostring(decoded_body), 3)
    end
    if type(decoded_body) ~= "table" then
        error("Ollama API returned an invalid JSON object", 3)
    end

    return decoded_body
end

---@param config table
---@param path string
---@param payload table
---@param options table
---@param provider_name string
---@return table
function Ollama.post_json_async(config, path, payload, options, provider_name)
    options = options or {}
    if type(options) ~= "table" then
        error(provider_name .. " request options must be a table", 3)
    end
    if type(options._aither_transport) ~= "table" then
        error(provider_name .. " asynchronous request requires a worker transport", 3)
    end

    local response = Ollama.post_json_stream(
        config,
        path,
        payload,
        options,
        provider_name
    )
    local body_ok, body = pcall(function()
        return response:read_all()
    end)
    local close_ok, close_error = pcall(function()
        response:close()
    end)
    if not body_ok then
        if not close_ok then
            error(
                tostring(body) .. "; failed to close HTTP response: " .. tostring(close_error),
                3
            )
        end
        error(body, 3)
    end
    if not close_ok then
        error(close_error, 3)
    end

    return Ollama.decode_json_response(response.status, body, provider_name)
end

function Ollama.get_json_async(config, path, options, provider_name)
    options = options or {}
    if type(options) ~= "table" then
        error(provider_name .. " request options must be a table", 3)
    end
    if type(options._aither_transport) ~= "table" then
        error(provider_name .. " asynchronous request requires a worker transport", 3)
    end

    local headers = {}
    if config.api_key then
        headers.Authorization = "Bearer " .. config.api_key
    end

    local response = HTTP.request(
        options._aither_transport,
        config.base_url .. path,
        "GET",
        headers,
        "",
        {
            timeout_ms = timeout_to_milliseconds(options.timeout, provider_name),
            total_timeout_ms = timeout_to_milliseconds(
                options.total_timeout or options.timeout,
                provider_name
            ),
            max_response_bytes = math.min(config.max_response_bytes or 65536, 65536)
        }
    )
    return Ollama.decode_json_response(response.status, response.body, provider_name)
end

---@param config table
---@param path string
---@param payload table
---@param options table
---@param provider_name string
---@return table
function Ollama.post_json_stream(config, path, payload, options, provider_name)
    options = options or {}
    if type(options) ~= "table" then
        error(provider_name .. " request options must be a table", 3)
    end

    local headers = {
        ["Content-Type"] = "application/json"
    }
    if config.api_key then
        headers.Authorization = "Bearer " .. config.api_key
    end

    local response = HTTP.open_stream(
        options._aither_transport or config.transport,
        config.base_url .. path,
        "POST",
        headers,
        JSON.encode(payload),
        {
            timeout_ms = timeout_to_milliseconds(options.timeout, provider_name),
            total_timeout_ms = timeout_to_milliseconds(
                options.total_timeout or options.timeout,
                provider_name
            ),
            cancel_token = options._aither_cancel_token,
            max_response_bytes = config.max_response_bytes
        }
    )
    if response.status >= 200 and response.status < 300 then
        return response
    end

    local body_ok, body = pcall(function()
        return response:read_all()
    end)
    local close_ok, close_error = pcall(function()
        response:close()
    end)
    if not body_ok then
        if not close_ok then
            error(
                tostring(body) .. "; failed to close HTTP response: " .. tostring(close_error),
                3
            )
        end
        error(body, 3)
    end
    if not close_ok then
        error(close_error, 3)
    end

    local decoded_ok, decoded_body = pcall(JSON.decode, body)
    local detail
    if decoded_ok and type(decoded_body) == "table"
        and type(decoded_body.error) == "string" then
        detail = ": " .. decoded_body.error
    end
    error("Ollama API returned HTTP " .. response.status .. (detail or ""), 3)
end

return Ollama
