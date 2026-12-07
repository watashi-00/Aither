return {
    initialize = function(runtime)
        runtime:use_hook("before_provider", function(messages)
            messages[1].content = "extension hook"
            return messages
        end)
        return {}
    end
}
