local JSON = require("aither.codecs.json")
local Utils = require("aither.service.utils")
local Validation = require("aither.utils.validation")

local Embeddings = {}

local function map_embedding(embedding)
    return {
        model = embedding.model,
        dimensions = embedding.dimensions,
        vector = JSON.array(embedding.vector)
    }
end

function Embeddings.new(runtime, max_batch_size)
    return function(request, transport)
        local payload, decode_error = Utils.decode_object(request)
        if not payload then
            return Utils.error_response(400, "invalid_request", decode_error)
        end

        local has_input = payload.input ~= nil
        local has_inputs = payload.inputs ~= nil
        if has_input == has_inputs then
            return Utils.error_response(
                400,
                "invalid_request",
                "Provide exactly one of input or inputs"
            )
        end

        if has_input then
            if not Validation.is_non_empty_string(payload.input) then
                return Utils.error_response(
                    400,
                    "invalid_request",
                    "input must be a non-empty string"
                )
            end
            return 200, {
                embedding = map_embedding(runtime:embed_async(payload.input, transport))
            }
        end

        if not JSON.is_array(payload.inputs) then
            return Utils.error_response(400, "invalid_request", "inputs must be a JSON array")
        end
        if #payload.inputs > max_batch_size then
            return Utils.error_response(
                400,
                "invalid_request",
                "inputs exceeds the maximum batch size of " .. max_batch_size
            )
        end
        for index, input in ipairs(payload.inputs) do
            if not Validation.is_non_empty_string(input) then
                return Utils.error_response(
                    400,
                    "invalid_request",
                    "input at index " .. index .. " must be a non-empty string"
                )
            end
        end

        local embeddings = runtime:embed_many_async(payload.inputs, transport)
        local results = JSON.array()
        for index, embedding in ipairs(embeddings) do
            results[index] = map_embedding(embedding)
        end
        return 200, { embeddings = results }
    end
end

return Embeddings
