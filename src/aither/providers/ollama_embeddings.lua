local Ollama = require("aither.providers.ollama.common")

local OllamaEmbeddings = {}
OllamaEmbeddings.__index = OllamaEmbeddings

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
    local config = Ollama.configure(options, "Ollama embedding provider")
    return setmetatable(config, OllamaEmbeddings)
end

---@param input string
---@param options table?
---@return AitherEmbeddingProviderResponse
function OllamaEmbeddings:embed(input, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Embedding options must be a table", 2)
    end

    local response = Ollama.post_json(
        self,
        "/api/embed",
        {
            model = self.model,
            input = input
        },
        options,
        "Ollama embedding provider"
    )

    if type(response.embeddings) ~= "table"
        or type(response.embeddings[1]) ~= "table" then
        error("Ollama API returned no embedding vector", 2)
    end

    local model = response.model or self.model
    if type(model) ~= "string" or model:match("^%s*$") then
        error("Ollama API returned an invalid model name", 2)
    end

    return {
        vector = response.embeddings[1],
        model = model
    }
end

return OllamaEmbeddings
