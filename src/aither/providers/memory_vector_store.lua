local MemoryVectorStore = {}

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

function MemoryVectorStore.new()
    local entries_by_id = {}
    local dimensions

    return {
        upsert = function(_, entries)
            local batch_dimensions
            for _, entry in ipairs(entries) do
                local entry_dimensions = vector_dimensions(entry.vector)
                if not entry_dimensions then
                    return false, "invalid_vector"
                end
                if batch_dimensions and entry_dimensions ~= batch_dimensions then
                    return false, "VECTOR_STORE_DIMENSION_MISMATCH"
                end
                batch_dimensions = entry_dimensions
            end
            if dimensions and batch_dimensions and batch_dimensions ~= dimensions then
                return false, "VECTOR_STORE_DIMENSION_MISMATCH"
            end

            if not dimensions then
                dimensions = batch_dimensions
            end
            for _, entry in ipairs(entries) do
                entries_by_id[entry.document.id] = entry
            end
        end,
        search = function(_, vector, options)
            local query_dimensions = vector_dimensions(vector)
            if not query_dimensions then
                error("In-memory VectorStore search vector is invalid", 2)
            end
            if dimensions and query_dimensions ~= dimensions then
                error("In-memory VectorStore cannot compare vectors with different dimensions", 2)
            end
            local results = {}
            for _, entry in pairs(entries_by_id) do
                results[#results + 1] = {
                    document = entry.document,
                    score = dot_product(vector, entry.vector)
                }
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
        end
    }
end

return MemoryVectorStore
