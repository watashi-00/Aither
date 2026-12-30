local JSON = require("aither.codecs.json")
local Errors = require("aither.errors")
local Utils = require("aither.service.utils")
local Validation = require("aither.utils.validation")

local Retrieval = {}

function Retrieval.new(runtime, max_results)
    return function(request, transport)
        local payload, decode_error = Utils.decode_object(request)
        if not payload then
            return Utils.error_response(400, "invalid_request", decode_error)
        end
        -- Unknown fields are rejected, never ignored: a caller asking
        -- for an option this service does not implement (hybrid,
        -- rerank, a typo) must not silently get plain dense results.
        for key in pairs(payload) do
            if key ~= "query" and key ~= "limit" and key ~= "filter"
                and key ~= "min_score" then
                return Utils.error_response(400, "invalid_request",
                    "unsupported retrieve field: " .. tostring(key))
            end
        end
        if payload.min_score ~= nil
            and not Validation.is_finite_number(payload.min_score) then
            return Utils.error_response(400, "invalid_request",
                "min_score must be a finite number")
        end
        if not Validation.is_non_empty_string(payload.query) then
            return Utils.error_response(400, "invalid_request", "query must be a non-empty string")
        end
        if not Validation.is_positive_integer(payload.limit)
            or payload.limit > max_results then
            return Utils.error_response(
                400,
                "invalid_request",
                "limit must be an integer between 1 and " .. max_results
            )
        end

        if payload.filter ~= nil then
            if not Utils.is_object(payload.filter) then
                return Utils.error_response(
                    400, "invalid_request", "filter must be a JSON object")
            end
            local filter_keys = 0
            for key, value in pairs(payload.filter) do
                filter_keys = filter_keys + 1
                if not key:match("^[A-Za-z0-9_-]+$") then
                    return Utils.error_response(400, "invalid_request",
                        "filter keys must match [A-Za-z0-9_-]+")
                end
                local value_type = type(value)
                if value_type ~= "string" and value_type ~= "boolean"
                    and not Validation.is_finite_number(value) then
                    return Utils.error_response(400, "invalid_request",
                        "filter values must be strings, finite numbers, or booleans")
                end
            end
            if filter_keys == 0 then
                return Utils.error_response(
                    400, "invalid_request", "filter must not be empty")
            end
        end

        local ok, retrieved = pcall(runtime.retrieve_async, runtime,
            payload.query, {
                limit = payload.limit,
                filter = payload.filter,
                min_score = payload.min_score
            }, transport)
        if not ok then
            if Errors.is(retrieved, "vector_store")
                and retrieved.code == "dimension_mismatch" then
                return Utils.error_response(
                    409,
                    "vector_dimension_mismatch",
                    "Query embeddings do not match the VectorStore "
                        .. "dimensions; run embedding index status and "
                        .. "reindex after an embedding model change"
                )
            end
            if type(retrieved) == "string"
                and retrieved:find("does not support metadata filters", 1, true) then
                return Utils.error_response(400, "metadata_filter_unsupported",
                    "Configured VectorStore does not support metadata filters")
            end
            if type(retrieved) == "string"
                and retrieved:find("does not support min_score", 1, true) then
                return Utils.error_response(400, "min_score_unsupported",
                    "Configured VectorStore does not support min_score")
            end
            error(retrieved, 0)
        end

        local results = JSON.array()
        for index, result in ipairs(retrieved) do
            local document = {
                id = result.document.id,
                text = result.document.text
            }
            if result.document.metadata ~= nil then
                document.metadata = result.document.metadata
            end
            results[index] = {
                document = document,
                score = result.score
            }
        end
        return 200, { results = results }
    end
end

return Retrieval
