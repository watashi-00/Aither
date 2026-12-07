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

local function normalize_vector(vector)
    local scale = 0
    for index = 1, #vector do
        scale = math.max(scale, math.abs(vector[index]))
    end
    if scale == 0 then
        local zero_vector = {}
        for index = 1, #vector do
            zero_vector[index] = 0
        end
        return zero_vector
    end

    local scaled_norm = 0
    for index = 1, #vector do
        local scaled_value = vector[index] / scale
        scaled_norm = scaled_norm + scaled_value * scaled_value
    end
    local norm = math.sqrt(scaled_norm)
    local normalized = {}
    for index = 1, #vector do
        normalized[index] = (vector[index] / scale) / norm
    end
    return normalized
end

local function is_better_result(left, right)
    if left.score == right.score then
        return left.document.id < right.document.id
    end
    return left.score > right.score
end

local function is_worse_result(left, right)
    return is_better_result(right, left)
end

local function heap_push_worst_first(heap, result)
    heap[#heap + 1] = result
    local index = #heap
    while index > 1 do
        local parent = math.floor(index / 2)
        if not is_worse_result(heap[index], heap[parent]) then
            break
        end
        heap[index], heap[parent] = heap[parent], heap[index]
        index = parent
    end
end

local function heap_replace_worst(heap, result)
    heap[1] = result
    local index = 1
    while true do
        local left = index * 2
        local right = left + 1
        local worst = index
        if left <= #heap and is_worse_result(heap[left], heap[worst]) then
            worst = left
        end
        if right <= #heap and is_worse_result(heap[right], heap[worst]) then
            worst = right
        end
        if worst == index then
            return
        end
        heap[index], heap[worst] = heap[worst], heap[index]
        index = worst
    end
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
    local similarity = options.similarity
    if similarity == nil then
        similarity = "dot"
    end
    if similarity ~= "dot" and similarity ~= "cosine" then
        error("In-memory VectorStore similarity must be 'dot' or 'cosine'", 2)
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
                if similarity == "cosine" then
                    entries_by_id[entry.document.id] = {
                        document = entry.document,
                        vector = normalize_vector(entry.vector),
                        model = entry.model,
                        dimensions = entry.dimensions
                    }
                else
                    entries_by_id[entry.document.id] = entry
                end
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
            local query_vector = similarity == "cosine"
                and normalize_vector(vector)
                or vector
            local results = {}
            local result_count = 0
            for _, entry in pairs(entries_by_id) do
                if options.model == nil
                    or (entry.model == options.model
                        and entry.dimensions == options.dimensions) then
                    local result = {
                        document = entry.document,
                        score = dot_product(query_vector, entry.vector)
                    }
                    if result_count < options.limit then
                        heap_push_worst_first(results, result)
                        result_count = result_count + 1
                    elseif is_better_result(result, results[1]) then
                        heap_replace_worst(results, result)
                    end
                end
            end

            table.sort(results, is_better_result)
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
