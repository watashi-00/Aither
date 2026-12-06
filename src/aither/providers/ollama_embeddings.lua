local Ollama = require("aither.providers.ollama.common")

local OllamaEmbeddings = {}
OllamaEmbeddings.__index = OllamaEmbeddings

local function response_model(response, configured_model)
    local model = response.model or configured_model
    if type(model) ~= "string" or model:match("^%s*$") then
        error("Ollama API returned an invalid model name", 3)
    end
    return model
end

---@class OllamaEmbeddingProviderOptions
---@field model string
---@field mode "local"|"cloud"?
---@field base_url string?
---@field api_key string?
---@field transport AitherTransport?
---@field max_response_bytes integer?

---@param options OllamaEmbeddingProviderOptions
---@return AitherEmbeddingModel
function OllamaEmbeddings.new(options)
    local config = Ollama.configure(options, "Ollama embedding provider")
    return setmetatable(config, OllamaEmbeddings)
end

---@param input string
---@param options? table
---@return AitherEmbeddingModelResponse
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

    return {
        vector = response.embeddings[1],
        model = response_model(response, self.model)
    }
end

---@param inputs string[]
---@param options? table
---@return AitherEmbeddingModelResponse[]
function OllamaEmbeddings:embed_many(inputs, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Embedding options must be a table", 2)
    end

    local response = Ollama.post_json(
        self,
        "/api/embed",
        {
            model = self.model,
            input = inputs
        },
        options,
        "Ollama embedding provider"
    )

    if type(response.embeddings) ~= "table" then
        error("Ollama API returned no embedding vectors", 2)
    end

    local model = response_model(response, self.model)
    local embeddings = {}
    for index, vector in ipairs(response.embeddings) do
        embeddings[index] = {
            vector = vector,
            model = model
        }
    end
    return embeddings
end

return OllamaEmbeddings
