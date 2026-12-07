local CustomVectorStore = {}

function CustomVectorStore.new(options)
    return {
        options = options,
        upsert = function() end,
        search = function()
            return {}
        end
    }
end

return CustomVectorStore
