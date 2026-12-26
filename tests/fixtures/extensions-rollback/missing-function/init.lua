return {
    initialize = function(runtime)
        runtime:use_hook("before_provider", function() end)
        return {
            other = function()
                return "x"
            end
        }
    end,
    shutdown = function()
        _G.__rollback_missing_shutdown = true
    end
}
