local Embeddings = require("aither.core.embeddings")
local Errors = require("aither.errors")

local Retrieval = {}

local function is_positive_integer(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
        and value % 1 == 0
        and value > 0
end

local function validate_dense_array(values, name)
    if type(values) ~= "table" then
        error(name .. " must be an array", 3)
    end

    local count = 0
    local maximum_index = 0
    for index in pairs(values) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1 then
            error(name .. " must be a dense array", 3)
        end
        count = count + 1
        maximum_index = math.max(maximum_index, index)
    end

    if count ~= maximum_index then
        error(name .. " must be a dense array", 3)
    end

    return count
end

local function validate_document(document, index)
    local label = "Document"
    if index then
        label = label .. " at index " .. index
    end
    if type(document) ~= "table" then
        error(label .. " must be a table", 3)
    end
    if type(document.id) ~= "string" or document.id:match("^%s*$") then
        error(label .. " id must be a non-empty string", 3)
    end
    if type(document.text) ~= "string" or document.text:match("^%s*$") then
        error(label .. " text must be a non-empty string", 3)
    end
    if document.metadata ~= nil and type(document.metadata) ~= "table" then
        error(label .. " metadata must be a table when provided", 3)
    end

    return {
        id = document.id,
        text = document.text,
        metadata = document.metadata
    }
end

local function validate_documents(documents)
    local count = validate_dense_array(documents, "Documents")
    local normalized = {}
    local seen_ids = {}

    for index = 1, count do
        local document = validate_document(documents[index], index)
        if seen_ids[document.id] then
            error("Documents contain duplicate id '" .. document.id .. "'", 3)
        end
        seen_ids[document.id] = true
        normalized[index] = document
    end

    return normalized
end

local function require_vector_store(config)
    if not config.vector_store then
        error("No VectorStore is configured", 3)
    end
    return config.vector_store
end

local function validate_document_ids(document_ids)
    local count = validate_dense_array(document_ids, "Document IDs")
    local normalized = {}
    local seen_ids = {}
    for index = 1, count do
        local id = document_ids[index]
        if type(id) ~= "string" or id:match("^%s*$") then
            error("Document ID at index " .. index .. " must be a non-empty string", 3)
        end
        if seen_ids[id] then
            error("Document IDs contain duplicate id '" .. id .. "'", 3)
        end
        seen_ids[id] = true
        normalized[index] = id
    end
    return normalized
end

local function upsert_embeddings(config, normalized_documents, embeddings)
    local count = #normalized_documents
    local expected_dimensions = embeddings[1].dimensions
    local entries = {}
    for index = 1, count do
        local embedding = embeddings[index]
        if embedding.dimensions ~= expected_dimensions then
            error("Embedding provider returned inconsistent dimensions in batch", 2)
        end
        entries[index] = {
            document = normalized_documents[index],
            vector = embedding.vector,
            model = embedding.model,
            dimensions = embedding.dimensions
        }
    end

    local vector_store = require_vector_store(config)
    local ok, success, failure = pcall(vector_store.upsert, vector_store, entries, {
        timeout = config.timeout,
        total_timeout = config.total_timeout
    })
    if not ok then
        local message = tostring(success)
        local code
        if message:find("VECTOR_STORE_DIMENSION_MISMATCH", 1, true) then
            code = "dimension_mismatch"
        elseif message:find("VECTOR_STORE_CAPACITY_EXCEEDED", 1, true) then
            code = "capacity_exceeded"
        end
        error(Errors.new("vector_store", {
            operation = "upsert",
            code = code,
            message = message
        }), 0)
    end
    if success == false then
        local code
        if failure == "VECTOR_STORE_DIMENSION_MISMATCH" then
            code = "dimension_mismatch"
        elseif failure == "VECTOR_STORE_CAPACITY_EXCEEDED" then
            code = "capacity_exceeded"
        end
        error(Errors.new("vector_store", {
            operation = "upsert",
            code = code,
            message = "VectorStore upsert failed"
                .. (failure ~= nil and ": " .. tostring(failure) or "")
        }), 2)
    end
    return count
end

local function validate_search_results(results, limit)
    local count = validate_dense_array(results, "VectorStore search results")
    if count > limit then
        error("VectorStore returned more results than the requested limit", 3)
    end

    local normalized = {}
    for index = 1, count do
        local result = results[index]
        if type(result) ~= "table" then
            error("VectorStore result at index " .. index .. " must be a table", 3)
        end

        local document = validate_document(result.document, index)
        local score = result.score
        if type(score) ~= "number"
            or score ~= score
            or score == math.huge
            or score == -math.huge then
            error("VectorStore result score at index " .. index .. " must be finite", 3)
        end

        normalized[index] = {
            document = document,
            score = score
        }
    end

    return normalized
end

local function retrieve_with_embedding(config, embedding, options)
    local vector_store = require_vector_store(config)
    local ok, results = pcall(vector_store.search, vector_store, embedding.vector, {
        limit = options.limit,
        timeout = config.timeout,
        total_timeout = config.total_timeout,
        model = embedding.model,
        dimensions = embedding.dimensions
    })
    if not ok then
        error(Errors.new("vector_store", {
            operation = "search",
            message = tostring(results)
        }), 0)
    end
    return validate_search_results(results, options.limit)
end

---@param config AitherConfig
---@param documents AitherDocument[]
---@return integer
function Retrieval.index_documents(config, documents)
    local normalized_documents = validate_documents(documents)
    local count = #normalized_documents
    if count == 0 then
        return 0
    end

    require_vector_store(config)
    local inputs = {}
    for index, document in ipairs(normalized_documents) do
        inputs[index] = document.text
    end

    local embeddings = Embeddings.generate_many(config, inputs)
    return upsert_embeddings(config, normalized_documents, embeddings)
end

---@param config AitherConfig
---@param documents AitherDocument[]
---@param transport AitherTransport
---@return integer
function Retrieval.index_documents_async(config, documents, transport)
    local normalized_documents = validate_documents(documents)
    local count = #normalized_documents
    if count == 0 then
        return 0
    end
    require_vector_store(config)

    local inputs = {}
    for index, document in ipairs(normalized_documents) do
        inputs[index] = document.text
    end

    local embeddings = Embeddings.generate_many_async(config, inputs, transport)
    return upsert_embeddings(config, normalized_documents, embeddings)
end

---@param config AitherConfig
---@param document_ids string[]
---@return integer
function Retrieval.delete_documents(config, document_ids)
    local normalized_ids = validate_document_ids(document_ids)
    if #normalized_ids == 0 then
        return 0
    end

    local vector_store = require_vector_store(config)
    if type(vector_store.delete) ~= "function" then
        error("Configured VectorStore does not support document deletion", 2)
    end

    local ok, deleted, failure = pcall(vector_store.delete, vector_store, normalized_ids, {
        timeout = config.timeout,
        total_timeout = config.total_timeout
    })
    if not ok then
        error(Errors.new("vector_store", {
            operation = "delete",
            message = tostring(deleted)
        }), 0)
    end
    if deleted == false then
        error(Errors.new("vector_store", {
            operation = "delete",
            message = "VectorStore delete failed"
                .. (failure ~= nil and ": " .. tostring(failure) or "")
        }), 2)
    end
    if type(deleted) ~= "number"
        or deleted ~= deleted
        or deleted == math.huge
        or deleted == -math.huge
        or deleted % 1 ~= 0
        or deleted < 0
        or deleted > #normalized_ids then
        error("VectorStore delete must return a valid deleted-document count", 2)
    end
    return deleted
end

---@param config AitherConfig
---@param query string
---@param options AitherVectorStoreSearchOptions
---@return AitherVectorSearchResult[]
function Retrieval.retrieve(config, query, options)
    if type(options) ~= "table" or not is_positive_integer(options.limit) then
        error("Retrieval options.limit must be a positive integer", 2)
    end

    require_vector_store(config)
    local embedding = Embeddings.generate(config, query)
    return retrieve_with_embedding(config, embedding, options)
end

---@param config AitherConfig
---@param query string
---@param options AitherVectorStoreSearchOptions
---@param transport AitherTransport
---@return AitherVectorSearchResult[]
function Retrieval.retrieve_async(config, query, options, transport)
    if type(options) ~= "table" or not is_positive_integer(options.limit) then
        error("Retrieval options.limit must be a positive integer", 3)
    end

    require_vector_store(config)
    local embedding = Embeddings.generate_async(config, query, transport)
    return retrieve_with_embedding(config, embedding, options)
end

return Retrieval
