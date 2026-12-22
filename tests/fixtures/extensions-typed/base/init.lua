local Greeting = require("example_typed_base.greeting")

return {
    initialize = function(runtime, config)
        return {
            greet = Greeting.greet,
            mismatch = function(arguments)
                return { count = "not a number" }
            end
        }
    end
}
