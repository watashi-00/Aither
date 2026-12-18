local Embeddings = {}
local Validation = require("aither.utils.validation")
local Observability = require("aither.core.observability")

local function validate_input(input, index)
    if not Validation.is_non_empty_string(input) then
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

    local is_dense, entries = Validation.is_dense_array(response.vector)
    if not is_dense or entries ~= dimensions then
        error("Embedding provider returned an invalid vector shape", 3)
    end

    for index = 1, dimensions do
        local value = response.vector[index]
        if not Validation.is_finite_number(value) then
            error("Embedding provider returned an invalid vector value at index " .. index, 3)
        end
    end

    if not Validation.is_non_empty_string(response.model) then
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

    local is_dense, count = Validation.is_dense_array(inputs)
    if not is_dense then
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

    local is_dense, count = Validation.is_dense_array(responses)
    if not is_dense or count ~= expected_count then
        error("Embedding provider must return one response per input", 3)
    end
end

-- Observability is optional at this layer: direct module callers without
-- a Runtime tracker simply get no events. When a tracker is present the
-- context correlates the embedding call with its parent operation.
local function observed(config, context, provider, input_count, payload, fn, batch)
    local tracker = config._observability
    if not tracker then
        return fn({})
    end
    context = context or {}
    if not context.trace_id then
        context.trace_id = tracker:new_trace(context.aitheron_id).trace_id
    end
    local span_id = tracker:new_span_id()
    local started = tracker:now_ms()
    local options = {
        timeout = config.timeout,
        total_timeout = config.total_timeout,
        on_retry = function(attempt, delay_ms, last_error)
            local provider_name, model =
                Observability.provider_identity(provider)
            tracker:emit({
                type = "retry",
                operation = "embedding",
                trace_id = context.trace_id,
                parent_span_id = span_id,
                aitheron_id = context.aitheron_id,
                provider = provider_name,
                model = model,
                duration_ms = delay_ms,
                outcome = "error",
                error_code = Observability.error_code(
                    last_error, "provider_error"),
                attempt = attempt
            })
        end
    }
    local ok, result = pcall(fn, options)
    local duration_ms = math.max(0, tracker:now_ms() - started)
    local provider_name, model = Observability.provider_identity(provider)
    if not ok then
        local code = Observability.error_code(result, "provider_error")
        tracker:emit({
            type = "embedding",
            operation = "embedding",
            trace_id = context.trace_id,
            span_id = span_id,
            parent_span_id = context.parent_span_id,
            aitheron_id = context.aitheron_id,
            provider = provider_name,
            model = model,
            duration_ms = duration_ms,
            outcome = code == "cancelled" and "cancelled"
                or (code == "timeout" or code == "deadline_exceeded")
                    and "timeout" or "error",
            error_code = code,
            input_count = input_count,
            payload = tracker.include_payloads and {
                inputs = Observability.bounded_payload(payload)
            } or nil
        })
        error(result, 0)
    end
    tracker:emit({
        type = "embedding",
        operation = "embedding",
        trace_id = context.trace_id,
        span_id = span_id,
        parent_span_id = context.parent_span_id,
        aitheron_id = context.aitheron_id,
        provider = provider_name,
        model = (batch and result[1] and result[1].model)
            or result.model or model,
        duration_ms = duration_ms,
        outcome = "success",
        input_count = input_count,
        dimensions = (batch and result[1] and result[1].dimensions)
            or result.dimensions,
        payload = tracker.include_payloads and {
            inputs = Observability.bounded_payload(payload)
        } or nil
    })
    return result
end

---@param config AitherConfig
---@param input string
---@return AitherEmbeddingResponse
function Embeddings.generate(config, input, context)
    validate_input(input)

    local provider = config.embedding_provider
    if not provider then
        error("No embedding provider is configured", 2)
    end
    if type(provider.embed) ~= "function" then
        error("Embedding provider does not support synchronous embeddings", 2)
    end

    return observed(config, context, provider, 1, input, function(options)
        return normalize_response(provider:embed(input, options))
    end)
end

---@param config AitherConfig
---@param inputs string[]
---@return AitherEmbeddingResponse[]
function Embeddings.generate_many(config, inputs, context)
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

        return observed(
            config, context, provider, count, inputs, function(options)
                local responses = provider:embed_many(inputs, options)
                validate_batch_responses(responses, count)
                local embeddings = {}
                for index = 1, count do
                    embeddings[index] =
                        normalize_response(responses[index])
                end
                return embeddings
            end, true)
    end

    local embeddings = {}
    for index = 1, count do
        embeddings[index] = Embeddings.generate(config, inputs[index], context)
    end
    return embeddings
end

---@param config AitherConfig
---@param input string
---@param transport AitherTransport
---@return AitherEmbeddingResponse
function Embeddings.generate_async(config, input, transport, context)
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

    return observed(config, context, provider, 1, input, function(options)
        options._aither_transport = transport
        return normalize_response(provider:embed_async(input, options))
    end)
end

---@param config AitherConfig
---@param inputs string[]
---@param transport AitherTransport
---@return AitherEmbeddingResponse[]
function Embeddings.generate_many_async(config, inputs, transport, context)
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
        return observed(
            config, context, provider, count, inputs, function(options)
                options._aither_transport = transport
                local responses =
                    provider:embed_many_async(inputs, options)
                validate_batch_responses(responses, count)
                local embeddings = {}
                for index = 1, count do
                    embeddings[index] =
                        normalize_response(responses[index])
                end
                return embeddings
            end, true)
    end

    local embeddings = {}
    for index = 1, count do
        embeddings[index] = Embeddings.generate_async(config, inputs[index], transport, context)
    end
    return embeddings
end

return Embeddings
