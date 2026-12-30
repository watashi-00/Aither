local JSON = require("aither.codecs.json")
local Errors = require("aither.errors")
local Utils = require("aither.service.utils")
local Validation = require("aither.utils.validation")

local Documents = {}

local function validate_documents(documents, max_batch_size)
    if not JSON.is_array(documents) then
        return nil, "documents must be a JSON array"
    end
    if #documents > max_batch_size then
        return nil, "documents exceeds the maximum batch size of " .. max_batch_size
    end

    local normalized = {}
    local seen_ids = {}
    for index, document in ipairs(documents) do
        if not Utils.is_object(document) then
            return nil, "document at index " .. index .. " must be a JSON object"
        end
        if not Validation.is_non_empty_string(document.id) then
            return nil, "document at index " .. index .. " requires a non-empty id"
        end
        if not Validation.is_non_empty_string(document.text) then
            return nil, "document at index " .. index .. " requires non-empty text"
        end
        if document.metadata ~= nil and not Utils.is_object(document.metadata) then
            return nil, "document metadata must be a JSON object"
        end
        if seen_ids[document.id] then
            return nil, "documents contain duplicate id '" .. document.id .. "'"
        end
        seen_ids[document.id] = true
        normalized[index] = {
            id = document.id,
            text = document.text,
            metadata = document.metadata
        }
    end
    return normalized
end

function Documents.new(runtime, max_batch_size)
    return function(request, transport)
        local payload, decode_error = Utils.decode_object(request)
        if not payload then
            return Utils.error_response(400, "invalid_request", decode_error)
        end
        local documents, validation_error =
            validate_documents(payload.documents, max_batch_size)
        if not documents then
            return Utils.error_response(400, "invalid_request", validation_error)
        end
        local options
        if payload.options ~= nil then
            if not Utils.is_object(payload.options) then
                return Utils.error_response(
                    400, "invalid_request", "options must be a JSON object")
            end
            for key in pairs(payload.options) do
                if key ~= "chunking" and key ~= "embedding_batch_size" then
                    return Utils.error_response(400, "invalid_request",
                        "unsupported index option: " .. key)
                end
            end
            if payload.options.embedding_batch_size ~= nil
                and (not Validation.is_positive_integer(
                        payload.options.embedding_batch_size)
                    or payload.options.embedding_batch_size
                        > max_batch_size) then
                return Utils.error_response(400, "invalid_request",
                    "options.embedding_batch_size must be an integer "
                        .. "between 1 and " .. max_batch_size)
            end
            local chunking = payload.options.chunking
            if chunking ~= nil then
                if not Utils.is_object(chunking)
                    or not Validation.is_positive_integer(chunking.max_chars) then
                    return Utils.error_response(400, "invalid_request",
                        "options.chunking.max_chars must be a positive integer")
                end
                local overlap = chunking.overlap_chars or 0
                if not Validation.is_non_negative_integer(overlap)
                    or overlap >= chunking.max_chars then
                    return Utils.error_response(400, "invalid_request",
                        "options.chunking.overlap_chars must be a non-negative "
                            .. "integer smaller than max_chars")
                end
                for key in pairs(chunking) do
                    if key ~= "max_chars" and key ~= "overlap_chars" then
                        return Utils.error_response(400, "invalid_request",
                            "unsupported chunking option: " .. key)
                    end
                end
            end
            options = payload.options
        end
        local ok, indexed = pcall(
            runtime.index_documents_async,
            runtime,
            documents,
            transport,
            options
        )
        if not ok then
            if Errors.is(indexed, "vector_store")
                and indexed.code == "dimension_mismatch" then
                return Utils.error_response(
                    409,
                    "vector_dimension_mismatch",
                    "Document embeddings do not match the VectorStore dimensions"
                )
            end
            if Errors.is(indexed, "vector_store")
                and indexed.code == "capacity_exceeded" then
                return Utils.error_response(
                    409,
                    "vector_store_capacity_exceeded",
                    "The VectorStore has reached its document capacity"
                )
            end
            if Errors.is(indexed, "vector_store")
                and indexed.code == "chunking_unsupported" then
                return Utils.error_response(
                    400,
                    "chunking_unsupported",
                    "Configured VectorStore does not support chunked indexing"
                )
            end
            -- Reserved aither_ metadata keys are rejected by the
            -- Runtime's indexing validation, which owns the rule;
            -- the handler only maps that caller input error to a
            -- 400 instead of letting it fall through to the generic
            -- provider error. The validation message is reused
            -- without its source location prefix.
            local reserved_start = type(indexed) == "string"
                and indexed:find("Document", 1, true)
                or nil
            if reserved_start
                and indexed:find(
                    "is reserved for the Runtime", reserved_start, true) then
                return Utils.error_response(
                    400, "invalid_request", indexed:sub(reserved_start))
            end
            error(indexed, 0)
        end
        return 200, { indexed = indexed }
    end
end

return Documents
