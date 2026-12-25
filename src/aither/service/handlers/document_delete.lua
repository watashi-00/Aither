local JSON = require("aither.codecs.json")
local Utils = require("aither.service.utils")
local Validation = require("aither.utils.validation")

local DocumentDelete = {}

local function validate_ids(ids, max_batch_size)
    if not JSON.is_array(ids) then
        return nil, "ids must be a JSON array"
    end
    if #ids > max_batch_size then
        return nil, "ids exceeds the maximum batch size of " .. max_batch_size
    end

    local normalized = {}
    local seen_ids = {}
    for index, id in ipairs(ids) do
        if not Validation.is_non_empty_string(id) then
            return nil, "document ID at index " .. index .. " must be a non-empty string"
        end
        if seen_ids[id] then
            return nil, "ids contain duplicate document ID '" .. id .. "'"
        end
        seen_ids[id] = true
        normalized[index] = id
    end
    return normalized
end

function DocumentDelete.new(runtime, max_batch_size)
    return function(request, transport)
        local payload, decode_error = Utils.decode_object(request)
        if not payload then
            return Utils.error_response(400, "invalid_request", decode_error)
        end
        local ids, validation_error = validate_ids(payload.ids, max_batch_size)
        if not ids then
            return Utils.error_response(400, "invalid_request", validation_error)
        end

        local ok, deleted = pcall(
            runtime.delete_documents_async, runtime, ids, transport)
        if not ok then
            error(deleted, 0)
        end
        return 200, { deleted = deleted }
    end
end

return DocumentDelete
