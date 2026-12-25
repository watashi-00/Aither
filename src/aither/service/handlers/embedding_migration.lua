local Errors = require("aither.errors")
local Utils = require("aither.service.utils")
local Validation = require("aither.utils.validation")

local EmbeddingMigration = {}

-- The standalone service migrates its configured store in place only.
-- A source configuration would carry store credentials and module paths
-- in the request body, so source migration stays an embedded Runtime
-- operation for the host that owns those credentials.
local function validate_options(payload, max_batch_size)
    if payload.options == nil then
        return {}
    end
    if not Utils.is_object(payload.options) then
        return nil, "options must be a JSON object"
    end
    for key in pairs(payload.options) do
        if key == "source" or key == "delete_stale" then
            return nil, "options." .. key .. " is not supported by the "
                .. "standalone service; migrate from a source store "
                .. "through the embedded Runtime"
        end
        if key ~= "batch_size" and key ~= "model"
            and key ~= "dimensions" then
            return nil, "unsupported embedding migration option: " .. key
        end
    end
    local options = payload.options
    if options.batch_size ~= nil
        and (not Validation.is_positive_integer(options.batch_size)
            or options.batch_size > max_batch_size) then
        return nil, "options.batch_size must be an integer between 1 and "
            .. max_batch_size
    end
    if (options.model == nil) ~= (options.dimensions == nil) then
        return nil, "options.model and options.dimensions must be "
            .. "provided together"
    end
    if options.model ~= nil
        and (not Validation.is_non_empty_string(options.model)
            or not Validation.is_positive_integer(options.dimensions)) then
        return nil, "options.model must be a non-empty string and "
            .. "options.dimensions a positive integer"
    end
    return options
end

local ERROR_RESPONSES = {
    dimension_mismatch = { 409, "vector_dimension_mismatch" },
    scan_unsupported = { 400, "embedding_scan_unsupported" },
    delete_unsupported = { 400, "embedding_delete_unsupported" },
    persistence_pending = { 409, "persistence_pending" },
    stored_entry_invalid = { 409, "stored_entry_invalid" },
    embedding_model_mismatch = { 409, "embedding_model_mismatch" },
    target_conflict = { 409, "embedding_target_conflict" }
}

local function handler(runtime, method, max_batch_size)
    return function(request, transport)
        local payload, decode_error = Utils.decode_object(request)
        if not payload then
            return Utils.error_response(400, "invalid_request", decode_error)
        end
        for key in pairs(payload) do
            if key ~= "options" then
                return Utils.error_response(400, "invalid_request",
                    "unsupported field: " .. key)
            end
        end
        local options, validation_error = validate_options(payload, max_batch_size)
        if not options then
            return Utils.error_response(
                400, "invalid_request", validation_error)
        end
        local ok, result = pcall(
            runtime[method], runtime, options, transport)
        if not ok then
            if Errors.is(result, "vector_store")
                and ERROR_RESPONSES[result.code] then
                local response = ERROR_RESPONSES[result.code]
                return Utils.error_response(
                    response[1], response[2], result.message)
            end
            error(result, 0)
        end
        return 200, result
    end
end

function EmbeddingMigration.status(runtime, max_batch_size)
    return handler(runtime, "embedding_index_status_async", max_batch_size)
end

function EmbeddingMigration.reindex(runtime, max_batch_size)
    return handler(runtime, "reindex_embeddings_async", max_batch_size)
end

return EmbeddingMigration
