local MemoryVectorStore = {}
local DEFAULT_MAX_DOCUMENTS = 10000

local function is_positive_integer(value)
    return type(value) == "number"
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
        and value % 1 == 0
        and value > 0
end

local function vector_dimensions(vector)
    if type(vector) ~= "table" then
        return nil
    end
    local dimensions = #vector
    if dimensions == 0 then
        return nil
    end
    local entries = 0
    for index, value in pairs(vector) do
        if type(index) ~= "number"
            or index % 1 ~= 0
            or index < 1
            or index > dimensions
            or type(value) ~= "number"
            or value ~= value
            or value == math.huge
            or value == -math.huge then
            return nil
        end
        entries = entries + 1
    end
    if entries ~= dimensions then
        return nil
    end
    return dimensions
end

local function dot_product(left, right)
    if #left ~= #right then
        error("In-memory VectorStore cannot compare vectors with different dimensions", 2)
    end

    local score = 0
    for index = 1, #left do
        score = score + left[index] * right[index]
    end
    return score
end

function MemoryVectorStore.new(options)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then
        error("In-memory VectorStore options must be a table", 2)
    end
    local max_documents = options.max_documents
    if max_documents == nil then
        max_documents = DEFAULT_MAX_DOCUMENTS
    end
    if not is_positive_integer(max_documents) then
        error("In-memory VectorStore max_documents must be a positive integer", 2)
    end

    local entries_by_id = {}
    local dimensions
    local entry_count = 0

    return {
        upsert = function(_, entries)
            local batch_dimensions
            for _, entry in ipairs(entries) do
                if type(entry) ~= "table" then
                    return false, "invalid_entry"
                end
                local entry_dimensions = vector_dimensions(entry.vector)
                if not entry_dimensions then
                    return false, "invalid_vector"
                end
                if type(entry.document) ~= "table"
                    or type(entry.document.id) ~= "string"
                    or entry.document.id:match("^%s*$")
                    or type(entry.model) ~= "string"
                    or entry.model:match("^%s*$")
                    or entry.dimensions ~= entry_dimensions then
                    return false, "invalid_entry"
                end
                if batch_dimensions and entry_dimensions ~= batch_dimensions then
                    return false, "VECTOR_STORE_DIMENSION_MISMATCH"
                end
                batch_dimensions = entry_dimensions
            end
            if dimensions and batch_dimensions and batch_dimensions ~= dimensions then
                return false, "VECTOR_STORE_DIMENSION_MISMATCH"
            end

            local new_ids = {}
            local new_count = 0
            for _, entry in ipairs(entries) do
                local id = entry.document.id
                if entries_by_id[id] == nil and not new_ids[id] then
                    new_ids[id] = true
                    new_count = new_count + 1
                end
            end
            if entry_count + new_count > max_documents then
                return false, "VECTOR_STORE_CAPACITY_EXCEEDED"
            end

            if not dimensions then
                dimensions = batch_dimensions
            end
            for _, entry in ipairs(entries) do
                if entries_by_id[entry.document.id] == nil then
                    entry_count = entry_count + 1
                end
                entries_by_id[entry.document.id] = entry
            end
        end,
        search = function(_, vector, options)
            options = options or {}
            local query_dimensions = vector_dimensions(vector)
            if not query_dimensions then
                error("In-memory VectorStore search vector is invalid", 2)
            end
            if type(options) ~= "table" or not is_positive_integer(options.limit) then
                error("In-memory VectorStore search options are invalid", 2)
            end
            if (options.model == nil) ~= (options.dimensions == nil)
                or (options.model ~= nil
                    and (type(options.model) ~= "string"
                        or options.model:match("^%s*$")
                        or not is_positive_integer(options.dimensions)
                        or options.dimensions ~= query_dimensions)) then
                error("In-memory VectorStore embedding filter is invalid", 2)
            end
            if dimensions and query_dimensions ~= dimensions then
                error("In-memory VectorStore cannot compare vectors with different dimensions", 2)
            end
            local results = {}
            for _, entry in pairs(entries_by_id) do
                if options.model == nil
                    or (entry.model == options.model
                        and entry.dimensions == options.dimensions) then
                    results[#results + 1] = {
                        document = entry.document,
                        score = dot_product(vector, entry.vector)
                    }
                end
            end

            table.sort(results, function(left, right)
                if left.score == right.score then
                    return left.document.id < right.document.id
                end
                return left.score > right.score
            end)

            while #results > options.limit do
                results[#results] = nil
            end
            return results
        end,
        delete = function(_, document_ids)
            for _, id in ipairs(document_ids) do
                if type(id) ~= "string" or id:match("^%s*$") then
                    return false, "invalid_document_id"
                end
            end
            local deleted = 0
            for _, id in ipairs(document_ids) do
                if entries_by_id[id] ~= nil then
                    entries_by_id[id] = nil
                    entry_count = entry_count - 1
                    deleted = deleted + 1
                end
            end
            if entry_count == 0 then
                dimensions = nil
            end
            return deleted
        end
    }
end

return MemoryVectorStore
