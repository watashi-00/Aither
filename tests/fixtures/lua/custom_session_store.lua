local CustomSessionStore = {}

function CustomSessionStore.new(options)
    return {
        options = options,
        load = function()
            return {}
        end,
        append_turn = function() end,
        clear = function() end,
        delete = function() end
    }
end

return CustomSessionStore
