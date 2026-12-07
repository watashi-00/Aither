local OpenAI = require("aither.providers.openai.common")
local ProviderError = require("aither.providers.commons.provider_error")
local Validation = require("aither.utils.validation")

local OpenAIEmbeddings = {}
OpenAIEmbeddings.__index = OpenAIEmbeddings

local function validate_inputs(inputs, allow_string)
    if allow_string and Validation.is_non_empty_string(inputs) then
        return { inputs }, true
    end
    if type(inputs) ~= "table" then
        error("OpenAI embedding inputs must be a string or an array of strings", 3)
    end

    local is_dense, count = Validation.is_dense_array(inputs)
    if not is_dense then
        error("OpenAI embedding inputs must be a dense array", 3)
    end
    if count == 0 then
        error("OpenAI embedding inputs must be a non-empty dense array", 3)
    end
    if count > 2048 then
        error("OpenAI embeddings requests support at most 2048 inputs", 3)
    end
    for index = 1, count do
        if not Validation.is_non_empty_string(inputs[index]) then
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
    if type(response) == "table" and response.error ~= nil then
        local detail = type(response.error) == "table" and response.error.message
            or type(response.error) == "string" and response.error
            or nil
        error(ProviderError.new(
            "OpenAI",
            "OpenAI embeddings API returned an error"
                .. (detail and ": " .. detail or "")
        ), 2)
    end
    if type(response.data) ~= "table" or type(response.model) ~= "string" then
        error("OpenAI API returned an invalid embeddings response", 2)
    end

    local vectors = {}
    local count = 0
    for _, item in ipairs(response.data) do
        if type(item) ~= "table"
            or not Validation.is_non_negative_integer(item.index)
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
        and not Validation.is_positive_integer(options.dimensions) then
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
