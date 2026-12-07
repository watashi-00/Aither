local JSON = require("aither.codecs.json")
local Utils = require("aither.service.utils")
local Validation = require("aither.utils.validation")

local Retrieval = {}

function Retrieval.new(runtime, max_results)
    return function(request, transport)
        local payload, decode_error = Utils.decode_object(request)
        if not payload then
            return Utils.error_response(400, "invalid_request", decode_error)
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

        local results = JSON.array()
        for index, result in ipairs(runtime:retrieve_async(payload.query, {
            limit = payload.limit
        }, transport)) do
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
