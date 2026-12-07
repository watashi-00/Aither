local OpenAI = require("aither.providers.openai.common")

local OpenAIEmbeddings = {}
OpenAIEmbeddings.__index = OpenAIEmbeddings

local function validate_inputs(inputs, allow_string)
    if allow_string and type(inputs) == "string"
        and not inputs:match("^%s*$") then
        return { inputs }, true
    end
    if type(inputs) ~= "table" then
        error("OpenAI embedding inputs must be a string or an array of strings", 3)
    end

    local count = 0
    local maximum_index = 0
    for index in pairs(inputs) do
        if type(index) ~= "number" or index % 1 ~= 0 or index < 1 then
            error("OpenAI embedding inputs must be a dense array", 3)
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end
    if count == 0 or count ~= maximum_index then
        error("OpenAI embedding inputs must be a non-empty dense array", 3)
    end
    if count > 2048 then
        error("OpenAI embeddings requests support at most 2048 inputs", 3)
    end
    for index = 1, count do
        if type(inputs[index]) ~= "string"
            or inputs[index]:match("^%s*$") then
            error("OpenAI embedding input at index " .. index
                .. " must be a non-empty string", 3)
        end
    end
    return inputs, false
end

local function build_payload(self, inputs)
    local payload = {
        model = self.model,
        input = inputs,
        encoding_format = "float"
    }
    if self.dimensions ~= nil then
        payload.dimensions = self.dimensions
    end
    return payload
end

local function normalize_response(response, expected_count)
    if type(response.data) ~= "table" or type(response.model) ~= "string" then
        error("OpenAI API returned an invalid embeddings response", 2)
    end

    local vectors = {}
    local count = 0
    for _, item in ipairs(response.data) do
        if type(item) ~= "table"
            or type(item.index) ~= "number"
            or item.index % 1 ~= 0
            or item.index < 0
            or type(item.embedding) ~= "table" then
            error("OpenAI API returned an invalid embedding item", 2)
        end
        local index = item.index + 1
        if vectors[index] ~= nil then
            error("OpenAI API returned duplicate embedding indexes", 2)
        end
        vectors[index] = item.embedding
        count = count + 1
    end
    if count ~= expected_count then
        error("OpenAI API returned a different number of embeddings than requested", 2)
    end
    for index = 1, expected_count do
        if type(vectors[index]) ~= "table" then
            error("OpenAI API returned incomplete embedding indexes", 2)
        end
    end

    local results = {}
    for index = 1, expected_count do
        results[index] = {
            vector = vectors[index],
            model = response.model
        }
    end
    return results
end

function OpenAIEmbeddings.new(options)
    local config = OpenAI.configure(options, "OpenAI embeddings provider")
    if options.dimensions ~= nil
        and (type(options.dimensions) ~= "number"
            or options.dimensions % 1 ~= 0
            or options.dimensions < 1) then
        error("OpenAI embeddings dimensions must be a positive integer", 2)
    end
    config.dimensions = options.dimensions
    config.supports_worker_transport = true
    return setmetatable(config, OpenAIEmbeddings)
end

function OpenAIEmbeddings:embed(input, options)
    local inputs = validate_inputs(input, true)
    local response = OpenAI.request_json(
        self,
        "POST",
        "/embeddings",
        build_payload(self, inputs),
        options,
        "OpenAI embeddings provider"
    )
    local results = normalize_response(response, 1)
    return results[1]
end

function OpenAIEmbeddings:embed_many(inputs, options)
    inputs = validate_inputs(inputs, false)
    local response = OpenAI.request_json(
        self,
        "POST",
        "/embeddings",
        build_payload(self, inputs),
        options,
        "OpenAI embeddings provider"
    )
    return normalize_response(response, #inputs)
end

function OpenAIEmbeddings:embed_async(input, options)
    local inputs = validate_inputs(input, true)
    local response = OpenAI.request_json_async(
        self,
        "POST",
        "/embeddings",
        build_payload(self, inputs),
        options,
        "OpenAI embeddings provider"
    )
    local results = normalize_response(response, 1)
    return results[1]
end

function OpenAIEmbeddings:embed_many_async(inputs, options)
    inputs = validate_inputs(inputs, false)
    local response = OpenAI.request_json_async(
        self,
        "POST",
        "/embeddings",
        build_payload(self, inputs),
        options,
        "OpenAI embeddings provider"
    )
    return normalize_response(response, #inputs)
end

function OpenAIEmbeddings:ready_async(options)
    options = options or {}
    if type(options) ~= "table" then
        error("Embedding readiness options must be a table", 2)
    end
    return OpenAI.model_ready(
        self,
        self.model,
        "/models/" .. OpenAI.url_component(self.model),
        options,
        "OpenAI embeddings readiness check"
    )
end

return OpenAIEmbeddings
