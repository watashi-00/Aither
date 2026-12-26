return {
    initialize = function(runtime)
        runtime:use_hook("before_provider", function() end)
        return {}
    end,
    start = function()
        error("boom in start")
    end,
    shutdown = function()
        _G.__rollback_start_shutdown = true
    end
}
