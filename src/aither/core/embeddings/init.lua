local Embeddings = {}

local function validate_input(input, index)
    if type(input) ~= "string" or input:match("^%s*$") then
        local position = index and (" at index " .. index) or ""
        error("Embedding input" .. position .. " must be a non-empty string", 3)
    end
end

local function normalize_response(response)
    if type(response) ~= "table" or type(response.vector) ~= "table" then
        error("Embedding provider must return a response with a vector", 3)
    end

    local dimensions = #response.vector
    if dimensions == 0 then
        error("Embedding provider returned an empty vector", 3)
    end

    local entries = 0
    for index in pairs(response.vector) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1
            or index > dimensions then
            error("Embedding provider returned an invalid vector shape", 3)
        end
        entries = entries + 1
    end

    if entries ~= dimensions then
        error("Embedding provider returned an invalid vector shape", 3)
    end

    for index = 1, dimensions do
        local value = response.vector[index]
        if type(value) ~= "number"
            or value ~= value
            or value == math.huge
            or value == -math.huge then
            error("Embedding provider returned an invalid vector value at index " .. index, 3)
        end
    end

    if type(response.model) ~= "string" or response.model:match("^%s*$") then
        error("Embedding provider must return a non-empty model name", 3)
    end

    return {
        vector = response.vector,
        model = response.model,
        dimensions = dimensions
    }
end

local function validate_inputs(inputs)
    if type(inputs) ~= "table" then
        error("Embedding inputs must be an array", 3)
    end

    local count = 0
    local maximum_index = 0
    for index in pairs(inputs) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1 then
            error("Embedding inputs must be a dense array", 3)
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end

    if count ~= maximum_index then
        error("Embedding inputs must be a dense array", 3)
    end

    for index = 1, count do
        validate_input(inputs[index], index)
    end

    return count
end

local function validate_batch_responses(responses, expected_count)
    if type(responses) ~= "table" then
        error("Embedding provider must return one response per input", 3)
    end

    local count = 0
    local maximum_index = 0
    for index in pairs(responses) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1 then
            error("Embedding provider returned an invalid batch shape", 3)
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end

    if count ~= expected_count or maximum_index ~= expected_count then
        error("Embedding provider must return one response per input", 3)
    end
end

---@param config AitherConfig
---@param input string
---@return AitherEmbeddingResponse
function Embeddings.generate(config, input)
    validate_input(input)

    local provider = config.embedding_provider
    if not provider then
        error("No embedding provider is configured", 2)
    end
    if type(provider.embed) ~= "function" then
        error("Embedding provider does not support synchronous embeddings", 2)
    end

    return normalize_response(provider:embed(input, {
        timeout = config.timeout,
        total_timeout = config.total_timeout
    }))
end

---@param config AitherConfig
---@param inputs string[]
---@return AitherEmbeddingResponse[]
function Embeddings.generate_many(config, inputs)
    local count = validate_inputs(inputs)
    if count == 0 then
        return {}
    end

    local provider = config.embedding_provider
    if not provider then
        error("No embedding provider is configured", 2)
    end

    if provider.embed_many ~= nil then
        if type(provider.embed_many) ~= "function" then
            error("embedding_provider.embed_many must be a function when provided", 2)
        end

        local responses = provider:embed_many(inputs, {
            timeout = config.timeout,
            total_timeout = config.total_timeout
        })
        validate_batch_responses(responses, count)

        local embeddings = {}
        for index = 1, count do
            embeddings[index] = normalize_response(responses[index])
        end
        return embeddings
    end

    local embeddings = {}
    for index = 1, count do
        embeddings[index] = Embeddings.generate(config, inputs[index])
    end
    return embeddings
end

---@param config AitherConfig
---@param input string
---@param transport AitherTransport
---@return AitherEmbeddingResponse
function Embeddings.generate_async(config, input, transport)
    validate_input(input)

    local provider = config.embedding_provider
    if not provider then
        error("No embedding provider is configured", 2)
    end
    if provider.supports_worker_transport ~= true
        or type(provider.embed_async) ~= "function" then
        error("Embedding provider does not support asynchronous service operations", 2)
    end
    if type(transport) ~= "table" then
        error("Asynchronous embedding requires a transport", 2)
    end

    return normalize_response(provider:embed_async(input, {
        timeout = config.timeout,
        total_timeout = config.total_timeout,
        _aither_transport = transport
    }))
end

---@param config AitherConfig
---@param inputs string[]
---@param transport AitherTransport
---@return AitherEmbeddingResponse[]
function Embeddings.generate_many_async(config, inputs, transport)
    local count = validate_inputs(inputs)
    if count == 0 then
        return {}
    end

    local provider = config.embedding_provider
    if not provider then
        error("No embedding provider is configured", 2)
    end
    if provider.supports_worker_transport ~= true
        or type(provider.embed_async) ~= "function" then
        error("Embedding provider does not support asynchronous service operations", 2)
    end
    if type(transport) ~= "table" then
        error("Asynchronous embedding requires a transport", 2)
    end

    if provider.embed_many_async ~= nil then
        if type(provider.embed_many_async) ~= "function" then
            error("embedding_provider.embed_many_async must be a function when provided", 2)
        end
        local responses = provider:embed_many_async(inputs, {
            timeout = config.timeout,
            total_timeout = config.total_timeout,
            _aither_transport = transport
        })
        validate_batch_responses(responses, count)

        local embeddings = {}
        for index = 1, count do
            embeddings[index] = normalize_response(responses[index])
        end
        return embeddings
    end

    local embeddings = {}
    for index = 1, count do
        embeddings[index] = Embeddings.generate_async(config, inputs[index], transport)
    end
    return embeddings
end

return Embeddings
