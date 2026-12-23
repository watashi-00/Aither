local Greeting = require("example_typed_base.greeting")

return {
    initialize = function(runtime, config)
        return {
            greet = Greeting.greet,
            count = function(arguments)
                return { n = arguments.n }
            end,
            mismatch = function(arguments)
                return { count = "not a number" }
            end,
            ping = function(arguments)
                return { pong = true }
            end
        }
    end
}
