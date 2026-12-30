return {
    initialize = function(runtime)
        runtime:register_provider("rollback.chat", {
            new = function()
                return {}
            end
        })
        runtime:register_tool({
            name = "rollback_tool",
            description = "Registered before initialize fails",
            input_schema = { type = "object", properties = {} },
            handler = function()
                return {}
            end
        })
        runtime:register_token_counter("rollback_counter", function(text)
            return #text
        end)
        runtime:use_hook("before_provider", function() end)
        runtime:use_event(function() end)
        error("boom in initialize")
    end
}
