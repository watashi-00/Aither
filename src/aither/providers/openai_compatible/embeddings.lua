local JSON = require("aither.codecs.json")
local Compatible = require("aither.providers.openai_compatible.common")
local ProviderError = require("aither.providers.commons.provider_error")
local Validation = require("aither.utils.validation")

local CompatibleEmbeddings = {}
CompatibleEmbeddings.__index = CompatibleEmbeddings

local PROVIDER = "OpenAI-compatible"

-- Local compatible servers (llama.cpp, LM Studio, vLLM, gateways) do
-- not all return the full OpenAI embeddings envelope: `model` and the
-- per-item `index` are commonly omitted, and explicit JSON nulls show
-- up where OpenAI omits the field. This adapter accepts those shapes
-- and falls back to the configured model and the item position, while
-- anything actually malformed still fails explicitly. It stays
-- separate from the OpenAI adapter, which keeps requiring the complete
-- envelope from api.openai.com.

local function validate_inputs(inputs, allow_string)
    if allow_string and Validation.is_non_empty_string(inputs) then
        return { inputs }
    end
    if type(inputs) ~= "table" then
        error(PROVIDER
            .. " embedding inputs must be a string or an array of strings", 3)
    end

    local is_dense, count = Validation.is_dense_array(inputs)
    if not is_dense then
        error(PROVIDER .. " embedding inputs must be a dense array", 3)
    end
    if count == 0 then
        error(PROVIDER .. " embedding inputs must be a non-empty dense array", 3)
    end
    -- No client-side batch cap: the OpenAI 2048-input limit is an
    -- api.openai.com rule, and a compatible server enforces its own.
    for index = 1, count do
        if not Validation.is_non_empty_string(inputs[index]) then
            error(PROVIDER .. " embedding input at index " .. index
                .. " must be a non-empty string", 3)
        end
    end
    return inputs
end

local function build_payload(self, inputs)
    -- encoding_format is omitted on purpose: float is the Embeddings
    -- API default, and strict local servers reject fields they do not
    -- implement. dimensions is sent only when the host configured it.
    local payload = {
        model = self.model,
        input = inputs
    }
    if self.dimensions ~= nil then
        payload.dimensions = self.dimensions
    end
    return payload
end

local function raise_if_error(response)
    if type(response) ~= "table"
        or response.error == nil
        or response.error == JSON.null then
        return
    end
    local detail = type(response.error) == "table" and response.error.message
        or type(response.error) == "string" and response.error
        or nil
    error(ProviderError.new(
        PROVIDER,
        PROVIDER .. " embeddings API returned an error"
            .. (detail and ": " .. detail or "")
    ), 3)
end

local function response_model(response, configured_model)
    local model = response.model
    if model == nil or model == JSON.null or model == "" then
        return configured_model
    end
    if not Validation.is_non_empty_string(model) then
        error(PROVIDER .. " API returned an invalid model name", 3)
    end
    return model
end

local function normalize_response(self, response, expected_count)
    raise_if_error(response)
    if type(response) ~= "table" or type(response.data) ~= "table" then
        error(PROVIDER .. " API returned an invalid embeddings response", 3)
    end
    local model = response_model(response, self.model)

    local vectors = {}
    local count = 0
    local dimensions = nil
    for position, item in ipairs(response.data) do
        if type(item) ~= "table" or type(item.embedding) ~= "table" then
            error(PROVIDER .. " API returned an invalid embedding item", 3)
        end
        local index = item.index
        if index == nil or index == JSON.null then
            -- Servers that omit index answer in input order.
            index = position - 1
        elseif not Validation.is_non_negative_integer(index) then
            error(PROVIDER .. " API returned an invalid embedding index", 3)
        end
        if vectors[index + 1] ~= nil then
            error(PROVIDER .. " API returned duplicate embedding indexes", 3)
        end
        if dimensions == nil then
            dimensions = #item.embedding
        elseif #item.embedding ~= dimensions then
            error(PROVIDER
                .. " API returned embeddings with inconsistent dimensions", 3)
        end
        vectors[index + 1] = item.embedding
        count = count + 1
    end
    if count ~= expected_count then
        error(PROVIDER
            .. " API returned a different number of embeddings than requested", 3)
    end
    for index = 1, expected_count do
        if type(vectors[index]) ~= "table" then
            error(PROVIDER .. " API returned incomplete embedding indexes", 3)
        end
    end
    if self.dimensions ~= nil and dimensions ~= self.dimensions then
        error(PROVIDER .. " API returned " .. tostring(dimensions)
            .. " dimensions for a provider configured with dimensions = "
            .. self.dimensions, 3)
    end

    local results = {}
    for index = 1, expected_count do
        results[index] = {
            vector = vectors[index],
            model = model
        }
    end
    return results
end

function CompatibleEmbeddings.new(options)
    local config = Compatible.configure(options, PROVIDER .. " embeddings provider")
    if options.dimensions ~= nil
        and not Validation.is_positive_integer(options.dimensions) then
        error(PROVIDER .. " embeddings dimensions must be a positive integer", 2)
    end
    config.dimensions = options.dimensions
    config.supports_worker_transport = true
    return setmetatable(config, CompatibleEmbeddings)
end

function CompatibleEmbeddings:embed(input, options)
    local inputs = validate_inputs(input, true)
    local response = Compatible.request_json(
        self,
        "POST",
        "/embeddings",
        build_payload(self, inputs),
        options,
        PROVIDER .. " embeddings provider"
    )
    return normalize_response(self, response, 1)[1]
end

function CompatibleEmbeddings:embed_many(inputs, options)
    inputs = validate_inputs(inputs, false)
    local response = Compatible.request_json(
        self,
        "POST",
        "/embeddings",
        build_payload(self, inputs),
        options,
        PROVIDER .. " embeddings provider"
    )
    return normalize_response(self, response, #inputs)
end

function CompatibleEmbeddings:embed_async(input, options)
    local inputs = validate_inputs(input, true)
    local response = Compatible.request_json_async(
        self,
        "POST",
        "/embeddings",
        build_payload(self, inputs),
        options,
        PROVIDER .. " embeddings provider"
    )
    return normalize_response(self, response, 1)[1]
end

function CompatibleEmbeddings:embed_many_async(inputs, options)
    inputs = validate_inputs(inputs, false)
    local response = Compatible.request_json_async(
        self,
        "POST",
        "/embeddings",
        build_payload(self, inputs),
        options,
        PROVIDER .. " embeddings provider"
    )
    return normalize_response(self, response, #inputs)
end

function CompatibleEmbeddings:ready_async(options)
    options = options or {}
    if type(options) ~= "table" then
        error("Embedding readiness options must be a table", 2)
    end
    -- Local servers commonly implement the model list
    -- (GET /models) without the per-model retrieve endpoint, so
    -- readiness checks the list for the configured model instead of
    -- GET /models/{id}. A server that answers with a single model
    -- object is accepted too.
    local response = Compatible.request_json_async(
        self,
        "GET",
        "/models",
        nil,
        options,
        PROVIDER .. " embeddings readiness check"
    )
    raise_if_error(response)
    if type(response) ~= "table" then
        return false
    end
    if response.id == self.model then
        return true
    end
    if type(response.data) == "table" then
        for _, item in ipairs(response.data) do
            if type(item) == "table" and item.id == self.model then
                return true
            end
        end
    end
    return false
end

return CompatibleEmbeddings
