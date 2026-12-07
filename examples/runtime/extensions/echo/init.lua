local format_message = require("aither_example_echo.format")

return {
    initialize = function(runtime, config)
        local prefix = config.prefix or ""
        if type(prefix) ~= "string" then
            error("prefix must be a string")
        end

        return {
            echo = function(arguments)
                if type(arguments) ~= "table"
                    or type(arguments.message) ~= "string" then
                    error("message must be a string")
                end
                return {
                    message = format_message(prefix, arguments.message),
                    runtime_state = runtime:status()
                }
            end
        }
    end,
    start = function(instance)
        instance.started = true
    end,
    shutdown = function(instance)
        instance.closed = true
    end
}
