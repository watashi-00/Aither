local Embeddings = {}

---@param config AitherConfig
---@param input string
---@return AitherEmbeddingResponse
function Embeddings.generate(config, input)
    if type(input) ~= "string" or input:match("^%s*$") then
        error("Embedding input must be a non-empty string", 2)
    end

    local provider = config.embedding_provider
    if not provider then
        error("No embedding provider is configured", 2)
    end

    local response = provider:embed(input, {
        timeout = config.timeout
    })

    if type(response) ~= "table" or type(response.vector) ~= "table" then
        error("Embedding provider must return a response with a vector", 2)
    end

    local dimensions = #response.vector
    if dimensions == 0 then
        error("Embedding provider returned an empty vector", 2)
    end

    local entries = 0
    for index in pairs(response.vector) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1
            or index > dimensions then
            error("Embedding provider returned an invalid vector shape", 2)
        end
        entries = entries + 1
    end

    if entries ~= dimensions then
        error("Embedding provider returned an invalid vector shape", 2)
    end

    for index = 1, dimensions do
        local value = response.vector[index]
        if type(value) ~= "number"
            or value ~= value
            or value == math.huge
            or value == -math.huge then
            error("Embedding provider returned an invalid vector value at index " .. index, 2)
        end
    end

    if type(response.model) ~= "string" or response.model:match("^%s*$") then
        error("Embedding provider must return a non-empty model name", 2)
    end

    return {
        vector = response.vector,
        model = response.model,
        dimensions = dimensions
    }
end

return Embeddings
