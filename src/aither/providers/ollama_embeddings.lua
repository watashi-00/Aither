local HTTP = require("aither.protocols.http")
local JSON = require("aither.codecs.json")

local OllamaEmbeddings = {}
OllamaEmbeddings.__index = OllamaEmbeddings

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

---@class OllamaEmbeddingProviderOptions
---@field model string
---@field mode "local"|"cloud"?
---@field base_url string?
---@field api_key string?
---@field transport AitherTransport?
---@field max_response_bytes integer?

---@param options OllamaEmbeddingProviderOptions
---@return AitherEmbeddingProvider
function OllamaEmbeddings.new(options)
    if type(options) ~= "table" then
        error("Ollama embedding provider options must be a table", 2)
    end

    if type(options.model) ~= "string" or options.model:match("^%s*$") then
        error("Ollama embedding provider requires a non-empty model", 2)
    end

    local mode = options.mode or "local"
    if not DEFAULT_BASE_URLS[mode] then
        error("Ollama mode must be 'local' or 'cloud'", 2)
    end

    local api_key = options.api_key
    if api_key ~= nil and (type(api_key) ~= "string" or api_key:match("^%s*$")) then
        error("Ollama api_key must be a non-empty string when provided", 2)
    end
    if mode == "cloud" and not api_key then
        error("Ollama Cloud requires an api_key", 2)
    end

    local base_url = options.base_url or DEFAULT_BASE_URLS[mode]
    if type(base_url) ~= "string" or not base_url:match("^https?://[^%s]+$") then
        error("Ollama base_url must be an HTTP or HTTPS URL", 2)
    end
    if mode == "cloud" and not base_url:match("^https://") then
        error("Ollama Cloud base_url must use HTTPS", 2)
    end
    if api_key and base_url:match("^http://") and not is_loopback_http_url(base_url) then
        error("Ollama api_key requires HTTPS unless the base_url is loopback", 2)
    end

    local transport = options.transport
    if transport == nil then
        transport = require("aither.transport.native")
    end
    if type(transport) ~= "table" then
        error("Ollama embedding provider requires a transport module", 2)
    end

    if options.max_response_bytes ~= nil
        and (type(options.max_response_bytes) ~= "number"
            or options.max_response_bytes % 1 ~= 0
            or options.max_response_bytes <= 0) then
        error("Ollama max_response_bytes must be a positive integer", 2)
    end

    return setmetatable({
        mode = mode,
        model = options.model,
        endpoint = base_url:gsub("/+$", "") .. "/api/embed",
        api_key = api_key,
        transport = transport,
        max_response_bytes = options.max_response_bytes
    }, OllamaEmbeddings)
end

---@param input string
---@param options table
---@return AitherEmbeddingProviderResponse
function OllamaEmbeddings:embed(input, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Embedding options must be a table", 2)
    end

    local timeout_ms = 5000
    if options.timeout ~= nil then
        if type(options.timeout) ~= "number"
            or options.timeout ~= options.timeout
            or options.timeout == math.huge
            or options.timeout == -math.huge
            or options.timeout <= 0 then
            error("Embedding timeout must be a finite positive number", 2)
        end
        timeout_ms = math.ceil(options.timeout * 1000)
        if timeout_ms > 4294967295 then
            error("Embedding timeout exceeds the transport limit", 2)
        end
    end

    local headers = {
        ["Content-Type"] = "application/json"
    }
    if self.api_key then
        headers.Authorization = "Bearer " .. self.api_key
    end

    local response = HTTP.request(
        self.transport,
        self.endpoint,
        "POST",
        headers,
        JSON.encode({
            model = self.model,
            input = input
        }),
        {
            timeout_ms = timeout_ms,
            max_response_bytes = self.max_response_bytes
        }
    )

    local decoded_ok, decoded_body = pcall(JSON.decode, response.body)
    if response.status < 200 or response.status >= 300 then
        local detail
        if decoded_ok and type(decoded_body) == "table"
            and type(decoded_body.error) == "string" then
            detail = ": " .. decoded_body.error
        end
        error("Ollama API returned HTTP " .. response.status .. (detail or ""), 2)
    end
    if not decoded_ok then
        error("Ollama API returned invalid JSON: " .. tostring(decoded_body), 2)
    end

    if type(decoded_body) ~= "table"
        or type(decoded_body.embeddings) ~= "table"
        or type(decoded_body.embeddings[1]) ~= "table" then
        error("Ollama API returned no embedding vector", 2)
    end

    local model = decoded_body.model or self.model
    if type(model) ~= "string" or model:match("^%s*$") then
        error("Ollama API returned an invalid model name", 2)
    end

    return {
        vector = decoded_body.embeddings[1],
        model = model
    }
end

return OllamaEmbeddings
