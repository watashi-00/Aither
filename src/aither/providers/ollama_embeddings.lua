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
---@field http_client AitherHttpClient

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

    local http_client = options.http_client
    if type(http_client) ~= "table" or type(http_client.post_json) ~= "function" then
        error("Ollama embedding provider requires an HTTP client with post_json", 2)
    end

    return setmetatable({
        mode = mode,
        model = options.model,
        endpoint = base_url:gsub("/+$", "") .. "/api/embed",
        api_key = api_key,
        http_client = http_client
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

    local request_options = {
        timeout = options.timeout
    }
    if self.api_key then
        request_options.headers = {
            Authorization = "Bearer " .. self.api_key
        }
    end

    local response, transport_error = self.http_client:post_json(
        self.endpoint,
        {
            model = self.model,
            input = input
        },
        request_options
    )

    if response == nil then
        error("Ollama transport request failed: " .. tostring(transport_error), 2)
    end

    if type(response) ~= "table" or type(response.status) ~= "number" then
        error("Ollama HTTP client returned an invalid response", 2)
    end

    if response.status < 200 or response.status >= 300 then
        local detail
        if type(response.body) == "table" and type(response.body.error) == "string" then
            detail = ": " .. response.body.error
        end
        error("Ollama API returned HTTP " .. response.status .. (detail or ""), 2)
    end

    if type(response.body) ~= "table"
        or type(response.body.embeddings) ~= "table"
        or type(response.body.embeddings[1]) ~= "table" then
        error("Ollama API returned no embedding vector", 2)
    end

    local model = response.body.model or self.model
    if type(model) ~= "string" or model:match("^%s*$") then
        error("Ollama API returned an invalid model name", 2)
    end

    return {
        vector = response.body.embeddings[1],
        model = model
    }
end

---@class AitherHttpClient
---@field post_json fun(self: AitherHttpClient, url: string, body: table, options: table): AitherHttpResponse, string?

---@class AitherHttpResponse
---@field status number
---@field body table

return OllamaEmbeddings
