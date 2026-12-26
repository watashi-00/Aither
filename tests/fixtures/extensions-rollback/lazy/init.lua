return {
    initialize = function(runtime)
        runtime:register_provider("rollback.lazy-chat", {
            new = function(options)
                return require("rollback_lazy.provider").new(options)
            end
        })
        return {
            lazy = function()
                return { value = require("rollback_lazy.helper").value }
            end
        }
    end,
    shutdown = function()
        _G.__rollback_lazy_shutdown =
            require("rollback_lazy.helper").value
    end
}
