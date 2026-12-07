local Ollama = require("aither.providers.ollama.common")
local ProviderError = require("aither.providers.commons.provider_error")
local Validation = require("aither.utils.validation")

local OllamaEmbeddings = {}
OllamaEmbeddings.__index = OllamaEmbeddings

local function response_model(response, configured_model)
    local model = response.model or configured_model
    if not Validation.is_non_empty_string(model) then
        error("Ollama API returned an invalid model name", 3)
    end
    return model
end

local function validate_provider_response(response)
    if type(response) == "table" and type(response.error) == "string" then
        error(ProviderError.new(
            "Ollama",
            "Ollama API returned an error: " .. response.error
        ), 3)
    end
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
    config.supports_worker_transport = true
    return setmetatable(config, OllamaEmbeddings)
end

local function single_embedding(response, configured_model)
    validate_provider_response(response)
    if type(response.embeddings) ~= "table"
        or type(response.embeddings[1]) ~= "table" then
        error("Ollama API returned no embedding vector", 3)
    end
    return {
        vector = response.embeddings[1],
        model = response_model(response, configured_model)
    }
end

local function batch_embeddings(response, configured_model)
    validate_provider_response(response)
    if type(response.embeddings) ~= "table" then
        error("Ollama API returned no embedding vectors", 3)
    end

    local model = response_model(response, configured_model)
    local embeddings = {}
    for index, vector in ipairs(response.embeddings) do
        embeddings[index] = {
            vector = vector,
            model = model
        }
    end
    return embeddings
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

    return single_embedding(response, self.model)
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

    return batch_embeddings(response, self.model)
end

---@param input string
---@param options? table
---@return AitherEmbeddingModelResponse
function OllamaEmbeddings:embed_async(input, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Embedding options must be a table", 2)
    end

    local response = Ollama.post_json_async(
        self,
        "/api/embed",
        {
            model = self.model,
            input = input
        },
        options,
        "Ollama embedding provider"
    )
    return single_embedding(response, self.model)
end

---@param inputs string[]
---@param options? table
---@return AitherEmbeddingModelResponse[]
function OllamaEmbeddings:embed_many_async(inputs, options)
    options = options or {}
    if type(options) ~= "table" then
        error("Embedding options must be a table", 2)
    end

    local response = Ollama.post_json_async(
        self,
        "/api/embed",
        {
            model = self.model,
            input = inputs
        },
        options,
        "Ollama embedding provider"
    )
    return batch_embeddings(response, self.model)
end

---@param options table
---@return boolean
function OllamaEmbeddings:ready_async(options)
    options = options or {}
    if type(options) ~= "table" then
        error("Embedding readiness options must be a table", 2)
    end
    Ollama.post_json_async(
        self,
        "/api/show",
        { model = self.model },
        options,
        "Ollama embedding readiness check"
    )
    return true
end

return OllamaEmbeddings
