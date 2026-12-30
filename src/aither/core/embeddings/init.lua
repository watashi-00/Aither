local Embeddings = {}
local Validation = require("aither.utils.validation")
local Observability = require("aither.core.observability")
local Cancellation = require("aither.transport.cancellation")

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

    local is_zero = true
    for index = 1, dimensions do
        local value = response.vector[index]
        if not Validation.is_finite_number(value) then
            error("Embedding provider returned an invalid vector value at index " .. index, 3)
        end
        if value ~= 0 then
            is_zero = false
        end
    end
    -- A zero vector has no direction: cosine stores (PostgreSQL,
    -- Qdrant) reject it, so reject it here once instead of letting
    -- indexing or retrieval succeed against one store and fail
    -- against another with the same provider response.
    if is_zero then
        error("Embedding provider returned a zero vector", 3)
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

-- One batch is one embedding space. A provider that answers part of
-- a batch with a different model or dimension count (a fallback
-- route, a mid-batch model swap) would index entries search can
-- never match together, because search filters by the query model
-- and dimensions; reject the batch before anything is written.
local function validate_batch_uniform(embeddings)
    local first = embeddings[1]
    if not first then
        return embeddings
    end
    for index = 2, #embeddings do
        local embedding = embeddings[index]
        if embedding.model ~= first.model
            or embedding.dimensions ~= first.dimensions then
            error("Embedding provider returned inconsistent models or dimensions in "
                .. "batch: '" .. first.model .. "' with "
                .. first.dimensions .. " dimensions and '"
                .. embedding.model .. "' with "
                .. embedding.dimensions .. " dimensions", 3)
        end
    end
    return embeddings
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
-- a Runtime tracker simply get no events. The call options are built
-- either way, so timeout and cancellation reach the provider whether or
-- not a tracker is present. When a tracker is present the context
-- correlates the embedding call with its parent operation.
--
-- Cancellation is checked before the provider call and again after it
-- returns: a provider that ignores the token, or a synchronous stretch
-- the socket interrupt cannot reach, must not hand back a result the
-- caller already cancelled. On the worker transport the native token is
-- withheld, because that transport owns cancellation through the
-- execution and rejects token-bearing requests; the predicate form
-- still checks between stages.
local function observed(
    config, context, provider, input_count, payload, fn, batch, worker
)
    local tracker = config._observability
    context = context or {}
    local provider_name = Observability.provider_identity(provider)
    local options = {
        timeout = config.timeout,
        total_timeout = config.total_timeout,
        _aither_cancel_token = not worker and context.cancel_token or nil,
        _aither_is_cancelled = context.is_cancelled
    }
    if not tracker then
        Cancellation.check(options, provider_name)
        local started_ms = Cancellation.now_ms(options)
        local result = fn(options)
        Cancellation.check_boundary(options, provider_name, started_ms)
        return result
    end
    if not context.trace_id then
        context.trace_id = tracker:new_trace(context.aitheron_id).trace_id
    end
    local span_id = tracker:new_span_id()
    local started = tracker:now_ms()
    options.on_retry = function(attempt, delay_ms, last_error)
        local name, model =
            Observability.provider_identity(provider)
        tracker:emit({
            type = "retry",
            operation = "embedding",
            trace_id = context.trace_id,
            parent_span_id = span_id,
            aitheron_id = context.aitheron_id,
            provider = name,
            model = model,
            duration_ms = delay_ms,
            outcome = "error",
            error_code = Observability.error_code(
                last_error, "provider_error"),
            attempt = attempt
        })
    end
    local ok, result = pcall(function()
        Cancellation.check(options, provider_name)
        local started_ms = Cancellation.now_ms(options)
        local value = fn(options)
        Cancellation.check_boundary(options, provider_name, started_ms)
        return value
    end)
    local duration_ms = math.max(0, tracker:now_ms() - started)
    local name, model = Observability.provider_identity(provider)
    if not ok then
        local code = Observability.error_code(result, "provider_error")
        tracker:emit({
            type = "embedding",
            operation = "embedding",
            trace_id = context.trace_id,
            span_id = span_id,
            parent_span_id = context.parent_span_id,
            aitheron_id = context.aitheron_id,
            provider = name,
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
        provider = name,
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
                return validate_batch_uniform(embeddings)
            end, true)
    end

    local embeddings = {}
    for index = 1, count do
        embeddings[index] = Embeddings.generate(config, inputs[index], context)
    end
    return validate_batch_uniform(embeddings)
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
        Cancellation.with_predicate(options)
        return normalize_response(provider:embed_async(input, options))
    end, false, true)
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
                Cancellation.with_predicate(options)
                local responses =
                    provider:embed_many_async(inputs, options)
                validate_batch_responses(responses, count)
                local embeddings = {}
                for index = 1, count do
                    embeddings[index] =
                        normalize_response(responses[index])
                end
                return validate_batch_uniform(embeddings)
            end, true, true)
    end

    local embeddings = {}
    for index = 1, count do
        embeddings[index] = Embeddings.generate_async(config, inputs[index], transport, context)
    end
    return validate_batch_uniform(embeddings)
end

return Embeddings
