local MemoryVectorStore = {}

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

    return {
        upsert = function(_, entries)
            for _, entry in ipairs(entries) do
                entries_by_id[entry.document.id] = entry
            end
        end,
        search = function(_, vector, options)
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
